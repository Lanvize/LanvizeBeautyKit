import Foundation

/// 消费者对交付格式的要求。
///
/// 协商的轴是**像素格式**，不是句柄类型。在 iOS 上「句柄类型」这一轴几乎是常量：
/// 除了自家的 Metal 渲染器，所有实际消费者的入口都是 `CVPixelBuffer`——声网把
/// `format = 12` 命名为「iOS texture」而字段类型是 `CVPixelBufferRef`，WebRTC 走
/// `RTCCVPixelBuffer`，VideoToolbox 与 AVAssetWriter 同理。
/// 因此 `wantsMetalTexture` 是一个布尔而非一套能力集合的全组合协商。
public struct SinkRequirement: Hashable {
    /// **首选**格式：上游有得选时应当产出的那一种，也是需要转换时的目标。
    public var pixelFormat: VideoPixelFormat

    /// 无需转换即可直接消费的格式全集，必然含 `pixelFormat`。
    ///
    /// ## 为什么「首选」与「可接受」是两件事
    ///
    /// 只有一个格式字段时，`SinkFormatAdapter` 的判据是 `frame.format == pixelFormat`，
    /// 于是任何多能力的消费者都被迫谎报。预览就是这样：`MetalPreviewRenderer` 建了
    /// BGRA 与 NV12 两条渲染管线（NV12 那条正是为「完全不过处理链」的快路而建），
    /// 而 Sink 只报得出 BGRA——NV12 帧因此会被插一道转换，**恰好抵消掉直显的全部意义**。
    ///
    /// 谎报的代价不是报错，是一次每帧都发生、且不出现在任何日志里的多余 GPU pass；
    /// 唯一的迹象是 `SinkFormatAdapter.hasAllocatedConversionResources` 在本该恒 false
    /// 的预览分支上变成了 true。
    ///
    /// 保留「首选」这一轴而不是只给一个集合：上游产出哪一种仍需一个确定答案
    /// （`FramePool` 要按格式建池），集合只回答「来了别的要不要转」。
    public var acceptedPixelFormats: Set<VideoPixelFormat>

    /// 是否需要直接消费 Metal 纹理视图。基本只有自家渲染器为 `true`。
    public var wantsMetalTexture: Bool
    /// 声明的同时持有帧数。仅作池深配置与告警阈值，不作硬约束——见 `SinkFrameDeclaration`。
    public var maximumHeldFrames: Int
    /// 输出分支数。贴纸镜像那类双输出须单独计入。
    public var outputBranches: Int

    /// - Parameter alsoAccepts: 除首选之外还能直接消费的格式。`pixelFormat` 无须重复列出。
    public init(pixelFormat: VideoPixelFormat,
                alsoAccepts: Set<VideoPixelFormat> = [],
                wantsMetalTexture: Bool = false,
                maximumHeldFrames: Int = 2,
                outputBranches: Int = 1) {
        self.pixelFormat = pixelFormat
        self.acceptedPixelFormats = alsoAccepts.union([pixelFormat])
        self.wantsMetalTexture = wantsMetalTexture
        self.maximumHeldFrames = max(1, maximumHeldFrames)
        self.outputBranches = max(1, outputBranches)
    }

    /// 该格式能否不经转换直接交付。
    public func accepts(_ format: VideoPixelFormat) -> Bool {
        acceptedPixelFormats.contains(format)
    }

    /// 自家 Metal 预览：首选 BGRA，直接消费纹理，只持有当前显示的那一帧。
    ///
    /// **NV12 也直接收**，因为 `MetalPreviewRenderer` 为它建了独立的渲染管线。
    /// 两条 NV12 都列上：range 只影响着色器里的 scale/bias，两条管线是同一个。
    /// 首选仍是 BGRA——处理链的产物是 BGRA，而 NV12 只出现在绕过处理链的快路上
    /// （相机/`LegacyBufferBeauty` 回读产物），那条路上没有「上游可以选格式」这回事。
    public static let metalPreview = SinkRequirement(
        pixelFormat: .bgra,
        alsoAccepts: [.nv12FullRange, .nv12VideoRange],
        wantsMetalTexture: true,
        maximumHeldFrames: 1
    )

    func declaration(name: String) -> SinkFrameDeclaration {
        SinkFrameDeclaration(name: name,
                             maximumHeldFrames: maximumHeldFrames,
                             outputBranches: outputBranches)
    }
}

/// 输出适配的终点。
public protocol FrameSink: FrameConsumer {
    var requirement: SinkRequirement { get }
}
