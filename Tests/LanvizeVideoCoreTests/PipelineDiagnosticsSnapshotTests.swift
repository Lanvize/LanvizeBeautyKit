import XCTest

@testable import LanvizeVideoCore

/// `PipelineDiagnostics.snapshot` 是真机排查时仅有的两个观测出口之一
/// （另一个是 Instruments 的 signpost）——宿主里没有任何地方读这些计数器。
/// 它在设备上出错会让整轮验证失去依据，而那时已经来不及，故在这里守住。
final class PipelineDiagnosticsSnapshotTests: XCTestCase {

    override func setUp() {
        super.setUp()
        PipelineDiagnostics.shared.resetCounters()
    }

    override func tearDown() {
        PipelineDiagnostics.shared.resetCounters()
        super.tearDown()
    }

    /// 一帧都没跑时取快照不得除零。真机上第一次 `po` 往往就发生在这个状态。
    func testEmptySnapshotHasZeroRatioAndNoCounts() {
        let snapshot = PipelineDiagnostics.shared.snapshot

        XCTAssertEqual(snapshot.glBackendFrames, 0)
        XCTAssertEqual(snapshot.glOutputTargetFallbacks, 0)
        XCTAssertEqual(snapshot.outputTargetFallbackRatio, 0)
        XCTAssertFalse(snapshot.description.isEmpty)
    }

    func testSnapshotReflectsEveryCounter() {
        let diagnostics = PipelineDiagnostics.shared

        for _ in 0..<10 { diagnostics.recordGLBackendFrame() }
        for _ in 0..<3 { diagnostics.recordGLOutputTargetFallback() }
        for _ in 0..<2 { diagnostics.recordGLReadbackRoundTrip() }
        diagnostics.recordGLReadinessStall(seconds: 0.25)
        diagnostics.recordSuspectedSharedQueue(queueWaitSeconds: 0.01)
        diagnostics.recordFramePoolExpansion(inUseFrames: 7, initialDepth: 5)
        diagnostics.recordSinkDeclarationBreach(sinkName: "preview", declared: 1, observed: 4)
        diagnostics.recordDroppedFrame(reason: "test")

        let snapshot = diagnostics.snapshot
        XCTAssertEqual(snapshot.glBackendFrames, 10)
        XCTAssertEqual(snapshot.glOutputTargetFallbacks, 3)
        XCTAssertEqual(snapshot.glReadbackRoundTrips, 2)
        XCTAssertEqual(snapshot.glReadinessStalls, 1)
        XCTAssertEqual(snapshot.glReadinessStallSeconds, 0.25, accuracy: 1e-9)
        XCTAssertEqual(snapshot.suspectedSharedQueues, 1)
        XCTAssertEqual(snapshot.framePoolExpansions, 1)
        XCTAssertEqual(snapshot.sinkDeclarationBreaches, 1)
        XCTAssertEqual(snapshot.droppedFrames, 1)
        XCTAssertEqual(snapshot.outputTargetFallbackRatio, 0.3, accuracy: 1e-9)
    }

    /// 快照存在的理由就是这个比值可信：逐个读公开属性是九次独立加锁，
    /// 真机上处理链正在跑，九次之间会插进若干帧。这里锁定「一次取全」的语义——
    /// 快照取出后再记录新事件，不得回头改变已取出的那一份。
    func testSnapshotIsAnImmutableValue() {
        let diagnostics = PipelineDiagnostics.shared
        for _ in 0..<4 { diagnostics.recordGLBackendFrame() }

        let taken = diagnostics.snapshot
        for _ in 0..<100 { diagnostics.recordGLBackendFrame() }

        XCTAssertEqual(taken.glBackendFrames, 4)
        XCTAssertEqual(diagnostics.snapshot.glBackendFrames, 104)
    }

    /// 打印出来要能直接看懂：两条硬判据必须现身，否则设备旁的人得回来翻源码。
    func testDescriptionCarriesTheTwoHardCriteria() {
        let text = PipelineDiagnostics.shared.snapshot.description

        XCTAssertTrue(text.contains("gl-output-target-fallback"))
        XCTAssertTrue(text.contains("gl-readback-roundtrip"))
        XCTAssertTrue(text.contains("resetCounters()"))
    }

    func testResetClearsSnapshot() {
        let diagnostics = PipelineDiagnostics.shared
        diagnostics.recordGLBackendFrame()
        diagnostics.recordGLReadinessStall(seconds: 1)

        diagnostics.resetCounters()

        let snapshot = diagnostics.snapshot
        XCTAssertEqual(snapshot.glBackendFrames, 0)
        XCTAssertEqual(snapshot.glReadinessStalls, 0)
        XCTAssertEqual(snapshot.glReadinessStallSeconds, 0)
    }
}
