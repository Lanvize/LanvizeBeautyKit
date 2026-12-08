import CoreMedia
import Metal
import XCTest
@testable import LanvizeVideoHarness
import LanvizeVideoCore

/// 故意需要主线程才能推进的处理器。用来证明探针真的能抓到主线程依赖——
/// 一个永远通过的探针没有价值。
private final class MainThreadDependentProcessor: FrameProcessor {
    private let inner = MetalCopyProcessor()

    func encode(into commandBuffer: MTLCommandBuffer,
                input: VideoFrame,
                output: VideoFrame) throws {
        // 同步等一次主线程派发。主线程被硬阻塞时这里永远不返回。
        DispatchQueue.main.sync {}
        try inner.encode(into: commandBuffer, input: input, output: output)
    }
}

private final class PartialFidelityProcessor: FrameProcessor {
    private let inner = MetalCopyProcessor()

    var commandBufferFidelity: CommandBufferFidelity {
        .partial(reason: "测试用：模拟 GL 后端在命令缓冲之外做工作")
    }

    func encode(into commandBuffer: MTLCommandBuffer,
                input: VideoFrame,
                output: VideoFrame) throws {
        try inner.encode(into: commandBuffer, input: input, output: output)
    }
}

final class HeadlessProcessingProbeTests: XCTestCase {

    private var context: GPUContext!

    override func setUpWithError() throws {
        do {
            context = try GPUContext()
        } catch {
            throw XCTSkip("无可用 MTLDevice：\(error)")
        }
    }

    override func tearDown() {
        context = nil
        super.tearDown()
    }

    private func makeSource(width: Int, height: Int) throws -> SyntheticFrameSource {
        try SyntheticFrameSource(width: width, height: height,
                                 frameCount: 8, pattern: .gradient)
    }

    /// 4.7 的正向验证：无视图、无窗口、主线程硬阻塞下完成多帧处理。
    func testMetalProcessorCompletesWithMainThreadBlocked() throws {
        let probe = HeadlessProcessingProbe(timeout: 10)
        let report = try probe.run(context: context,
                                   processor: MetalCopyProcessor(),
                                   source: try makeSource(width: 64, height: 64),
                                   frameCount: 5,
                                   width: 64, height: 64)

        XCTAssertTrue(report.passed)
        XCTAssertEqual(report.framesProcessed, 5)
        XCTAssertTrue(report.processedOffMainThread)
        XCTAssertNil(report.failure)
        XCTAssertEqual(report.commandBufferFidelity, .complete)
    }

    /// 探针本身的有效性：对一个真的依赖主线程的处理器，它必须失败。
    ///
    /// 少了这条，上面那个测试无法区分「处理器不依赖主线程」和「探针没在检查」。
    func testProbeDetectsMainThreadDependency() throws {
        let probe = HeadlessProcessingProbe(timeout: 2)

        XCTAssertThrowsError(
            try probe.run(context: context,
                          processor: MainThreadDependentProcessor(),
                          source: try makeSource(width: 32, height: 32),
                          frameCount: 3,
                          width: 32, height: 32)
        ) { error in
            guard case HeadlessProcessingProbe.ProbeError.timedOutWithMainThreadBlocked =
                    error else {
                return XCTFail("应抛 timedOutWithMainThreadBlocked，实际：\(error)")
            }
        }
    }

    func testProbeMustRunOnMainThread() throws {
        let probe = HeadlessProcessingProbe(timeout: 2)
        let expectation = expectation(description: "off-main invocation rejected")

        let source = try SyntheticFrameSource(width: 32, height: 32,
                                             frameCount: 2, pattern: .gradient)
        DispatchQueue.global().async { [context] in
            defer { expectation.fulfill() }
            do {
                _ = try probe.run(context: context!,
                                  processor: MetalCopyProcessor(),
                                  source: source,
                                  frameCount: 1,
                                  width: 32, height: 32)
                XCTFail("从非主线程调用应被拒绝")
            } catch HeadlessProcessingProbe.ProbeError.mustBeInvokedFromMainThread {
                // 期望路径
            } catch {
                XCTFail("应抛 mustBeInvokedFromMainThread，实际：\(error)")
            }
        }

        wait(for: [expectation], timeout: 5)
    }

    /// 探针须原样报出处理器声明的保真度——GL 后端靠它把「工作在命令缓冲之外」传出来。
    func testReportCarriesDeclaredFidelity() throws {
        let probe = HeadlessProcessingProbe(timeout: 10)
        let report = try probe.run(context: context,
                                   processor: PartialFidelityProcessor(),
                                   source: try makeSource(width: 32, height: 32),
                                   frameCount: 2,
                                   width: 32, height: 32)

        XCTAssertTrue(report.passed)
        XCTAssertFalse(report.commandBufferFidelity.isComplete)
        guard case .partial(let reason) = report.commandBufferFidelity else {
            return XCTFail("应为 .partial")
        }
        XCTAssertFalse(reason.isEmpty, "reason 用于打点定位，不得为空")
    }

    /// 虚拟背景也须满足「仅处理不渲染」——它是本提案里第一个非拷贝的真实处理器。
    func testVirtualBackgroundIsHeadless() throws {
        final class NoMaskProvider: SegmentationProvider {
            func submit(_ frame: VideoFrame) {}
            func currentState() -> SegmentationState { .pending }
            func reset() {}
        }

        let feature = try VirtualBackgroundFeature(context: context,
                                                  provider: NoMaskProvider())
        let probe = HeadlessProcessingProbe(timeout: 10)
        let report = try probe.run(context: context,
                                   processor: feature,
                                   source: try makeSource(width: 64, height: 64),
                                   frameCount: 4,
                                   width: 64, height: 64)

        XCTAssertTrue(report.passed)
        XCTAssertEqual(report.framesProcessed, 4)
    }
}
