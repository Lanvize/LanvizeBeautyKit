import Metal
import QuartzCore

/// 预览 Sink：把帧的 Metal 纹理直接渲染到 `CAMetalLayer`。
///
/// ## 为什么不继续用 `AVSampleBufferDisplayLayer`
///
/// 旧的 `FilterPreviewView` 每帧把 `CVPixelBuffer` 包成 `CMSampleBuffer` 再 enqueue。
/// 那条路径不拷贝像素，但有两个问题：
///
/// 其一，**帧持有时长不可知**。`SinkRequirement.maximumPreviewHeldFrames` 声明预览只持有
/// 1 帧，池深就按这个算。可 enqueue 之后显示层什么时候放开那块缓冲，外部无从得知也无法
/// 干预——声明的 1 是一句无法兑现的话。池深算小了的表现是间歇性丢帧，而丢帧计数会指向
/// 池而不是指向预览。改用 drawable 之后，帧在 `addCompletedHandler` 里释放，
/// 持有时长有明确上界，声明与事实一致。
///
/// 其二，**每帧都要新建 `CMVideoFormatDescription` 与 `CMSampleBuffer`**。
/// 稳态下这是两个纯粹多余的分配。
///
/// ## 朝向与填充
///
/// 旋转、镜像、填充模式全部作用在取样坐标上（见 `Preview.metal`），像素始终保持自然朝向。
/// 这与旧实现「用 `layer.transform` 表达旋转、绝不烘进像素」的约定一致，
/// 只是把变换从 CoreAnimation 挪到了着色器里——因而与录制/导出走同一套推导，
/// 不会出现「预览转了、导出没转」。
///
/// ## 线程
///
/// `consume` 可在任意线程调用（`FrameFanOut` 会在注册时指定的队列上调），
/// 不需要主线程。这是 4.3「仅处理不渲染」能成立的前提之一：预览是可选的独立分支，
/// 不在处理链上。
public final class MetalPreviewSink: FrameSink {

    public let name: String
    public let requirement = SinkRequirement.metalPreview

    private let context: GPUContext
    private let renderer: MetalPreviewRenderer
    private let layer: CAMetalLayer

    private let stateLock = createLock()
    private var _fillMode: PreviewFillMode
    private var _isPaused = false
    private var _orientationOverride: PreviewOrientation?

    /// 显示朝向的临时覆盖。
    ///
    /// **默认 nil，即以帧元数据为准**——那是唯一正确的事实来源，因为录制与导出读的是同一份，
    /// 二者由不同地方各自持有就会出现「预览转了、导出没转」。
    ///
    /// 之所以仍留这个覆盖：过渡期里旋转状态归 `LBMediaController` 所有，
    /// 经它进来的帧的 metadata 还不携带朝向。覆盖让预览先切到 Metal 路径而不必同时改动
    /// 那套状态归属。**5.8 把帧调度内核抽出后，朝向随帧走，此属性应被删除。**
    public var orientationOverride: PreviewOrientation? {
        get { stateLock.sync { _orientationOverride } }
        set { stateLock.sync { _orientationOverride = newValue } }
    }

    public var fillMode: PreviewFillMode {
        get { stateLock.sync { _fillMode } }
        set { stateLock.sync { _fillMode = newValue } }
    }

    /// 暂停后到来的帧直接丢弃。
    ///
    /// 丢弃而非缓存：预览恢复时该显示的是**当时**那一帧，不是暂停瞬间那一帧。
    public var isPaused: Bool {
        get { stateLock.sync { _isPaused } }
        set { stateLock.sync { _isPaused = newValue } }
    }

    public init(context: GPUContext,
                layer: CAMetalLayer,
                fillMode: PreviewFillMode = .aspectFill,
                name: String = "metal-preview") throws {
        self.context = context
        self.layer = layer
        self.name = name
        self._fillMode = fillMode
        self.renderer = try MetalPreviewRenderer(context: context,
                                                targetPixelFormat: layer.pixelFormat)

        layer.device = context.device
        // 预览不需要 CPU 读回，framebufferOnly 让驱动可以用更省带宽的布局。
        layer.framebufferOnly = true
    }

    public func consume(_ frame: VideoFrame) {
        let (paused, mode, override) = stateLock.sync {
            (_isPaused, _fillMode, _orientationOverride)
        }
        guard !paused else {
            PipelineDiagnostics.shared.recordDroppedFrame(sinkName: name,
                                                          reason: "preview-paused")
            return
        }

        // drawable 取不到说明显示层还没有可用后备缓冲（尺寸为 0、或已有 3 张在飞）。
        // 丢掉这一帧而非等待：等待会把预览的背压传导回处理链。
        guard let drawable = layer.nextDrawable() else {
            PipelineDiagnostics.shared.recordDroppedFrame(sinkName: name,
                                                          reason: "no-drawable")
            return
        }

        do {
            let commandBuffer = try context.makeCommandBuffer()
            try renderer.encode(into: commandBuffer,
                                frame: frame,
                                target: drawable.texture,
                                fillMode: mode,
                                orientationOverride: override)
            drawable.present()

            // 帧的持有期在此明确收尾：命令缓冲完成即释放。
            // 这正是 maximumHeldFrames = 1 能兑现的地方——没有这个闭包，
            // 「持有多久」就取决于调用方还留了多久引用。
            commandBuffer.addCompletedHandler { _ in
                _ = frame
            }
            commandBuffer.commit()
        } catch {
            PipelineDiagnostics.shared.recordDroppedFrame(sinkName: name,
                                                          reason: "preview-encode-failed")
        }
    }
}

extension SinkRequirement {
    /// 预览声明的持有帧数。
    ///
    /// 1 而非 2：`MetalPreviewSink` 在命令缓冲完成时就放开帧，不跨帧持有。
    /// CAMetalLayer 自己的三缓冲是 drawable 的事，与我们池里的帧无关。
    public static let maximumPreviewHeldFrames = 1
}
