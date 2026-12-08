import Metal
import XCTest

@testable import LanvizeVideoCore

final class FrameReadinessTests: XCTestCase {

    override func setUp() {
        super.setUp()
        PipelineDiagnostics.shared.resetCounters()
    }

    // MARK: - 2.8 `.ready` 必须是零成本

    func testReadyIsImmediate() {
        XCTAssertTrue(FrameReadiness.ready.isImmediate)
        XCTAssertTrue(FrameReadiness.ready.waitCPU(timeout: 0))
    }

    /// 相机直出帧走 `.ready`，等待不得产生任何同步开销，也不得计入降级统计。
    func testReadyWaitDoesNotRecordAnyStall() {
        for _ in 0..<100 {
            FrameReadiness.ready.waitCPU(timeout: 0)
        }
        XCTAssertEqual(PipelineDiagnostics.shared.glReadinessStallCount, 0)
        XCTAssertEqual(PipelineDiagnostics.shared.glReadinessStallTotalSeconds, 0)
    }

    func testReadyEncodeWaitIsNoOp() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let commandBuffer = queue.makeCommandBuffer()
        else {
            throw XCTSkip("当前环境无可用 MTLDevice")
        }

        FrameReadiness.ready.encodeWait(into: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        XCTAssertNil(commandBuffer.error)
        XCTAssertEqual(PipelineDiagnostics.shared.glReadinessStallCount, 0)
    }

    // MARK: - 2.7 Metal 令牌：GPU 侧等待 + CPU 侧可等

    func testMetalTokenSatisfiesBothGPUAndCPUWaits() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let event = device.makeEvent(),
              let producer = queue.makeCommandBuffer()
        else {
            throw XCTSkip("当前环境无可用 MTLDevice 或 MTLEvent")
        }

        let token = MetalReadinessToken(event: event, value: 1, producer: producer)
        let readiness = FrameReadiness.metalEvent(token)
        XCTAssertFalse(readiness.isImmediate)

        // 消费者在 GPU 侧登记依赖，不阻塞 CPU。
        let consumer = try XCTUnwrap(queue.makeCommandBuffer())
        readiness.encodeWait(into: consumer)

        producer.commit()
        consumer.commit()

        // CPU 侧等待走完成闩锁，MTLEvent 本身没有 CPU wait 能力。
        XCTAssertTrue(readiness.waitCPU(timeout: 5))
        XCTAssertNil(producer.error)
        XCTAssertNil(consumer.error)

        // Metal 路径不应计入 GL 降级。
        XCTAssertEqual(PipelineDiagnostics.shared.glReadinessStallCount, 0)
    }

    // MARK: - 2.9 GL 令牌：降级必须留痕

    func testGLTokenRecordsStallEvenWhenAlreadyFlushed() {
        let token = GLReadinessToken()
        token.markFlushed()

        XCTAssertTrue(FrameReadiness.glFlushed(token).waitCPU(timeout: 1))
        XCTAssertEqual(PipelineDiagnostics.shared.glReadinessStallCount, 1,
                       "计数用于度量还剩多少帧走 GL 路径，零等待也要计入")
    }

    func testGLTokenWaitUnblocksWhenFlushed() {
        let token = GLReadinessToken()
        let readiness = FrameReadiness.glFlushed(token)

        let unblocked = expectation(description: "GL 令牌被放行")
        DispatchQueue.global().async {
            XCTAssertTrue(readiness.waitCPU(timeout: 5))
            unblocked.fulfill()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            token.markFlushed()
        }

        wait(for: [unblocked], timeout: 10)
        XCTAssertEqual(PipelineDiagnostics.shared.glReadinessStallCount, 1)
        XCTAssertGreaterThan(PipelineDiagnostics.shared.glReadinessStallTotalSeconds, 0)
    }

    func testGLTokenWaitTimesOutWhenNeverFlushed() {
        let token = GLReadinessToken()
        XCTAssertFalse(FrameReadiness.glFlushed(token).waitCPU(timeout: 0.05))
        XCTAssertEqual(PipelineDiagnostics.shared.glReadinessStallCount, 1)
    }

    /// `encodeWait` 在 GL 后端下无法表达 GPU 侧依赖，只能阻塞 CPU。
    /// 这条测试锁住这一事实，避免日后误以为它是零成本的。
    func testGLTokenEncodeWaitBlocksCPU() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let commandBuffer = queue.makeCommandBuffer()
        else {
            throw XCTSkip("当前环境无可用 MTLDevice")
        }

        let token = GLReadinessToken()
        token.markFlushed()
        FrameReadiness.glFlushed(token).encodeWait(into: commandBuffer)
        commandBuffer.commit()

        XCTAssertEqual(PipelineDiagnostics.shared.glReadinessStallCount, 1)
    }

    // MARK: - 闩锁语义

    /// 一次 signal 必须放行全部等待者：同一帧可能被预览与编码同时等待。
    func testLatchBroadcastsToAllWaiters() {
        let latch = CompletionLatch()
        let waiters = (0..<4).map { expectation(description: "waiter \($0)") }

        for waiter in waiters {
            DispatchQueue.global().async {
                XCTAssertTrue(latch.wait(timeout: 5))
                waiter.fulfill()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            latch.signal()
        }

        wait(for: waiters, timeout: 10)
    }

    func testLatchStaysOpenAfterSignal() {
        let latch = CompletionLatch()
        latch.signal()
        XCTAssertTrue(latch.isComplete)
        XCTAssertTrue(latch.wait(timeout: 0))
        XCTAssertTrue(latch.wait(timeout: 0))
    }
}
