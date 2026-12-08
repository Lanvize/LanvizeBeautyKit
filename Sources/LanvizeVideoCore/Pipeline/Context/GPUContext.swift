import CoreMedia
import CoreVideo
import Metal

public enum GPUContextError: Error, CustomStringConvertible {
    case deviceUnavailable
    case commandQueueCreationFailed
    case commandBufferCreationFailed

    public var description: String {
        switch self {
        case .deviceUnavailable:
            return "无可用 MTLDevice。设备不支持 Metal，或运行在不提供 GPU 的环境中。"
        case .commandQueueCreationFailed:
            return "MTLDevice.makeCommandQueue() 返回 nil。"
        case .commandBufferCreationFailed:
            return "MTLCommandQueue.makeCommandBuffer() 返回 nil，通常意味着未完成的命令缓冲过多。"
        }
    }
}

/// CommandQueue 的归属，决定顺序保证的强度。
public enum CommandQueueOwnership: Hashable {
    /// 引擎自建，独占。
    case owned
    /// 宿主注入，并声明只给引擎用。
    case injectedExclusive
    /// 宿主注入，宿主自己也在用。
    case injectedShared

    /// 引擎是否能仅凭队列顺序保证内部各阶段的执行次序。
    ///
    /// 自建与「注入且独占」在这一点上完全等价——两者走的是同一条代码路径，
    /// 差别只在于谁负责释放。
    public var guaranteesStageOrdering: Bool {
        self != .injectedShared
    }
}

/// GPU 执行上下文：device、唯一的 command queue，以及派生的纹理缓存。
///
/// 这是构造 `VideoFrame` 的唯一入口。「没有 GPU 上下文就造不出帧」是有意的不变量——
/// 帧的纹理视图需要一个 `CVMetalTextureCache`，而缓存必须与 device 同寿。
///
/// ## 顺序保证
///
/// | 场景 | 保证 |
/// |---|---|
/// | 自建 queue | 引擎保证内部所有阶段顺序，无需 event |
/// | 注入独占 queue | 同上 |
/// | 注入共享 queue | 引擎仅保证自己 encode 的相对顺序；跨宿主的顺序须由宿主用 `MTLEvent` 管理 |
public final class GPUContext: @unchecked Sendable {

    public let device: MTLDevice
    public let queueOwnership: CommandQueueOwnership

    /// 刻意不公开。内部所有阶段都必须经 `makeCommandBuffer()` 进入同一个 queue；
    /// 若把 queue 交出去，「单一 queue 即顺序保证」的前提就无从维持了。
    private let commandQueue: MTLCommandQueue
    private let binder: MetalTextureBinder

    private let stateLock = createLock()
    private var inFlightCommandBuffers = 0
    private var isInvalidated = false

    // MARK: - 三种初始化形态

    /// 不注入：自建 device 与 queue。
    public convenience init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw GPUContextError.deviceUnavailable
        }
        try self.init(device: device)
    }

    /// 仅注入 device：与宿主共享 device（从而共享纹理与缓冲），但使用自己的独占 queue。
    public convenience init(device: MTLDevice) throws {
        guard let queue = device.makeCommandQueue() else {
            throw GPUContextError.commandQueueCreationFailed
        }
        try self.init(device: device, commandQueue: queue, ownership: .owned)
    }

    /// 注入 device 与 queue。
    ///
    /// - Parameter isExclusive: 宿主是否保证该 queue 只给引擎用。声明为独占但实际共享
    ///   会破坏顺序假设，因此引擎会对这一声明做启发式核查并打点（见
    ///   `PipelineDiagnostics.suspectedSharedQueueCount`）。
    public convenience init(device: MTLDevice,
                            commandQueue: MTLCommandQueue,
                            isExclusive: Bool) throws {
        try self.init(device: device,
                      commandQueue: commandQueue,
                      ownership: isExclusive ? .injectedExclusive : .injectedShared)
    }

    private init(device: MTLDevice,
                 commandQueue: MTLCommandQueue,
                 ownership: CommandQueueOwnership) throws {
        self.device = device
        self.commandQueue = commandQueue
        self.queueOwnership = ownership
        self.binder = try MetalTextureBinder(device: device)
    }

    // MARK: - 命令缓冲

    public var guaranteesStageOrdering: Bool {
        queueOwnership.guaranteesStageOrdering
    }

    public func makeCommandBuffer() throws -> MTLCommandBuffer {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw GPUContextError.commandBufferCreationFailed
        }
        if queueOwnership == .injectedExclusive {
            auditExclusivityClaim(commandBuffer)
        }
        return commandBuffer
    }

    /// 核查「注入的 queue 是独占的」这一声明。
    ///
    /// Metal 不提供枚举 queue 提交方的接口，所以无法直接判定。这里用的信号是
    /// `gpuStartTime - kernelEndTime`：命令缓冲提交完成后到 GPU 真正开始执行之间的等待。
    /// queue 若真独占且我们没有积压，这段等待应当极短；显著的等待意味着有别人的活排在前面。
    ///
    /// 仅在我们自己只有一个命令缓冲在飞时评估，以排除自身积压造成的误判。
    /// 这是启发式而非断言——GPU 整体饱和时同样会触发，因此它的用途是给接入评审提供线索。
    private func auditExclusivityClaim(_ commandBuffer: MTLCommandBuffer) {
        stateLock.sync { inFlightCommandBuffers += 1 }

        commandBuffer.addCompletedHandler { [weak self] buffer in
            guard let self else { return }
            let wasSoleBuffer = self.stateLock.sync { () -> Bool in
                let sole = self.inFlightCommandBuffers == 1
                self.inFlightCommandBuffers -= 1
                return sole
            }
            guard wasSoleBuffer else { return }

            let queueWait = buffer.gpuStartTime - buffer.kernelEndTime
            if queueWait > Self.suspiciousQueueWaitSeconds {
                PipelineDiagnostics.shared.recordSuspectedSharedQueue(queueWaitSeconds: queueWait)
            }
        }
    }

    /// 60fps 下一帧 16.7ms，独占 queue 上排队超过其四分之一即可疑。
    private static let suspiciousQueueWaitSeconds: CFTimeInterval = 0.004

    // MARK: - 帧与池

    /// 包裹一个来自相机等外部来源的像素缓冲。
    ///
    /// - Throws: 若缓冲无 IOSurface 背书则抛错而非静默拷贝，见 `VideoFrameError`。
    public func makeFrame(pixelBuffer: CVPixelBuffer,
                          timestamp: CMTime,
                          rotation: VideoRotation = .rotation0,
                          isMirrored: Bool = false) throws -> VideoFrame {
        try VideoFrame(camera: pixelBuffer,
                       timestamp: timestamp,
                       rotation: rotation,
                       isMirrored: isMirrored,
                       binder: binder)
    }

    public func makeFrame(pixelBuffer: CVPixelBuffer,
                          metadata: VideoFrameMetadata,
                          readiness: FrameReadiness = .ready) throws -> VideoFrame {
        try VideoFrame(pixelBuffer: pixelBuffer,
                       metadata: metadata,
                       readiness: readiness,
                       binder: binder)
    }

    /// 由帧池在归还路径上调用。见 `MetalTextureBinder.flush()` 对「不刷新则池永不回收」的说明。
    func flushTextureCache() {
        binder.flush()
    }

    /// 供 `makeMask` 使用。与帧共用同一个缓存：mask 与帧在同一条命令缓冲里被采样，
    /// 分开两个缓存只会多一处需要独立 flush 的地方。
    var maskBinder: MetalTextureBinder { binder }

    /// 供帧池构造帧，附带归还凭据。
    func makeFrame(pixelBuffer: CVPixelBuffer,
                   metadata: VideoFrameMetadata,
                   readiness: FrameReadiness,
                   poolLease: AnyObject) throws -> VideoFrame {
        try VideoFrame(pixelBuffer: pixelBuffer,
                       metadata: metadata,
                       readiness: readiness,
                       binder: binder,
                       poolLease: poolLease)
    }

    public func makePool(format: VideoPixelFormat,
                         width: Int,
                         height: Int,
                         minimumBufferCount: Int) throws -> CVPixelBufferPool {
        try PixelBufferPoolAttributes.makePool(format: format,
                                               width: width,
                                               height: height,
                                               minimumBufferCount: minimumBufferCount)
    }

    // MARK: - 销毁

    /// 释放派生资源。注入的 device 与 queue 不受影响——它们归宿主所有，
    /// 引擎只是放掉自己的引用。
    public func invalidate() {
        let alreadyDone = stateLock.sync { () -> Bool in
            let done = isInvalidated
            isInvalidated = true
            return done
        }
        guard !alreadyDone else { return }
        binder.flush()
    }

    deinit {
        binder.flush()
    }
}
