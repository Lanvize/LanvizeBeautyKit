import CoreMedia
import Metal
import simd

public enum VirtualBackgroundError: Error, CustomStringConvertible {
    case unsupportedFormat(VideoPixelFormat)
    case scratchTextureCreationFailed(width: Int, height: Int)

    public var description: String {
        switch self {
        case .unsupportedFormat(let format):
            return """
            虚拟背景只处理 BGRA，收到 \(format)。YCbCr 帧须先经 InputNormalizer 归一化——\
            在子采样的色度平面上按 mask 抠图会让边缘出现色度错位。
            """
        case .scratchTextureCreationFailed(let width, let height):
            return "模糊中间纹理创建失败（\(width)x\(height)）。"
        }
    }
}

/// 虚拟背景：按人像 mask 把前景合到模糊背景或指定背景图上。
///
/// ## 回退语义（对应 8.2 的修正）
///
/// mask 不可用时**透传当前帧**，而不是重发上一帧的合成结果。原实现优先重发缓存帧，
/// 静止时看不出差别，运动时表现为画面冻结在若干帧前、分割完成后又跳回当前——
/// 比「这一帧没有虚拟背景」糟得多，且没有任何日志会指向它。
/// 时间连续性优先于效果连续性：宁可某几帧缺背景替换，不可让画面时间倒流。
///
/// `SegmentationProvider` 的 `submit`/`latestMask` 分离把这条语义固定在了接口形状里：
/// 调用方拿不到「等分割完成」的手段，因而写不出会冻结画面的代码。
///
/// ## GL 过渡期的顺序约束（8.6）
///
/// **过渡期内本处理器必须排在美颜之后。** 原因不是效果偏好，而是当前美颜仍在 GL 后端上：
/// 帧要进 GL 链就得是 GL 纹理，从 Metal 合成结果转回去需要一次跨 API 交接，
/// 而 iOS 没有 EAGL↔Metal fence，那次交接只能靠 `glFlush` 的弱保证（见 `FrameReadiness.glFlushed`），
/// 在合成→美颜这个方向上会把撕裂风险引入每一帧。反过来（美颜→合成）只需在 Metal 侧等一次
/// GL flush，是同一条链上已经存在的那一次，不新增风险。
///
/// **解除条件：美颜后端迁到 Metal 之后**，两端同在一个 command queue 上，
/// 顺序由队列保证，此时排序回归为纯效果问题（先美颜再抠图会让边缘带上磨皮痕迹，
/// 先抠图再美颜则磨皮会作用于背景图，各有取舍）。该迁移不属于本提案，见 design.md D12。
///
/// ## 线程
///
/// `encode` 须由调度层串行调用——中间纹理是本对象的状态，不是帧状态。
/// 契约允许持有这类与帧无关的资源，但不允许并发进入。
public final class VirtualBackgroundFeature: FrameProcessor {

    public enum Background {
        /// 背景 = 模糊后的原帧。
        case blur
        /// 背景 = 指定纹理，按 aspect-fill 采样。
        case image(MTLTexture)
    }

    private let device: MTLDevice
    private let provider: SegmentationProvider
    private let passthrough = MetalCopyProcessor()

    private let blurHorizontalPipeline: MTLComputePipelineState
    private let blurVerticalPipeline: MTLComputePipelineState
    private let compositeBlurPipeline: MTLComputePipelineState
    private let compositeImagePipeline: MTLComputePipelineState

    private var blurPing: MTLTexture?
    private var blurPong: MTLTexture?
    private var absentMaskTexture: MTLTexture?

    /// 背景形态。可在帧间切换。
    public var background: Background

    /// mask 允许的最大陈旧程度，超出则透传。
    ///
    /// 默认 200ms：30fps 下约 6 帧，运动主体上这已经能看出轮廓与人不重合的光晕。
    /// 用陈旧 mask 合成**当前**帧不会让画面时间倒流（图像仍是当前的，只有分割边界滞后），
    /// 所以它与上面那条回退语义不冲突——但滞后无上限就会变成另一种可见缺陷。
    public var maximumMaskAge = CMTime(value: 200, timescale: 1000)

    /// mask 软边界。Vision 的 mask 边缘本有过渡带，低质量档下过渡带偏宽，
    /// 收紧这两个值可减少半透明轮廓。
    public var maskLow: Float = 0.05
    public var maskHigh: Float = 0.95

    /// 模糊工作分辨率相对帧的缩小倍数。
    ///
    /// 4 是刻意的：模糊半径的绝大部分来自降采样本身，在 1/4 分辨率上做 9 抽样高斯，
    /// 视觉效果接近原实现 `CIGaussianBlur(radius: 30)`，但采样量只有全分辨率的 1/16。
    public var blurDownscale = 4

    public init(context: GPUContext, provider: SegmentationProvider,
                background: Background = .blur) throws {
        self.device = context.device
        self.provider = provider
        self.background = background
        blurHorizontalPipeline = try MetalLibrary.makeComputePipeline(
            device: context.device, functionName: "vbBlurHorizontal")
        blurVerticalPipeline = try MetalLibrary.makeComputePipeline(
            device: context.device, functionName: "vbBlurVertical")
        compositeBlurPipeline = try MetalLibrary.makeComputePipeline(
            device: context.device, functionName: "vbCompositeBlur")
        compositeImagePipeline = try MetalLibrary.makeComputePipeline(
            device: context.device, functionName: "vbCompositeImage")
    }

    public func encode(into commandBuffer: MTLCommandBuffer,
                       input: VideoFrame,
                       output: VideoFrame) throws {
        try validateInPlaceSafety(input: input, output: output)
        guard input.format == .bgra else {
            throw VirtualBackgroundError.unsupportedFormat(input.format)
        }

        // 先提交本帧供分割，再取当前结论。顺序无关紧要（分割是异步的，本帧的结果
        // 不会在这次 encode 里出现），但提交必须发生，否则序列永远不会有第一张 mask。
        provider.submit(input)

        let maskTexture: MTLTexture
        switch provider.currentState() {
        case .pending:
            try passthrough.encode(into: commandBuffer, input: input, output: output)
            return
        case .foreground(let mask):
            guard isAcceptablyFresh(mask: mask, frame: input) else {
                try passthrough.encode(into: commandBuffer, input: input, output: output)
                return
            }
            maskTexture = mask.texture
        case .absent:
            // 确认无人 → 整帧都是背景。用一张 1x1 全零 mask 走同一条合成路径，
            // 而不是给 kernel 加一个「忽略 mask」分支：同一条路径少一处可能与主路径
            // 行为分叉的地方。
            maskTexture = try absentMask()
        }

        let source = try input.planeTexture(at: 0).texture
        let destination = try output.planeTexture(at: 0).texture

        switch background {
        case .blur:
            let blurred = try encodeBlur(into: commandBuffer, source: source)
            try encodeComposite(into: commandBuffer,
                                pipeline: compositeBlurPipeline,
                                frame: source,
                                background: blurred,
                                mask: maskTexture,
                                destination: destination,
                                parameters: makeParameters(backgroundSize: nil,
                                                           frameWidth: input.width,
                                                           frameHeight: input.height))
        case .image(let backgroundTexture):
            try encodeComposite(into: commandBuffer,
                                pipeline: compositeImagePipeline,
                                frame: source,
                                background: backgroundTexture,
                                mask: maskTexture,
                                destination: destination,
                                parameters: makeParameters(
                                    backgroundSize: (backgroundTexture.width,
                                                     backgroundTexture.height),
                                    frameWidth: input.width,
                                    frameHeight: input.height))
        }

        output.metadata.colorSpace.write(to: output.pixelBuffer)
    }

    /// 陈旧判定。
    ///
    /// 时间戳不可比（宿主传了 `.invalid`，实测存在）时**放行**而非透传：否则整个功能
    /// 会在那类宿主上静默失效，且失效原因是一个与虚拟背景毫不相干的字段。
    private func isAcceptablyFresh(mask: SegmentationMask, frame: VideoFrame) -> Bool {
        let frameTime = frame.metadata.timestamp
        guard frameTime.isNumeric, mask.timestamp.isNumeric else { return true }
        let age = CMTimeSubtract(frameTime, mask.timestamp)
        guard age.isNumeric else { return true }
        // mask 比帧新（乱序时间戳）不算陈旧。
        guard CMTimeCompare(age, .zero) > 0 else { return true }
        return CMTimeCompare(age, maximumMaskAge) <= 0
    }

    private func encodeBlur(into commandBuffer: MTLCommandBuffer,
                            source: MTLTexture) throws -> MTLTexture {
        let width = max(1, source.width / max(1, blurDownscale))
        let height = max(1, source.height / max(1, blurDownscale))
        try ensureScratchTextures(width: width, height: height,
                                 pixelFormat: source.pixelFormat)
        guard let ping = blurPing, let pong = blurPong else {
            throw VirtualBackgroundError.scratchTextureCreationFailed(width: width,
                                                                      height: height)
        }

        // 抽样间距按目标纹理的纹素给，而非源纹理：横向那趟同时在降采样，
        // 按源纹素给会让实际模糊半径随降采样倍数缩小,视觉上等于没模糊。
        var horizontalSpan = Float(1.0 / Double(width))
        var verticalSpan = Float(1.0 / Double(height))

        try encodeBlurPass(into: commandBuffer,
                           pipeline: blurHorizontalPipeline,
                           source: source, destination: ping, span: &horizontalSpan)
        try encodeBlurPass(into: commandBuffer,
                           pipeline: blurVerticalPipeline,
                           source: ping, destination: pong, span: &verticalSpan)
        return pong
    }

    private func encodeBlurPass(into commandBuffer: MTLCommandBuffer,
                                pipeline: MTLComputePipelineState,
                                source: MTLTexture,
                                destination: MTLTexture,
                                span: inout Float) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw FrameProcessorError.encoderCreationFailed
        }
        defer { encoder.endEncoding() }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        encoder.setBytes(&span, length: MemoryLayout<Float>.stride, index: 0)
        MetalLibrary.dispatch(encoder, pipeline: pipeline,
                              width: destination.width, height: destination.height)
    }

    private func encodeComposite(into commandBuffer: MTLCommandBuffer,
                                 pipeline: MTLComputePipelineState,
                                 frame: MTLTexture,
                                 background: MTLTexture,
                                 mask: MTLTexture,
                                 destination: MTLTexture,
                                 parameters: VBCompositeParameters) throws {
        var parameters = parameters
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw FrameProcessorError.encoderCreationFailed
        }
        defer { encoder.endEncoding() }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(frame, index: 0)
        encoder.setTexture(background, index: 1)
        encoder.setTexture(mask, index: 2)
        encoder.setTexture(destination, index: 3)
        encoder.setBytes(&parameters,
                         length: MemoryLayout<VBCompositeParameters>.stride,
                         index: 0)
        MetalLibrary.dispatch(encoder, pipeline: pipeline,
                              width: destination.width, height: destination.height)
    }

    /// 1x1 全零 mask，用于「确认无人 → 整帧背景」。
    ///
    /// 采样器以 `clamp_to_edge` + 归一化坐标取样，1x1 纹理在任何 uv 上都返回同一个值，
    /// 因此无需按帧尺寸分配。
    private func absentMask() throws -> MTLTexture {
        if let existing = absentMaskTexture { return existing }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw VirtualBackgroundError.scratchTextureCreationFailed(width: 1, height: 1)
        }
        var zero: UInt8 = 0
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1),
                        mipmapLevel: 0,
                        withBytes: &zero,
                        bytesPerRow: 1)
        absentMaskTexture = texture
        return texture
    }

    private func ensureScratchTextures(width: Int, height: Int,
                                       pixelFormat: MTLPixelFormat) throws {
        if let ping = blurPing, ping.width == width, ping.height == height,
           ping.pixelFormat == pixelFormat, blurPong != nil {
            return
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        // 中间纹理只在 GPU 内流转，不需要 CPU 可见。private 让驱动能把它放进最快的堆。
        descriptor.storageMode = .private
        guard let ping = device.makeTexture(descriptor: descriptor),
              let pong = device.makeTexture(descriptor: descriptor)
        else {
            throw VirtualBackgroundError.scratchTextureCreationFailed(width: width,
                                                                      height: height)
        }
        blurPing = ping
        blurPong = pong
    }

    /// aspect-fill 的 UV 变换。
    ///
    /// 在 shader 里做而非 CPU 侧预缩放背景图：预缩放要为每个分辨率产出并缓存一张中间图
    /// （原实现的 `resiseImg`），而换分辨率时忘记清缓存就会拉伸变形——那正是 `clear()`
    /// 存在的理由，也是它容易被漏调的地方。
    private func makeParameters(backgroundSize: (width: Int, height: Int)?,
                                frameWidth: Int,
                                frameHeight: Int) -> VBCompositeParameters {
        var scale = SIMD2<Float>(1, 1)
        var offset = SIMD2<Float>(0, 0)

        if let backgroundSize, backgroundSize.width > 0, backgroundSize.height > 0,
           frameWidth > 0, frameHeight > 0 {
            let frameAspect = Double(frameWidth) / Double(frameHeight)
            let backgroundAspect = Double(backgroundSize.width) / Double(backgroundSize.height)
            if backgroundAspect > frameAspect {
                // 背景更宽：高度铺满，裁掉左右。
                let visible = Float(frameAspect / backgroundAspect)
                scale.x = visible
                offset.x = (1 - visible) / 2
            } else if backgroundAspect < frameAspect {
                let visible = Float(backgroundAspect / frameAspect)
                scale.y = visible
                offset.y = (1 - visible) / 2
            }
        }

        return VBCompositeParameters(backgroundScale: scale,
                                     backgroundOffset: offset,
                                     maskLow: maskLow,
                                     maskHigh: maskHigh)
    }

    /// 分辨率切换或功能关闭时调用。
    public func reset() {
        provider.reset()
        blurPing = nil
        blurPong = nil
    }
}

/// 与 `VirtualBackground.metal` 的 `VBCompositeParameters` 逐字段对应。
struct VBCompositeParameters {
    var backgroundScale: SIMD2<Float>
    var backgroundOffset: SIMD2<Float>
    var maskLow: Float
    var maskHigh: Float
}
