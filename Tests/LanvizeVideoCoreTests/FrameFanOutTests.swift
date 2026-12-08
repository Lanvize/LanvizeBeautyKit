import CoreMedia
import CoreVideo
import Metal
import XCTest

@testable import LanvizeVideoCore

final class FrameFanOutTests: XCTestCase {

    private var context: GPUContext!
    private var pool: FramePool!

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("当前环境无可用 MTLDevice")
        }
        context = try GPUContext()
        let budget = FramePoolBudget(
            format: .bgra, width: 64, height: 48,
            sinkDeclarations: [SinkFrameDeclaration(name: "test", maximumHeldFrames: 8)]
        )
        pool = try FramePool(context: context, format: .bgra,
                             width: 64, height: 48, budget: budget)
        PipelineDiagnostics.shared.resetCounters()
    }

    override func tearDown() {
        pool = nil
        context = nil
        super.tearDown()
    }

    private func acquireFrame() throws -> VideoFrame {
        try XCTUnwrap(pool.acquire(
            metadata: VideoFrameMetadata(timestamp: .zero,
                                         colorSpace: VideoColorSpace(matrix: .bt709))
        ))
    }

    // MARK: - 5.6 多消费者 fan-out

    func testEveryConsumerReceivesTheFrame() throws {
        let fanOut = FrameFanOut()
        let first = RecordingConsumer(name: "preview")
        let second = RecordingConsumer(name: "webrtc")

        first.expectation = expectation(description: "preview 收到")
        second.expectation = expectation(description: "webrtc 收到")

        fanOut.register(first,
                        queue: DispatchQueue(label: "preview"),
                        declaration: SinkFrameDeclaration(name: "preview",
                                                          maximumHeldFrames: 2),
                        policy: .queued(depth: 2))
        fanOut.register(second,
                        queue: DispatchQueue(label: "webrtc"),
                        declaration: SinkFrameDeclaration(name: "webrtc",
                                                          maximumHeldFrames: 2),
                        policy: .queued(depth: 2))

        fanOut.deliver(try acquireFrame())
        wait(for: [first.expectation!, second.expectation!], timeout: 10)

        XCTAssertEqual(first.receivedCount, 1)
        XCTAssertEqual(second.receivedCount, 1)
    }

    /// 分发不拷贝像素：各消费者拿到的是同一个帧对象，靠引用计数各自持有。
    func testConsumersShareTheSameFrameObject() throws {
        let fanOut = FrameFanOut()
        let first = RecordingConsumer(name: "a")
        let second = RecordingConsumer(name: "b")
        first.expectation = expectation(description: "a 收到")
        second.expectation = expectation(description: "b 收到")

        for (index, consumer) in [first, second].enumerated() {
            fanOut.register(consumer,
                            queue: DispatchQueue(label: "q\(index)"),
                            declaration: SinkFrameDeclaration(name: consumer.name,
                                                              maximumHeldFrames: 2),
                            policy: .queued(depth: 2))
        }

        let frame = try acquireFrame()
        fanOut.deliver(frame)
        wait(for: [first.expectation!, second.expectation!], timeout: 10)

        XCTAssertTrue(first.lastFrame === second.lastFrame)
        XCTAssertTrue(first.lastFrame === frame)
    }

    /// 慢消费者不得拖住快消费者。这是「预览流畅但推流卡」与「两个一起卡」的分界。
    func testSlowConsumerDoesNotBlockFastConsumer() throws {
        let fanOut = FrameFanOut()
        let slow = BlockingConsumer(name: "slow")
        let fast = RecordingConsumer(name: "fast")

        fast.expectation = expectation(description: "fast 收满")
        fast.expectation!.expectedFulfillmentCount = 5

        fanOut.register(slow,
                        queue: DispatchQueue(label: "slow"),
                        declaration: SinkFrameDeclaration(name: "slow",
                                                          maximumHeldFrames: 2),
                        policy: .latestWins)
        fanOut.register(fast,
                        queue: DispatchQueue(label: "fast"),
                        declaration: SinkFrameDeclaration(name: "fast",
                                                          maximumHeldFrames: 8),
                        policy: .queued(depth: 8))

        for _ in 0..<5 {
            fanOut.deliver(try acquireFrame())
        }

        // slow 仍卡在第一帧里，fast 必须已经全部收到。
        wait(for: [fast.expectation!], timeout: 10)
        XCTAssertEqual(fast.receivedCount, 5)
        slow.unblock()
    }

    // MARK: - 5.7 两种背压策略

    /// latest-wins：只保留最新一帧，中间帧丢弃。迟到的预览帧没有价值。
    func testLatestWinsKeepsOnlyTheNewestPendingFrame() throws {
        let fanOut = FrameFanOut()
        let consumer = BlockingConsumer(name: "preview")

        fanOut.register(consumer,
                        queue: DispatchQueue(label: "preview"),
                        declaration: SinkFrameDeclaration(name: "preview",
                                                          maximumHeldFrames: 1),
                        policy: .latestWins)

        // 第一帧会被立刻取走并卡在消费里，后续帧堆在待处理队列。
        fanOut.deliver(try acquireFrame())
        consumer.waitUntilConsuming(timeout: 5)

        var frames: [VideoFrame] = []
        for _ in 0..<4 {
            let frame = try acquireFrame()
            frames.append(frame)
            fanOut.deliver(frame)
        }

        XCTAssertEqual(fanOut.pendingFrames(forConsumerNamed: "preview"), 1,
                       "latest-wins 下待处理队列深度恒为 1")
        XCTAssertEqual(fanOut.droppedFrames(forConsumerNamed: "preview"), 3)

        consumer.unblock()
    }

    /// 排队策略：缓存至多 depth 帧，超出丢最旧，保住时间轴连续性。
    func testQueuedPolicyBoundsPendingDepth() throws {
        let fanOut = FrameFanOut()
        let consumer = BlockingConsumer(name: "recorder")

        fanOut.register(consumer,
                        queue: DispatchQueue(label: "recorder"),
                        declaration: SinkFrameDeclaration(name: "recorder",
                                                          maximumHeldFrames: 3),
                        policy: .queued(depth: 3))

        fanOut.deliver(try acquireFrame())
        consumer.waitUntilConsuming(timeout: 5)

        var frames: [VideoFrame] = []
        for _ in 0..<6 {
            let frame = try acquireFrame()
            frames.append(frame)
            fanOut.deliver(frame)
        }

        XCTAssertEqual(fanOut.pendingFrames(forConsumerNamed: "recorder"), 3)
        XCTAssertEqual(fanOut.droppedFrames(forConsumerNamed: "recorder"), 3)

        consumer.unblock()
    }

    /// 5.5 打点须能定位到具体 Sink。
    func testDeclarationBreachIsAttributedToTheSink() throws {
        let fanOut = FrameFanOut()
        let consumer = BlockingConsumer(name: "greedy")

        fanOut.register(consumer,
                        queue: DispatchQueue(label: "greedy"),
                        declaration: SinkFrameDeclaration(name: "greedy",
                                                          maximumHeldFrames: 1),
                        policy: .queued(depth: 5))

        fanOut.deliver(try acquireFrame())
        consumer.waitUntilConsuming(timeout: 5)

        var frames: [VideoFrame] = []
        for _ in 0..<3 {
            let frame = try acquireFrame()
            frames.append(frame)
            fanOut.deliver(frame)
        }

        XCTAssertGreaterThan(fanOut.peakPendingFrames(forConsumerNamed: "greedy"), 1)
        XCTAssertEqual(PipelineDiagnostics.shared.sinkDeclarationBreachCount, 1,
                       "同一分支的持续积压只应报一次，避免淹掉日志")

        consumer.unblock()
    }

    // MARK: - 注册管理

    func testDeclarationsFeedPoolDepthDerivation() {
        let fanOut = FrameFanOut()
        fanOut.register(RecordingConsumer(name: "a"),
                        queue: .global(),
                        declaration: SinkFrameDeclaration(name: "a", maximumHeldFrames: 1),
                        policy: .latestWins)
        fanOut.register(RecordingConsumer(name: "b"),
                        queue: .global(),
                        declaration: SinkFrameDeclaration(name: "b", maximumHeldFrames: 4),
                        policy: .queued(depth: 4))

        let budget = FramePoolBudget(format: .bgra, width: 1280, height: 720,
                                     sinkDeclarations: fanOut.declarations)
        XCTAssertEqual(budget.initialDepth, 6)
    }

    func testUnregisterStopsDelivery() throws {
        let fanOut = FrameFanOut()
        let consumer = RecordingConsumer(name: "temp")
        fanOut.register(consumer,
                        queue: DispatchQueue(label: "temp"),
                        declaration: SinkFrameDeclaration(name: "temp", maximumHeldFrames: 2),
                        policy: .queued(depth: 2))
        XCTAssertEqual(fanOut.consumerCount, 1)

        fanOut.unregister(consumer)
        XCTAssertEqual(fanOut.consumerCount, 0)

        fanOut.deliver(try acquireFrame())
        let settled = expectation(description: "确认未投递")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { settled.fulfill() }
        wait(for: [settled], timeout: 5)
        XCTAssertEqual(consumer.receivedCount, 0)
    }
}

// MARK: - 测试替身

private final class RecordingConsumer: FrameConsumer {
    let name: String
    var expectation: XCTestExpectation?

    private let lock = NSLock()
    private var _receivedCount = 0
    private var _lastFrame: VideoFrame?

    init(name: String) {
        self.name = name
    }

    var receivedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _receivedCount
    }

    var lastFrame: VideoFrame? {
        lock.lock(); defer { lock.unlock() }
        return _lastFrame
    }

    func consume(_ frame: VideoFrame) {
        lock.lock()
        _receivedCount += 1
        _lastFrame = frame
        lock.unlock()
        expectation?.fulfill()
    }
}

/// 卡在 `consume` 里不返回，用于制造积压。
private final class BlockingConsumer: FrameConsumer {
    let name: String
    private let gate = DispatchSemaphore(value: 0)
    private let entered = DispatchSemaphore(value: 0)

    init(name: String) {
        self.name = name
    }

    func consume(_ frame: VideoFrame) {
        entered.signal()
        gate.wait()
    }

    func waitUntilConsuming(timeout: TimeInterval) {
        XCTAssertEqual(entered.wait(timeout: .now() + timeout), .success,
                       "消费者未进入 consume")
    }

    func unblock() {
        gate.signal()
    }
}
