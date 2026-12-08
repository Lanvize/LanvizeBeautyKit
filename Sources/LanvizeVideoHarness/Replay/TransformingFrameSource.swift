import CoreMedia
import CoreVideo
import Foundation
import LanvizeVideoCore
import Metal

/// 建一个供回放用的 `CVPixelBufferPool`。
///
/// 回放侧刻意不用 `FramePool`：那个池按 ARC 归还 `VideoFrame` 租约，而
/// `FrameSequenceSource.nextFrame()` 的返回类型是裸 `CVPixelBuffer`，租约无处安放。
/// `CVPixelBufferPool` 的回收直接挂在缓冲自身的引用计数上，与协议的形状吻合。
func makeReplayPixelBufferPool(format: VideoPixelFormat,
                               width: Int,
                               height: Int,
                               minimumBufferCount: Int = 3) throws -> CVPixelBufferPool {
    let attributes = PixelBufferPoolAttributes.make(format: format,
                                                    width: width,
                                                    height: height)
    try PixelBufferPoolAttributes.validate(attributes)
    var created: CVPixelBufferPool?
    let status = CVPixelBufferPoolCreate(
        kCFAllocatorDefault,
        [kCVPixelBufferPoolMinimumBufferCountKey as String: minimumBufferCount] as CFDictionary,
        attributes as CFDictionary,
        &created
    )
    guard status == kCVReturnSuccess, let created else {
        throw ReplayError.pixelBufferPoolCreationFailed(status)
    }
    return created
}

/// 在上游帧序列与消费者之间插一级 GPU 处理，产出另一种格式的等价序列。
///
/// ## 它解决的问题
///
/// 离线 diff 的两条臂常常**不是两个后端**，而是同一个后端的两种入口形态。9b.5 就是这样：
///
/// ```
///   同一段 NV12 素材
///        ├─ 归一化臂：NV12 ─▶ YCbCrToBGRAConverter ─▶ BGRA ─▶ GL 链
///        └─ 直入臂：  NV12 ──────────────────────────────────▶ GL 链
/// ```
///
/// 两条臂必须从**同一段 NV12** 出发，否则比出来的差异里混着素材差异。而
/// `SyntheticFrameSource` 只产 BGRA，`VideoFileFrameSource` 产什么取决于解码设置。
/// 把格式转换做成源的装饰器，两件事就同时成立：素材同源，且归一化那一级跑的是
/// **生产同一个** `YCbCrToBGRAConverter`——而不是测试里另写一份色彩换算，
/// 那样比的就成了「我们的实现与我们的另一份实现」，测不出生产路径的错。
///
/// ## 每帧同步等待，这是有意的
///
/// `nextFrame()` 提交命令缓冲并 `waitUntilCompleted`。源的契约是「交出一块内容确定的
/// 缓冲」，把 GPU 完成时机推给消费者就等于要求每个消费者都懂 readiness——而消费者之一是
/// `FrameComparator`，它 lock 下来读 CPU 字节，根本没有等待的语义可用。
/// 离线回放不计时序开销，同步是最便宜的正确。
public final class TransformingFrameSource: FrameSequenceSource {

    private let upstream: FrameSequenceSource
    private let context: GPUContext
    private let stage: FrameProcessor
    private let outputFormat: VideoPixelFormat
    private let colorSpace: VideoColorSpace

    /// 池按**首帧实际尺寸**建立，而非构造期索要。
    ///
    /// `VideoFileFrameSource` 在解出第一帧之前不知道尺寸（`frameCount` 同样为 nil），
    /// 要求构造期给尺寸就等于要求调用方先自己解一遍素材。
    private var pool: CVPixelBufferPool?
    private var poolDimensions: (width: Int, height: Int)?

    public var frameCount: Int? { upstream.frameCount }

    /// - Parameters:
    ///   - stage: 跑在每一帧上的处理级。它的输出格式必须与 `outputFormat` 相符——
    ///     不相符时由 stage 自己抛错（各 converter 都在 `encode` 开头校验），
    ///     本类不重复校验一遍。
    ///   - colorSpace: 同时写给输入帧与输出帧的色彩描述。
    ///     两级 converter 都从 `metadata.colorSpace.matrix` 取矩阵、从格式的 fourcc 取 range，
    ///     所以这一个参数就钉死了整条转换的色彩口径。
    public init(upstream: FrameSequenceSource,
                context: GPUContext,
                stage: FrameProcessor,
                outputFormat: VideoPixelFormat,
                colorSpace: VideoColorSpace = .init(matrix: .bt601)) {
        self.upstream = upstream
        self.context = context
        self.stage = stage
        self.outputFormat = outputFormat
        self.colorSpace = colorSpace
    }

    public func reset() throws {
        try upstream.reset()
    }

    public func nextFrame() throws -> (pixelBuffer: CVPixelBuffer, timestamp: CMTime)? {
        guard let (upstreamBuffer, timestamp) = try upstream.nextFrame() else { return nil }

        let metadata = VideoFrameMetadata(timestamp: timestamp, colorSpace: colorSpace)
        let input = try context.makeFrame(pixelBuffer: upstreamBuffer, metadata: metadata)
        let outputBuffer = try acquireBuffer(width: input.width, height: input.height)
        let output = try context.makeFrame(pixelBuffer: outputBuffer, metadata: metadata)

        let commandBuffer = try context.makeCommandBuffer()
        input.readiness.encodeWait(into: commandBuffer)
        try stage.encode(into: commandBuffer, input: input, output: output)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        guard commandBuffer.status == .completed else {
            throw ReplayError.commandBufferFailed(frameIndex: -1,
                                                  status: commandBuffer.status,
                                                  error: commandBuffer.error)
        }
        // 只交出缓冲，`output` 这个 `VideoFrame` 就地释放：它的作用仅是给 stage 一个
        // 可绑纹理的出口，而缓冲的存活由调用方持有的引用计数保证。
        return (outputBuffer, timestamp)
    }

    private func acquireBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        if let poolDimensions, poolDimensions != (width, height) {
            // 尺寸中途变化则池失效。离线素材不该变尺寸，但真发生时静默用旧池会产出
            // 尺寸不符的输出，而那个错误会在比较器里表现为「尺寸不匹配」——
            // 归因方向完全错误。
            pool = nil
        }
        if pool == nil {
            pool = try makeReplayPixelBufferPool(format: outputFormat,
                                                 width: width,
                                                 height: height)
            poolDimensions = (width, height)
        }

        var created: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool!, &created)
        guard status == kCVReturnSuccess, let created else {
            throw ReplayError.pixelBufferAllocationFailed(status)
        }
        return created
    }
}

// MARK: - 两个成对的便捷构造

extension TransformingFrameSource {

    /// BGRA 源 → NV12 源，跑生产的 `BGRAToNV12Converter`。
    ///
    /// 用途是给 9b.5 造素材：那一组的两条臂都要从同一段 **NV12** 出发，而
    /// `SyntheticFrameSource` 只产 BGRA。
    ///
    /// - Note: 这一级本身是有损的（4:2:0 色度子采样）。这不影响 9b.5——它比的是两条臂
    ///   **各自从同一份 NV12 出发**之后的输出，子采样损失是两条臂共同的输入，不进差值。
    ///   但**不要**把它接在 diff 的一条臂上单独用，那样比出来的是子采样损失。
    public static func nv12(from upstream: FrameSequenceSource,
                            context: GPUContext,
                            range: VideoColorRange = .video,
                            colorSpace: VideoColorSpace = .init(matrix: .bt601)) throws
        -> TransformingFrameSource {
        TransformingFrameSource(
            upstream: upstream,
            context: context,
            stage: try BGRAToNV12Converter(context: context),
            outputFormat: range == .full ? .nv12FullRange : .nv12VideoRange,
            colorSpace: colorSpace
        )
    }

    /// NV12 / I420 源 → BGRA 源，跑生产的 `YCbCrToBGRAConverter`。
    ///
    /// 这就是「归一化那条臂」的入口：`InputNormalizer` 在生产链上做的正是这一级，
    /// 用同一个 converter 意味着 diff 比的是生产路径而非测试里的替身。
    public static func normalized(from upstream: FrameSequenceSource,
                                 context: GPUContext,
                                 colorSpace: VideoColorSpace = .init(matrix: .bt601)) throws
        -> TransformingFrameSource {
        TransformingFrameSource(
            upstream: upstream,
            context: context,
            stage: try YCbCrToBGRAConverter(context: context),
            outputFormat: .bgra,
            colorSpace: colorSpace
        )
    }
}
