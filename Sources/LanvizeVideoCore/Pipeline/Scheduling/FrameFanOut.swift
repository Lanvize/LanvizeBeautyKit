import Foundation

/// 单个输出分支的背压策略。按分支独立配置，因为不同下游对「新鲜度」与「连续性」的取舍相反。
public enum BackpressurePolicy: Hashable {
    /// 丢旧留新，只保留最新一帧。适合预览：迟到的帧没有价值，补上去反而是卡顿感。
    case latestWins
    /// 排队至多 `depth` 帧，超出丢最旧。适合录制与编码：时间轴连续性比新鲜度重要。
    case queued(depth: Int)
}

/// 帧的消费者。
public protocol FrameConsumer: AnyObject {
    var name: String { get }
    /// 消费一帧。在注册时指定的队列上调用。
    ///
    /// - Important: 实现不得阻塞。分支之间彼此独立，但同一分支内阻塞会让该分支积压到丢帧。
    func consume(_ frame: VideoFrame)
}

/// 把一帧分发给多个消费者。
///
/// 分发不拷贝像素：各消费者拿到的是同一个 `VideoFrame`，靠引用计数各自持有。
/// 每个分支有独立队列与独立背压，因此慢消费者不会拖住快消费者——这是「预览流畅但推流卡」
/// 与「两个一起卡」的分界。
public final class FrameFanOut {

    private let lock = createLock()
    private var branches: [Branch] = []

    public init() {}

    // MARK: - 注册

    public func register(_ consumer: FrameConsumer,
                         queue: DispatchQueue,
                         declaration: SinkFrameDeclaration,
                         policy: BackpressurePolicy) {
        let branch = Branch(consumer: consumer,
                            queue: queue,
                            declaration: declaration,
                            policy: policy)
        lock.sync { branches.append(branch) }
    }

    public func unregister(_ consumer: FrameConsumer) {
        lock.sync { branches.removeAll { $0.consumer === consumer } }
    }

    /// 各分支的声明，用于推导池深。
    public var declarations: [SinkFrameDeclaration] {
        lock.sync { branches.map(\.declaration) }
    }

    public var consumerCount: Int {
        lock.sync { branches.count }
    }

    // MARK: - 分发

    /// 把帧交给所有分支。立即返回，不等待任何消费者。
    public func deliver(_ frame: VideoFrame) {
        let snapshot = lock.sync { branches }
        for branch in snapshot {
            branch.offer(frame)
        }
    }

    // MARK: - 观测

    public func pendingFrames(forConsumerNamed name: String) -> Int {
        let branch = lock.sync { branches.first { $0.declaration.name == name } }
        return branch?.pendingCount ?? 0
    }

    public func peakPendingFrames(forConsumerNamed name: String) -> Int {
        let branch = lock.sync { branches.first { $0.declaration.name == name } }
        return branch?.peakPendingCount ?? 0
    }

    public func droppedFrames(forConsumerNamed name: String) -> Int {
        let branch = lock.sync { branches.first { $0.declaration.name == name } }
        return branch?.droppedCount ?? 0
    }
}

/// 一个输出分支。持有自己的待处理队列，与其他分支无共享可变状态。
private final class Branch {
    let consumer: FrameConsumer
    let queue: DispatchQueue
    let declaration: SinkFrameDeclaration
    let policy: BackpressurePolicy

    private let lock = createLock()
    private var pending: [VideoFrame] = []
    private var isDraining = false
    private var peak = 0
    private var dropped = 0
    private var hasReportedDeclarationBreach = false

    init(consumer: FrameConsumer,
         queue: DispatchQueue,
         declaration: SinkFrameDeclaration,
         policy: BackpressurePolicy) {
        self.consumer = consumer
        self.queue = queue
        self.declaration = declaration
        self.policy = policy
    }

    var pendingCount: Int { lock.sync { pending.count } }
    var peakPendingCount: Int { lock.sync { peak } }
    var droppedCount: Int { lock.sync { dropped } }

    func offer(_ frame: VideoFrame) {
        let outcome = lock.sync { () -> (shouldStartDrain: Bool,
                                         droppedCount: Int,
                                         breachedDeclaration: Bool) in
            pending.append(frame)

            let capacity: Int
            switch policy {
            case .latestWins:
                capacity = 1
            case .queued(let depth):
                capacity = max(1, depth)
            }

            var justDropped = 0
            while pending.count > capacity {
                pending.removeFirst()
                justDropped += 1
                dropped += 1
            }

            if pending.count > peak {
                peak = pending.count
            }
            // 只报一次：积压往往持续多帧，每帧一条会把日志淹掉。
            var breached = false
            if peak > declaration.maximumHeldFrames, !hasReportedDeclarationBreach {
                hasReportedDeclarationBreach = true
                breached = true
            }

            let shouldStart = !isDraining
            if shouldStart {
                isDraining = true
            }
            return (shouldStart, justDropped, breached)
        }

        if outcome.droppedCount > 0 {
            PipelineDiagnostics.shared.recordDroppedFrame(sinkName: declaration.name,
                                                          reason: "backpressure")
        }
        if outcome.breachedDeclaration {
            PipelineDiagnostics.shared.recordSinkDeclarationBreach(
                sinkName: declaration.name,
                declared: declaration.maximumHeldFrames,
                observed: peakPendingCount
            )
        }
        if outcome.shouldStartDrain {
            queue.async { [self] in drain() }
        }
    }

    private func drain() {
        while true {
            let next = lock.sync { () -> VideoFrame? in
                guard let first = pending.first else {
                    isDraining = false
                    return nil
                }
                pending.removeFirst()
                return first
            }
            guard let next else { return }
            // 在锁外调用：消费者可能耗时，持锁会把 offer 一并卡住。
            consumer.consume(next)
        }
    }
}
