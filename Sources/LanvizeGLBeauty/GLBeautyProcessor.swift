import CoreVideo
import Foundation
import LanvizeVideoCore
import Metal
import gpupixel

public enum GLBeautyProcessorError: Error, CustomStringConvertible {
    case callbackSlotAlreadyBound
    case glProducedNoOutput
    case glInputRejected
    case unsupportedFormat(VideoPixelFormat)
    case outputNotIOSurfaceBacked(OSType)
    case unexpectedOutputFormat(OSType)
    case outputSizeMismatch(produced: (Int, Int), expected: (Int, Int))

    public var description: String {
        switch self {
        case .callbackSlotAlreadyBound:
            return """
            GL 输出回调槽已被占用。`FiterHandle.handleBuffer` 是进程内唯一的一个槽位，\
            两个 GLBeautyProcessor 实例无法并存——后建的会静默顶掉先建的，表现为某一路输出\
            突然停止而没有任何报错。请复用同一个实例，或先释放旧实例。
            """
        case .glProducedNoOutput:
            return """
            GL 链未产出输出帧。已知成因：授权未通过、或 App 处于后台——gpupixel 的 \
            SyncRunWithContext 在后台会直接返回而不执行任务，也不回调。
            """
        case .glInputRejected:
            return """
            GL 链拒收入口帧，未进入处理。已知成因：授权未通过（拿不到滤镜实例）、\
            入口缓冲非 32BGRA、或零拷贝绑定与上传回退都失败。
            """
        case .unsupportedFormat(let format):
            return "GL 后端接受 BGRA 输入、BGRA 输出，收到 \(format)。"
        case .outputNotIOSurfaceBacked(let format):
            return """
            GL 产出的缓冲（格式 \(format)）无 IOSurface 背书，无法绑定为纹理。\
            gpupixel 的回读缓冲只声明了 kCVPixelBufferMetalCompatibilityKey，\
            未声明 kCVPixelBufferIOSurfacePropertiesKey。
            """
        case .unexpectedOutputFormat(let format):
            return "GL 产出的缓冲格式 \(format) 不在预期内（应为 NV12 全范围或 BGRA）。"
        case .outputSizeMismatch(let produced, let expected):
            return """
            GL 产出尺寸 \(produced.0)x\(produced.1) 与调用方给的输出帧 \
            \(expected.0)x\(expected.1) 不一致。GL 链含旋转/变换节点，尺寸可能被交换。
            """
        }
    }
}

/// 把现有 GL 美颜链包装为 `FrameProcessor`。
///
/// ## 它为什么不是一个真正的「编码进命令缓冲」的处理器
///
/// GL 链在 gpupixel 自己的 EAGL 上下文与工作队列上跑，Metal 命令缓冲无法表达对它的依赖。
/// 因此 `encode` 的实际行为是：**同步跑完 GL**（阻塞当前线程），再把 GL 的产物用 Metal
/// 编码进传入的命令缓冲。`commandBufferFidelity` 据此声明为 `.partial`——
/// 调度层不能只凭命令缓冲完成就认为输出帧就绪。
///
/// 这是过渡期的既有成本，不是设计选择。每帧都会打点，用来量化「还有多少帧走在 GL 路径上」。
///
/// ## 输入路径：把入口缓冲零拷贝绑成 GL 纹理
///
/// 走的是 `FiterHandle.processAsTexture` 而不是 `process`。两者在 SDK 内只差最后一步：
///
/// ```
///   process           lock 缓冲 ──► ProcessData ──► glTexImage2D   每帧一次全帧 CPU 上传
///   processAsTexture  CVOpenGLESTextureCache 绑定 ──► ProcessOwnedTexture   无搬运
/// ```
///
/// 其余全部一致——人脸检测、旋转、贴纸 flipY、输出回调都是同一套代码。差别只在入口缓冲
/// 是被 lock 成字节再传上去，还是直接把那块 IOSurface 认作纹理。720p 下省掉的是每帧 3.7MB。
///
/// 非 IOSurface 背书时 SDK 会自行回退到上传，不会失败。真失败（授权未过 / 格式不符 /
/// 绑定与回退都挂）时抛 `glInputRejected`。入口只接受 BGRA。NV12 由上游先归一化。
///
/// 人脸检测在 `processAsTexture` 里由 SDK 同步完成。`landmarks` 传 `nil`。
///
/// - Note: `process` 那条留着，给 `bindsInputAsTexture == false` 的入口对照。
///
/// ## 输出路径：从 `handleBuffer` 拷进调用方的帧
///
/// gpupixel 1.2.6 把结果回读成 NV12，经 `handleBuffer` 交回自己的环形池。
/// `encode` 在返回前用单独的命令缓冲把这块拷进 `output` 并等到完成。
/// 调用方随后可能走 `.deferred`，下一次 `process` 会覆盖环形池；拷贝必须先结束。
///
/// ## 不依赖 UI、不依赖主线程（4.3）
///
/// 本类不 import UIKit，不触碰视图层级，不做任何 `DispatchQueue.main` 跳转。
/// `encode` 可在任意线程调用。
///
/// 唯一残留的 UI 耦合在 gpupixel 内部：`Util::IsAppleAppActive()` 用 `UIApplication`
/// 判断前后台，后台时 `SyncRunWithContext` 直接返回、不执行也不回调。那不是本类能绕开的，
/// 表现为 `glProducedNoOutput`——刻意抛错而非静默产出黑帧。
///
/// ## 配置显式传入，不逐帧读单例（4.4）
///
/// GL 链的参数由 `GLBeautyConfiguration` 在 `apply` 时一次性推入，`encode` 路径上
/// 不读取任何全局状态。回调也只在 init 绑定一次，不逐帧重绑——
/// 原 `RoomVideoBufferProcessor` 每帧重新赋值 `handleBuffer`，那让「当前这帧的输出会走到哪」
/// 取决于赋值与回调的时序。
public final class GLBeautyProcessor: FrameProcessor {

    /// 进程内是否已有实例占用了 `FiterHandle.handleBuffer`。
    ///
    /// 用类型级状态挡住第二个实例，而不是让它静默顶掉第一个。这个槽位是单例上的单个属性，
    /// 属于 gpupixel 当前 API 的形状，不是我们能在 Kit 侧修掉的。
    private static let bindingLock = NSLock()
    private static var isCallbackSlotBound = false

    private let handle: FiterHandle
    private let converter: YCbCrToBGRAConverter
    private let blitOnly = MetalCopyProcessor()

    /// GL 回调在 gpupixel 工作队列上 fire，`encode` 在调用方线程上等它。
    private let outputLock = NSLock()
    private var pendingOutput: CVPixelBuffer?

    /// 承载 GL 产出的中间帧。GL 每帧新建缓冲，我们只是把它绑成纹理，不额外分配。
    private let context: GPUContext

    /// BGRA 入口是否零拷贝绑成 GL 纹理。
    ///
    /// 默认 `true`（`processAsTexture`）。置 `false` 走 `process`：lock + `glTexImage2D`
    /// 全帧上传。**实时路径不要关它**——那是 7.1 已经消掉的开销。唯一的合法用途是
    /// 7.6 的离线 A/B：同一条滤镜链、同一个输出目标，只换入口绑定方式，才能把
    /// 「零拷贝改造改没改变像素」从一句口号变成可判定的断言。
    ///
    /// NV12 入口没有对应的上传路径（上传前得先在 CPU 上转 BGRA），本开关对它无效。
    public var bindsInputAsTexture = true

    public var commandBufferFidelity: CommandBufferFidelity {
        .partial(reason: "GL 链在 gpupixel 自有 EAGL 上下文与队列上执行，Metal 命令缓冲无法表达对它的依赖")
    }

    /// - Parameters:
    ///   - context: 与调度层同一个 GPU 上下文。
    ///   - handle: GL 链句柄。显式传入而非内部取 `FilterEngine.engine.filterHandle`，
    ///     这样测试可以传一个独立实例，也让「本类用了哪个单例」出现在调用点而非藏在实现里。
    public init(context: GPUContext,
                handle: FiterHandle) throws {
        Self.bindingLock.lock()
        defer { Self.bindingLock.unlock() }
        guard !Self.isCallbackSlotBound else {
            throw GLBeautyProcessorError.callbackSlotAlreadyBound
        }

        self.context = context
        self.handle = handle
        self.converter = try YCbCrToBGRAConverter(context: context)

        // 只在这里绑一次。逐帧重绑会让输出归属取决于赋值与回调的时序。
        handle.handleBuffer = { [weak self] payload in
            self?.acceptGLOutput(payload.0)
        }
        Self.isCallbackSlotBound = true
    }

    deinit {
        handle.handleBuffer = nil
        Self.bindingLock.lock()
        Self.isCallbackSlotBound = false
        Self.bindingLock.unlock()
    }

    public func encode(into commandBuffer: MTLCommandBuffer,
                       input: VideoFrame,
                       output: VideoFrame) throws {
        try encode(into: commandBuffer, input: input, output: output, mediaTime: nil)
    }

    /// - Parameter mediaTime: 驱动时间相关特效（动图贴纸）的媒体时刻，秒。
    ///   离线导出须传真实 PTS，否则动图会按墙钟走、与导出进度脱节；实时预览传 `nil`，
    ///   引擎改用墙钟。
    ///
    ///   不从 `input.metadata.timestamp` 取：那个字段在预览路径上装的是宿主时钟
    ///   （端到端延迟测量的起点），语义不是媒体时刻，当成 PTS 用会让动图贴纸失准。
    ///
    /// `commandBuffer` 不承载这次拷贝。美颜结果在返回前已经写进 `output`，
    /// 后面的 Metal 级还要往同一条命令缓冲里编码。
    public func encode(into commandBuffer: MTLCommandBuffer,
                       input: VideoFrame,
                       output: VideoFrame,
                       mediaTime: Double?) throws {
        _ = commandBuffer
        try validateInPlaceSafety(input: input, output: output)
        guard input.format == .bgra, output.format == .bgra else {
            throw GLBeautyProcessorError.unsupportedFormat(
                input.format == .bgra ? output.format : input.format)
        }

        let produced = try runGLChain(on: input, mediaTime: mediaTime)
        let copyBuffer = try context.makeCommandBuffer()
        try encodeCopy(of: produced,
                       into: copyBuffer,
                       output: output,
                       expectedWidth: output.width,
                       expectedHeight: output.height)
        copyBuffer.commit()
        copyBuffer.waitUntilCompleted()
        if copyBuffer.status == .error {
            PipelineDiagnostics.shared.recordBackendDroppedFrame(reason: "gl-output-copy-failed")
            throw GLBeautyProcessorError.glProducedNoOutput
        }

        PipelineDiagnostics.shared.recordGLBackendFrame()
        output.metadata.colorSpace.write(to: output.pixelBuffer)
    }

    /// 同步跑一遍 GL 链，取回它产出的缓冲。
    ///
    /// `FiterHandle.process` 内部走 `SyncRunWithContext`，会派到 gpupixel 的工作队列并
    /// 阻塞直到返回，回调在同一次调用内 fire。所以这里读 `pendingOutput` 不需要等信号量——
    /// 但仍然加锁：回调发生在另一个线程上，无锁读会是数据竞争，即便时序上不会真的并发。
    private func runGLChain(on input: VideoFrame,
                            mediaTime: Double?) throws -> CVPixelBuffer {
        outputLock.lock()
        pendingOutput = nil
        outputLock.unlock()

        let accepted: Bool
        if bindsInputAsTexture {
            accepted = handle.processAsTexture(buffer: input.pixelBuffer,
                                               rotaion: .rotation0,
                                               mediaTime: mediaTime,
                                               landmarks: nil)
        } else {
            // `process` 不返回 Bool。授权失败时回调不来，下面 `pendingOutput` 仍为 nil。
            handle.process(buffer: input.pixelBuffer,
                           rotaion: .rotation0,
                           mediaTime: mediaTime)
            accepted = true
        }
        guard accepted else {
            PipelineDiagnostics.shared.recordBackendDroppedFrame(reason: "gl-input-rejected")
            throw GLBeautyProcessorError.glInputRejected
        }

        outputLock.lock()
        let produced = pendingOutput
        pendingOutput = nil
        outputLock.unlock()

        guard let produced else {
            PipelineDiagnostics.shared.recordBackendDroppedFrame(reason: "gl-no-output")
            throw GLBeautyProcessorError.glProducedNoOutput
        }
        return produced
    }

    private func acceptGLOutput(_ buffer: CVPixelBuffer) {
        // 必须在这里持有：gpupixel 在 delegate 返回后立刻 CVPixelBufferRelease，
        // 存进 Swift 属性会 CF-retain，出了回调仍然有效。
        // 这块来自 SDK 深度 3 的环形池。`encode` 在返回前把像素拷进调用方的帧。
        outputLock.lock()
        pendingOutput = buffer
        outputLock.unlock()
    }

    /// 把 SDK 交回的缓冲拷进调用方的帧。
    ///
    /// 按实际产出的格式分流。1.2.6 的回读是 NV12，这里再转回 BGRA。
    private func encodeCopy(of produced: CVPixelBuffer,
                            into commandBuffer: MTLCommandBuffer,
                            output: VideoFrame,
                            expectedWidth: Int,
                            expectedHeight: Int) throws {
        let producedWidth = CVPixelBufferGetWidth(produced)
        let producedHeight = CVPixelBufferGetHeight(produced)
        guard producedWidth == expectedWidth, producedHeight == expectedHeight else {
            throw GLBeautyProcessorError.outputSizeMismatch(
                produced: (producedWidth, producedHeight),
                expected: (expectedWidth, expectedHeight)
            )
        }

        let cvFormat = CVPixelBufferGetPixelFormatType(produced)
        guard let format = VideoPixelFormat(cvPixelFormat: cvFormat) else {
            throw GLBeautyProcessorError.unexpectedOutputFormat(cvFormat)
        }
        guard CVPixelBufferGetIOSurface(produced) != nil else {
            // 不静默降级为 CPU 拷贝：那会把一次「本该零拷贝」的失败变成看不见的性能损失。
            throw GLBeautyProcessorError.outputNotIOSurfaceBacked(cvFormat)
        }

        let producedFrame = try context.makeFrame(pixelBuffer: produced,
                                                 metadata: output.metadata)

        switch format {
        case .bgra:
            // 零拷贝 BGRA 路径：GL 已在 BGRA 上，只需一次 GPU blit。
            try blitOnly.encode(into: commandBuffer, input: producedFrame, output: output)
        case .nv12FullRange, .nv12VideoRange, .i420FullRange, .i420VideoRange:
            PipelineDiagnostics.shared.recordGLReadbackRoundTrip()
            try converter.encode(into: commandBuffer, input: producedFrame, output: output)
        }
    }
}
