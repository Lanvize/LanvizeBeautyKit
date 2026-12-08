import CoreMedia
import CoreVideo
import XCTest

@testable import LanvizeVideoCore

/// `FrameIngress` 的调度语义测试。
///
/// 这些断言在调度逻辑内嵌于 `LBMediaController` 时是写不出来的：验证「在途时合并」
/// 需要能把一帧按住不放，而按住相机回调意味着按住真机。抽成独立对象之后，
/// 「按住一帧」只是「不调用 finish」。
final class FrameIngressTests: XCTestCase {

    private var queue: DispatchQueue!

    override func setUp() {
        super.setUp()
        queue = DispatchQueue(label: "test.ingress")
        PipelineDiagnostics.shared.resetCounters()
    }

    override func tearDown() {
        queue = nil
        super.tearDown()
    }

    // MARK: - 夹具

    /// 记录被派发的帧，并把每帧的 `finish` 存起来，由测试决定何时放行。
    private final class StageRecorder {
        private let lock = NSLock()
        private var _frames: [FrameIngress.Frame] = []
        private var _finishers: [() -> Void] = []
        /// 每收到一帧就 fulfill 一次。
        var expectation: XCTestExpectation?

        var frames: [FrameIngress.Frame] {
            lock.lock(); defer { lock.unlock() }
            return _frames
        }

        var count: Int {
            lock.lock(); defer { lock.unlock() }
            return _frames.count
        }

        func stage(_ frame: FrameIngress.Frame, _ finish: @escaping () -> Void) {
            lock.lock()
            _frames.append(frame)
            _finishers.append(finish)
            lock.unlock()
            expectation?.fulfill()
        }

        /// 放行第 `index` 帧。
        func finish(_ index: Int) {
            lock.lock()
            let finisher = index < _finishers.count ? _finishers[index] : nil
            lock.unlock()
            finisher?()
        }

        func finisher(_ index: Int) -> (() -> Void)? {
            lock.lock(); defer { lock.unlock() }
            return index < _finishers.count ? _finishers[index] : nil
        }
    }

    private func makeBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 16, 16,
                                         kCVPixelFormatType_32BGRA, nil, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }

    private func makeMetadata(_ seconds: Double) -> VideoFrameMetadata {
        VideoFrameMetadata(timestamp: CMTime(seconds: seconds, preferredTimescale: 600),
                           colorSpace: VideoColorSpace(matrix: .bt709))
    }

    // MARK: - 空闲派发

    func testSubmitWhenIdleDispatchesImmediately() throws {
        let ingress = FrameIngress(processQueue: queue)
        let recorder = StageRecorder()
        let dispatched = expectation(description: "帧被派发")
        recorder.expectation = dispatched
        ingress.stage = recorder.stage

        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(1))

        wait(for: [dispatched], timeout: 1)
        XCTAssertEqual(recorder.count, 1)
        XCTAssertTrue(ingress.isProcessing, "finish 未到来前槽位应仍被占用")
    }

    // MARK: - 在途合并（latest-wins）

    func testSubmitWhileInFlightKeepsOnlyLatest() throws {
        let ingress = FrameIngress(processQueue: queue)
        let recorder = StageRecorder()
        let first = expectation(description: "首帧派发")
        recorder.expectation = first
        ingress.stage = recorder.stage

        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(1))
        wait(for: [first], timeout: 1)

        // 在途期间连来三帧：只有最后一帧应被留下。
        let second = expectation(description: "合并后的帧派发")
        recorder.expectation = second
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(2))
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(3))
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(4))

        XCTAssertEqual(recorder.count, 1, "在途期间不应派发第二帧")
        XCTAssertTrue(ingress.hasPendingFrame)
        XCTAssertEqual(ingress.coalescedFrameCount, 2, "被顶掉的 2、3 帧应计入合并丢帧")

        recorder.finish(0)
        wait(for: [second], timeout: 1)

        XCTAssertEqual(recorder.count, 2)
        XCTAssertEqual(recorder.frames[1].metadata.timestamp.seconds, 4,
                       "应派发最新的一帧，而非最早排队的那帧")
    }

    /// 处理线程不空等下一次采集 tick——这是 latest-wins 相对「在途丢弃」的全部收益。
    func testPendingFrameDispatchesOnCompletionWithoutFurtherSubmit() throws {
        let ingress = FrameIngress(processQueue: queue)
        let recorder = StageRecorder()
        let first = expectation(description: "首帧")
        recorder.expectation = first
        ingress.stage = recorder.stage

        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(1))
        wait(for: [first], timeout: 1)

        let second = expectation(description: "pending 帧自动接续")
        recorder.expectation = second
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(2))

        // 关键：此后不再 submit。仅靠 finish 就应触发下一帧。
        recorder.finish(0)

        wait(for: [second], timeout: 1)
        XCTAssertEqual(recorder.count, 2)
        XCTAssertEqual(ingress.dispatchedFrameCount, 2)
    }

    // MARK: - finish 契约

    func testDoubleFinishDoesNotDispatchPendingTwice() throws {
        let ingress = FrameIngress(processQueue: queue)
        let recorder = StageRecorder()
        let first = expectation(description: "首帧")
        recorder.expectation = first
        ingress.stage = recorder.stage

        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(1))
        wait(for: [first], timeout: 1)

        let second = expectation(description: "第二帧")
        recorder.expectation = second
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(2))

        let finisher = try XCTUnwrap(recorder.finisher(0))
        finisher()
        wait(for: [second], timeout: 1)

        // 同一帧的 finish 被再次调用：不应再派发任何帧。
        finisher()
        finisher()

        // 给潜在的错误派发留出窗口。
        let settle = expectation(description: "静默期")
        queue.asyncAfter(deadline: .now() + 0.05) { settle.fulfill() }
        wait(for: [settle], timeout: 1)

        XCTAssertEqual(recorder.count, 2, "重复 finish 不应产生额外派发")
        XCTAssertEqual(ingress.dispatchedFrameCount, 2)
    }

    // MARK: - 伴随信息随帧走

    /// 原实现用两个独立字段手工同步「在途帧的摄像头」与「pending 帧的摄像头」，
    /// 帧被合并时极易与信息错配。context 与帧同生共死，结构上排除了这种错配。
    func testContextIsCoalescedTogetherWithItsFrame() throws {
        let ingress = FrameIngress(processQueue: queue)
        let recorder = StageRecorder()
        let first = expectation(description: "首帧")
        recorder.expectation = first
        ingress.stage = recorder.stage

        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(1), context: "front")
        wait(for: [first], timeout: 1)

        let second = expectation(description: "合并帧")
        recorder.expectation = second
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(2), context: "back")
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(3), context: "front")
        recorder.finish(0)
        wait(for: [second], timeout: 1)

        XCTAssertEqual(recorder.frames[0].context as? String, "front")
        XCTAssertEqual(recorder.frames[1].context as? String, "front",
                       "留下的是第 3 帧，其 context 必须是第 3 帧的，而非被顶掉的第 2 帧的")
        XCTAssertEqual(recorder.frames[1].metadata.timestamp.seconds, 3)
    }

    // MARK: - 暂停与恢复

    func testSuspendedIngressHoldsLatestAndDrainsOnResume() throws {
        let ingress = FrameIngress(processQueue: queue)
        let recorder = StageRecorder()
        ingress.stage = recorder.stage
        ingress.isSuspended = true

        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(1))
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(2))

        XCTAssertEqual(recorder.count, 0, "暂停期间不应派发")
        XCTAssertTrue(ingress.hasPendingFrame, "但应留住最新一帧，以便恢复时立刻出画")

        let resumed = expectation(description: "恢复后派发")
        recorder.expectation = resumed
        ingress.isSuspended = false

        wait(for: [resumed], timeout: 1)
        XCTAssertEqual(recorder.frames[0].metadata.timestamp.seconds, 2,
                       "恢复时应出最新帧，不是暂停瞬间那帧")
    }

    // MARK: - 清空

    func testDiscardPendingLeavesInFlightFrameUntouched() throws {
        let ingress = FrameIngress(processQueue: queue)
        let recorder = StageRecorder()
        let first = expectation(description: "首帧")
        recorder.expectation = first
        ingress.stage = recorder.stage

        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(1))
        wait(for: [first], timeout: 1)
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(2))
        XCTAssertTrue(ingress.hasPendingFrame)

        ingress.discardPending()
        XCTAssertFalse(ingress.hasPendingFrame)
        XCTAssertTrue(ingress.isProcessing, "在途帧不受 discardPending 影响")

        // 在途帧的 finish 仍须能释放槽位，否则链路就此静止。
        recorder.finish(0)
        let settle = expectation(description: "静默期")
        queue.asyncAfter(deadline: .now() + 0.05) { settle.fulfill() }
        wait(for: [settle], timeout: 1)
        XCTAssertFalse(ingress.isProcessing)
        XCTAssertEqual(recorder.count, 1)
    }

    // MARK: - reset 抛弃在途帧

    /// 原实现在源切换时直接把在途标志置为空闲，而被抛弃那帧的完成回调仍会到来，
    /// 于是槽位被打开两次、一帧本该被抛弃的后继帧被驱动。世代号使迟到的完成失效。
    func testResetDiscardsInFlightFrameAndIgnoresItsLateFinish() throws {
        let ingress = FrameIngress(processQueue: queue)
        let recorder = StageRecorder()
        let first = expectation(description: "首帧")
        recorder.expectation = first
        ingress.stage = recorder.stage

        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(1))
        wait(for: [first], timeout: 1)
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(2))

        ingress.reset()
        XCTAssertFalse(ingress.isProcessing)
        XCTAssertFalse(ingress.hasPendingFrame)

        // 被抛弃帧的完成迟到到来：既不应打开槽位，也不应驱动那个已被丢弃的 pending 帧。
        recorder.finish(0)
        let settle = expectation(description: "静默期")
        queue.asyncAfter(deadline: .now() + 0.05) { settle.fulfill() }
        wait(for: [settle], timeout: 1)

        XCTAssertEqual(recorder.count, 1, "reset 之后不应再派发旧帧")
    }

    func testIngressAcceptsNewFramesAfterReset() throws {
        let ingress = FrameIngress(processQueue: queue)
        let recorder = StageRecorder()
        let first = expectation(description: "首帧")
        recorder.expectation = first
        ingress.stage = recorder.stage

        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(1))
        wait(for: [first], timeout: 1)
        ingress.reset()

        let afterReset = expectation(description: "reset 后新帧")
        recorder.expectation = afterReset
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(9))
        wait(for: [afterReset], timeout: 1)

        XCTAssertEqual(recorder.frames[1].metadata.timestamp.seconds, 9)
    }

    // MARK: - 接入错误

    func testSubmitWithoutStageIsRecordedRatherThanSilentlyIgnored() throws {
        let ingress = FrameIngress(processQueue: queue)
        ingress.submit(pixelBuffer: try makeBuffer(), metadata: makeMetadata(1))

        XCTAssertFalse(ingress.isProcessing)
        XCTAssertEqual(ingress.dispatchedFrameCount, 0)
        XCTAssertGreaterThan(PipelineDiagnostics.shared.droppedFrameCount, 0,
                             "无阶段应打点，否则「相机在出帧但屏幕不动」无从定位")
    }
}
