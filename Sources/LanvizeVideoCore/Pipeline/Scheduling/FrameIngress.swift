import CoreVideo
import Foundation

/// 入口调度：单帧在途 + latest-wins 合并 + off-main 派发。
///
/// ## 它解决的问题
///
/// 采集回调的到达速率由硬件决定，处理耗时由效果决定，两者无关。三种朴素做法各有已知缺陷：
///
/// - **不限流,来一帧派一帧**：处理慢于采集时任务无界堆积，延迟单调上涨且不会恢复。
/// - **在途时直接丢弃新帧**：处理线程做完后要空等下一次采集 tick，有效吞吐被钉在采集帧率上，
///   而不是 `1/处理耗时`。
/// - **在途时排队**：队列增长的同时每一帧都在变旧，算完时早已过期——两头都输。
///
/// 本类取第四种：在途时把新帧存为 pending（**latest-wins**，只留最新一帧），
/// 在途帧一完成立刻提交它。处理线程不空等，队列不增长，延迟有上界。
///
/// ## 为什么处理阶段是闭包，而不是 `FrameProcessor`
///
/// 过渡期内两种阶段形态并存：新链路是「encode 进命令缓冲、完成回调里出帧」，
/// 旧链路是「同步阻塞跑 GL、由 gpupixel 的全局回调出帧」。后者的完成信号来自一个
/// 本类无从知晓的地方。把阶段表达为「给你一帧，你完事了叫我」的异步操作，
/// 两种形态都能装下，而要求 `FrameProcessor` 就等于要求先完成后端切换。
///
/// 代价是「完成」的正确性由阶段实现负责。见 `stage` 上的契约与 `finish` 的重复调用检测。
///
/// ## 为什么带一个不透明的 `context`
///
/// 帧的伴随信息本应放在 `VideoFrameMetadata` 里随帧走。但过渡期内调用方还有一些
/// 内核不认识的伴随信息（`LBMediaController` 需要携带这一帧的来源摄像头，
/// 用于决定显示时是否镜像），而内核不能为此依赖 AVFoundation。
///
/// `context` 是这类信息的临时通道：它随帧一起被合并、一起被丢弃，因此不会出现
/// 「帧换了而伴随信息没换」的错配——那正是原实现用两个独立字段
/// （`inFlightCameraPosition` / `pendingFramePosition`）手工同步时反复出错的地方。
///
/// **它是过渡设施。** 伴随信息的正确归宿是元数据；等这些信息都并入 `VideoFrameMetadata`
/// 之后，`context` 应被删除。
///
/// ## 线程
///
/// `submit` 可从任意线程调用（通常是采集回调线程）。`finish` 亦可从任意线程调用
/// （通常是处理完成的回调线程，可能与 `submit` 不同）。内部状态由锁保护。
/// 阶段闭包在构造时给定的 `processQueue` 上执行，该队列 SHALL 为串行队列。
public final class FrameIngress {

    /// 交给阶段处理的一帧。
    public struct Frame {
        public let pixelBuffer: CVPixelBuffer
        public let metadata: VideoFrameMetadata
        /// 调用方的伴随信息。见类型注释里关于过渡性质的说明。
        public let context: Any?

        public init(pixelBuffer: CVPixelBuffer,
                    metadata: VideoFrameMetadata,
                    context: Any? = nil) {
            self.pixelBuffer = pixelBuffer
            self.metadata = metadata
            self.context = context
        }
    }

    /// 处理阶段。
    ///
    /// - Important: **必须恰好调用一次 `finish`**，无论成功、失败还是提前返回。
    ///   漏调会永久占住在途槽位，表现为处理链在某一帧之后彻底静止（不是丢帧、不是卡顿，
    ///   是再也不出帧）；重复调用会让一个 pending 帧被提交两次。
    ///   `finish` 内部对重复调用做了检测并打点，但**漏调无法被检测**——
    ///   没有任何信号能区分「阶段还在跑」与「阶段忘了通知」。
    public typealias Stage = (_ frame: Frame, _ finish: @escaping () -> Void) -> Void

    private let processQueue: DispatchQueue
    private let lock = createLock()

    private var _stage: Stage?
    private var isBusy = false
    private var pending: Frame?
    private var _isSuspended = false

    /// 世代号。`reset` 递增它，使**已在途**帧的 `finish` 失效。
    ///
    /// 没有它就只能靠「强行把在途标志置为空闲」来抛弃在途帧，而那一帧的 `finish` 仍会到来，
    /// 于是槽位被打开两次、pending 帧被提交两次。世代号让抛弃变成一个可判定的事实：
    /// 迟到的 `finish` 携带旧世代号，直接忽略。
    private var generation = 0

    /// 累计因合并而被丢弃的帧数。
    private var _coalescedFrameCount = 0
    /// 累计提交给阶段的帧数。
    private var _dispatchedFrameCount = 0

    /// - Parameter processQueue: 阶段执行队列，**须为串行队列**。
    ///   并发队列不会让本类出错（在途槽位保证同时只有一个阶段在跑），
    ///   但会让「阶段在哪个线程上跑」变得不可预期，而旧链路的 GL 上下文对此敏感。
    public init(processQueue: DispatchQueue) {
        self.processQueue = processQueue
    }

    // MARK: - 配置

    /// 处理阶段。可在运行期替换（如从 GL 后端切到 Metal 后端）。
    ///
    /// 替换只影响**此后**派发的帧；已在途的帧仍由旧阶段完成，其 `finish` 照常释放槽位。
    public var stage: Stage? {
        get { lock.sync { _stage } }
        set { lock.sync { _stage = newValue } }
    }

    /// 暂停派发。暂停期间 `submit` 仍会更新 pending（保留最新一帧），但不派发。
    ///
    /// 与「不 submit」的差别：恢复时能立刻拿最新一帧出画，而不必等下一次采集 tick。
    /// 预览暂停/恢复正是这个语义。
    public var isSuspended: Bool {
        get { lock.sync { _isSuspended } }
        set {
            let shouldDrain = lock.sync { () -> Bool in
                _isSuspended = newValue
                return !newValue && !isBusy && pending != nil
            }
            if shouldDrain { dispatchPendingIfPossible() }
        }
    }

    // MARK: - 提交

    /// 提交一帧。立即返回，不阻塞采集线程。
    public func submit(pixelBuffer: CVPixelBuffer,
                       metadata: VideoFrameMetadata,
                       context: Any? = nil) {
        submit(Frame(pixelBuffer: pixelBuffer, metadata: metadata, context: context))
    }

    public func submit(_ frame: Frame) {
        let dispatchNow = lock.sync { () -> Frame? in
            guard _stage != nil else {
                // 没有阶段就没有处理。这不是丢帧策略，是接入错误——静默吞掉会让
                // 「相机在出帧但屏幕不动」查不到源头。
                PipelineDiagnostics.shared.recordDroppedFrame(reason: "ingress-no-stage")
                return nil
            }
            guard !isBusy, !_isSuspended else {
                // 在途或已暂停：只留最新一帧。被替换掉的那帧计入合并丢帧——
                // 它是策略性丢弃，与背压丢帧、错误丢帧是三件不同的事，不该混在一个计数里。
                if pending != nil {
                    _coalescedFrameCount += 1
                    PipelineDiagnostics.shared.recordDroppedFrame(reason: "ingress-coalesced")
                }
                pending = frame
                return nil
            }
            isBusy = true
            _dispatchedFrameCount += 1
            return frame
        }
        guard let dispatchNow else { return }
        dispatch(dispatchNow)
    }

    // MARK: - 派发

    private func dispatch(_ frame: Frame) {
        let (stage, dispatchedGeneration) = lock.sync { (_stage, generation) }
        guard let stage else {
            // 阶段在 submit 之后、派发之前被清空。释放槽位，否则链路就此静止。
            completeAndDrain(generation: dispatchedGeneration)
            return
        }
        processQueue.async { [weak self] in
            guard let self else { return }
            // 每帧一个一次性的 finish。闭包捕获这个 flag 而非查询本对象状态：
            // 「这一次调用是否已完成」是这一帧的属性，不是调度器的属性——
            // 用调度器状态判断会在阶段替换或快速连续帧时误判。
            let hasFinished = OneShotFlag()
            stage(frame) { [weak self] in
                guard hasFinished.claim() else {
                    PipelineDiagnostics.shared.recordDroppedFrame(reason: "ingress-double-finish")
                    return
                }
                self?.completeAndDrain(generation: dispatchedGeneration)
            }
        }
    }

    /// 释放在途槽位，并在有 pending 时立刻派发它。
    ///
    /// 世代号不匹配说明这一帧在途期间发生过 `reset`：它已被抛弃，其完成不应驱动后续帧。
    private func completeAndDrain(generation dispatchedGeneration: Int) {
        let isCurrent = lock.sync { () -> Bool in
            guard dispatchedGeneration == generation else { return false }
            isBusy = false
            return true
        }
        guard isCurrent else {
            PipelineDiagnostics.shared.recordDroppedFrame(reason: "ingress-stale-finish")
            return
        }
        dispatchPendingIfPossible()
    }

    private func dispatchPendingIfPossible() {
        let next = lock.sync { () -> Frame? in
            guard !isBusy, !_isSuspended, _stage != nil, let queued = pending else { return nil }
            pending = nil
            isBusy = true
            _dispatchedFrameCount += 1
            return queued
        }
        guard let next else { return }
        dispatch(next)
    }

    // MARK: - 清空

    /// 丢弃 pending 帧。**不影响在途帧**——那一帧的 `finish` 仍会到来并释放槽位。
    ///
    /// 用于分辨率切换或源切换：此时 pending 帧属于旧配置，处理它没有意义。
    public func discardPending() {
        lock.sync {
            if pending != nil {
                _coalescedFrameCount += 1
                pending = nil
            }
        }
    }

    /// 抛弃 pending 帧**与在途帧**，立即回到空闲。
    ///
    /// 用于源切换、导出接管、销毁等「此后旧帧一概无意义」的时刻。在途帧的 `finish`
    /// 稍后仍会到来，但会因世代号过期而被忽略，因此不会把槽位打开第二次、
    /// 也不会驱动一帧本该被抛弃的后继帧。
    ///
    /// - Note: 这不会取消已经在跑的阶段——没有任何机制能中止一个已提交的 GL/Metal 调用。
    ///   它只保证那次调用的**结果**不再影响调度。
    public func reset() {
        lock.sync {
            generation &+= 1
            pending = nil
            isBusy = false
        }
    }

    // MARK: - 观测

    public var coalescedFrameCount: Int { lock.sync { _coalescedFrameCount } }
    public var dispatchedFrameCount: Int { lock.sync { _dispatchedFrameCount } }
    /// 当前是否有帧在途。
    public var isProcessing: Bool { lock.sync { isBusy } }
    /// 当前是否存有 pending 帧。
    public var hasPendingFrame: Bool { lock.sync { pending != nil } }
}

/// 一次性标志。用于「这个回调只允许生效一次」。
private final class OneShotFlag {
    private let lock = createLock()
    private var claimed = false

    /// 首次调用返回 `true`，此后恒为 `false`。
    func claim() -> Bool {
        lock.sync {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }
}
