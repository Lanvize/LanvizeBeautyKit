import CoreMedia
import CoreVideo
import IOSurface
import Metal

/// 处理链中流转的帧。
///
/// iOS 上不存在单一的「纹理句柄」，而是三层桥接：IOSurface 是底层共享内存，
/// `CVPixelBuffer` 是音视频标准句柄，各图形 API 各自持有指向同一块内存的纹理对象。
/// 本类型选择 `CVPixelBuffer` 作为主句柄——attachments 挂在它上面、生态最熟；
/// `IOSurfaceRef` 仅用于内部身份比较与池管理，不对外暴露。
///
/// 引用类型而非值类型：帧的归还依赖 ARC 时机，而纹理绑定缓存需要就地填充。
/// 「不拥有像素」指的是它不复制像素数据，而非它是值语义。
public final class VideoFrame {

    // MARK: - 不变量

    public let pixelBuffer: CVPixelBuffer
    public let format: VideoPixelFormat
    public let width: Int
    public let height: Int

    /// IOSurface 的身份。同一 surface 的两个 `VideoFrame` 指向同一块内存。
    public let surfaceID: IOSurfaceID

    private let surface: IOSurfaceRef
    private let binder: MetalTextureBinder

    /// 归还凭据（来自帧池的帧才有）。本帧释放时它一并释放，其 `deinit` 触发归还。
    ///
    /// 归还必须靠 ARC 而非显式调用：帧会交给第三方 SDK，而它们不会调用我们的 API，
    /// 也不保证在处理队列上释放。
    private let poolLease: AnyObject?

    // MARK: - 可变状态

    private let lock = createLock()
    private var _metadata: VideoFrameMetadata
    private var _readiness: FrameReadiness
    /// 惰性纹理视图。键仅为平面索引：surface 与像素格式在单个帧内恒定，
    /// 规格中 `(IOSurface, planeIndex, pixelFormat)` 的前后两项即本帧的身份。
    private var bindings: [Int: MetalPlaneBinding] = [:]

    public var metadata: VideoFrameMetadata {
        get { lock.sync { _metadata } }
        set { lock.sync { _metadata = newValue } }
    }

    public var readiness: FrameReadiness {
        get { lock.sync { _readiness } }
        set { lock.sync { _readiness = newValue } }
    }

    // MARK: - 构造

    /// - Throws: `VideoFrameError.notIOSurfaceBacked` 若缓冲无 IOSurface 背书；
    ///           `VideoFrameError.unsupportedPixelFormat` 若格式不支持。
    ///
    /// 构造期即失败、而非运行到绑定时才失败，是为了让「池属性配错」这类问题
    /// 在接入的第一帧就暴露，而不是变成后续某台机型上的偶发花屏。
    init(pixelBuffer: CVPixelBuffer,
         metadata: VideoFrameMetadata,
         readiness: FrameReadiness = .ready,
         binder: MetalTextureBinder,
         poolLease: AnyObject? = nil) throws {
        let cvFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard let format = VideoPixelFormat(cvPixelFormat: cvFormat) else {
            throw VideoFrameError.unsupportedPixelFormat(cvFormat)
        }
        guard let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
            throw VideoFrameError.notIOSurfaceBacked(pixelFormat: cvFormat)
        }

        self.pixelBuffer = pixelBuffer
        self.format = format
        self.width = CVPixelBufferGetWidth(pixelBuffer)
        self.height = CVPixelBufferGetHeight(pixelBuffer)
        self.surface = surface
        self.surfaceID = IOSurfaceGetID(surface)
        self._metadata = metadata
        self._readiness = readiness
        self.binder = binder
        self.poolLease = poolLease
    }

    /// 清空纹理绑定，之后 `poolLease` 才会被释放。
    ///
    /// 顺序是关键：Swift 先执行 deinit 体、再释放存储属性，所以这里清空绑定能保证
    /// 归还发生时已没有 `CVMetalTexture` 钉着 IOSurface——否则池会认为缓冲仍在用而新分配。
    ///
    /// 此处不加锁：对象已进入销毁，不可能再有其他线程持有它。
    deinit {
        bindings.removeAll()
    }

    /// 从相机等外部来源包裹一帧，色彩矩阵取自缓冲的 attachment。
    convenience init(camera pixelBuffer: CVPixelBuffer,
                     timestamp: CMTime,
                     rotation: VideoRotation = .rotation0,
                     isMirrored: Bool = false,
                     binder: MetalTextureBinder) throws {
        let metadata = VideoFrameMetadata(
            timestamp: timestamp,
            rotation: rotation,
            colorSpace: VideoColorSpace.read(from: pixelBuffer),
            isMirrored: isMirrored
        )
        // 相机直出帧的像素已由 VideoToolbox/ISP 写完，无需任何等待。
        try self.init(pixelBuffer: pixelBuffer,
                      metadata: metadata,
                      readiness: .ready,
                      binder: binder)
    }

    // MARK: - 交付

    /// 阻塞至本帧写完，并把等待耗时计入诊断。
    ///
    /// 交给**无法表达 GPU 侧依赖的消费者**之前必须调用：第三方编码器、`CVPixelBuffer`
    /// 直传、任何要 lock base address 的路径都属于这一类。不调就是把一块正在被 GPU 写的
    /// IOSurface 交出去，症状是画面横向撕裂——而且只在 GPU 忙的时候出现，很难复现。
    ///
    /// 自家 Metal 消费者不该用这个，用 `readiness.encodeWait(into:)` 在 GPU 上等，
    /// CPU 一秒都不必停。
    ///
    /// 生产者走 `.blocking` 交付时 readiness 是 `.ready`，本方法退化为一次原子读，
    /// 因此调用点无需知道上游用的哪种交付——这正是把它放在帧上而不是放在各宿主里的原因。
    ///
    /// - Returns: 是否确已就绪。`false` 表示超时，此帧内容不可信。
    @discardableResult
    public func awaitReadyForCPUConsumer(timeout: TimeInterval = 1.0) -> Bool {
        let readiness = self.readiness
        if readiness.isImmediate { return true }
        let start = CFAbsoluteTimeGetCurrent()
        let ready = readiness.waitCPU(timeout: timeout)
        PipelineDiagnostics.shared.recordDeferredDeliveryWait(
            seconds: CFAbsoluteTimeGetCurrent() - start
        )
        return ready
    }

    // MARK: - 纹理视图

    /// 取指定平面的纹理视图，首次调用时绑定，之后复用。
    public func planeTexture(at planeIndex: Int) throws -> PlaneTexture {
        guard format.planes.indices.contains(planeIndex) else {
            throw VideoFrameError.planeIndexOutOfRange(requested: planeIndex,
                                                       planeCount: format.planeCount)
        }
        return try lock.sync {
            if let existing = bindings[planeIndex] {
                return PlaneTexture(binding: existing)
            }
            let binding = try binder.bind(pixelBuffer: pixelBuffer,
                                          format: format,
                                          planeIndex: planeIndex)
            bindings[planeIndex] = binding
            return PlaneTexture(binding: binding)
        }
    }

    /// 取全部平面的纹理视图。BGRA 返回 1 个，NV12 返回 2 个，I420 返回 3 个。
    public func planeTextures() throws -> [PlaneTexture] {
        try (0..<format.planeCount).map { try planeTexture(at: $0) }
    }

    /// 当前已绑定的平面数。用于在归还边界上断言纹理引用已释放。
    var boundPlaneCount: Int {
        lock.sync { bindings.count }
    }

    /// 校验所有平面都能成功绑定。
    ///
    /// 用于接入自检：构造期只能确认 IOSurface 存在，而「池是否声明了 Metal 兼容性」
    /// CoreVideo 不提供查询接口，唯一的判定方式是真的绑一次。
    public func validateAllPlaneBindings() throws {
        _ = try planeTextures()
    }

    // MARK: - 归还

    /// 释放本帧的纹理绑定并刷新纹理缓存。
    ///
    /// 必须在帧归还池的路径上调用：只要还有 `CVMetalTexture` 引用着 IOSurface，
    /// `CVPixelBufferPool` 就认为该缓冲在用，被迫新分配，内存单调上涨。
    func releaseTextureBindings() {
        lock.sync { bindings.removeAll() }
        binder.flush()
    }
}
