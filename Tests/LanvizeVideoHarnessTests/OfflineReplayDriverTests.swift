import CoreVideo
import Metal
import XCTest
@testable import LanvizeVideoCore
@testable import LanvizeVideoHarness

final class OfflineReplayDriverTests: XCTestCase {

    private func makeContext() throws -> GPUContext {
        do {
            return try GPUContext()
        } catch {
            throw XCTSkip("无可用 MTLDevice：\(error)")
        }
    }

    // MARK: - 合成源

    func testSyntheticSourceYieldsDeclaredFrameCount() throws {
        let source = try SyntheticFrameSource(width: 32, height: 24, frameCount: 5)

        var count = 0
        while try source.nextFrame() != nil { count += 1 }

        XCTAssertEqual(count, 5)
        XCTAssertNil(try source.nextFrame(), "序列结束后应持续返回 nil")
    }

    func testSyntheticSourceIsDeterministicAcrossReset() throws {
        let source = try SyntheticFrameSource(width: 32, height: 24, frameCount: 3)
        let comparator = FrameComparator(includesAlpha: true)

        var first: [CVPixelBuffer] = []
        while let frame = try source.nextFrame() { first.append(frame.pixelBuffer) }

        try source.reset()
        var second: [CVPixelBuffer] = []
        while let frame = try source.nextFrame() { second.append(frame.pixelBuffer) }

        XCTAssertEqual(first.count, second.count)
        // 可复现是这个抽象存在的前提：不可复现就无从判定「改造前后逐像素一致」。
        for (index, pair) in zip(first, second).enumerated() {
            let result = try comparator.compare(pair.0, pair.1)
            XCTAssertTrue(result.isPixelIdentical, "第 \(index) 帧不可复现：\(result)")
        }
    }

    func testSyntheticSourceFramesAreIOSurfaceBacked() throws {
        let source = try SyntheticFrameSource(width: 16, height: 16, frameCount: 1)
        let frame = try XCTUnwrap(try source.nextFrame())

        // 没有 IOSurface 背书就绑不出纹理，整条纹理原生链路的前提不成立。
        XCTAssertNotNil(CVPixelBufferGetIOSurface(frame.pixelBuffer))
    }

    func testSyntheticFramesVaryOverTime() throws {
        let source = try SyntheticFrameSource(width: 16, height: 16, frameCount: 2)
        let first = try XCTUnwrap(try source.nextFrame()).pixelBuffer
        let second = try XCTUnwrap(try source.nextFrame()).pixelBuffer

        let result = try FrameComparator().compare(first, second)
        XCTAssertFalse(result.isPixelIdentical, "逐帧相同的素材测不出时间相关的缺陷")
    }

    // MARK: - 驱动

    func testDriverProducesOneOutputFramePerInputFrame() throws {
        let context = try makeContext()
        let source = try SyntheticFrameSource(width: 32, height: 32, frameCount: 4)
        let driver = try OfflineReplayDriver(context: context, width: 32, height: 32)

        let run = try driver.run(source: source, processor: MetalCopyProcessor())

        XCTAssertEqual(run.frames.count, 4)
        XCTAssertEqual(run.metrics.frameCount, 4)
    }

    func testCopyProcessorOutputIsPixelIdenticalToInput() throws {
        let context = try makeContext()
        let source = try SyntheticFrameSource(width: 48, height: 32, frameCount: 3)
        let driver = try OfflineReplayDriver(context: context, width: 48, height: 32)

        // 逐帧留下输入，供与输出比对。
        var inputs: [CVPixelBuffer] = []
        while let frame = try source.nextFrame() { inputs.append(frame.pixelBuffer) }
        try source.reset()

        let run = try driver.run(source: source, processor: MetalCopyProcessor())
        XCTAssertEqual(run.frames.count, inputs.count)

        let comparator = FrameComparator()
        for (index, output) in run.frames.enumerated() {
            let result = try comparator.compare(inputs[index], output.pixelBuffer)
            XCTAssertTrue(result.isPixelIdentical,
                          "拷贝处理器不应改变像素，第 \(index) 帧：\(result)")
        }
    }

    func testDriverRunsWithoutProcessorToMeasureFixedOverhead() throws {
        let context = try makeContext()
        let source = try SyntheticFrameSource(width: 16, height: 16, frameCount: 3)
        let driver = try OfflineReplayDriver(context: context, width: 16, height: 16)

        let run = try driver.run(source: source, processor: nil)

        XCTAssertEqual(run.metrics.frameCount, 3)
        XCTAssertEqual(run.frames.count, 3)
    }

    func testDriverCanSkipRetainingFrames() throws {
        let context = try makeContext()
        let source = try SyntheticFrameSource(width: 16, height: 16, frameCount: 6)
        let driver = try OfflineReplayDriver(context: context, width: 16, height: 16)

        let run = try driver.run(source: source,
                                 processor: MetalCopyProcessor(),
                                 retainsOutputFrames: false)

        XCTAssertTrue(run.frames.isEmpty)
        XCTAssertEqual(run.metrics.frameCount, 6, "不留帧也要照常出指标")
    }

    // MARK: - 后端 A/B

    func testSameProcessorTwiceIsPixelIdentical() throws {
        let context = try makeContext()
        let source = try SyntheticFrameSource(width: 32, height: 32, frameCount: 3)
        let driver = try OfflineReplayDriver(context: context, width: 32, height: 32)

        let comparison = try driver.compareBackends(source: source,
                                                    baseline: MetalCopyProcessor(),
                                                    candidate: MetalCopyProcessor())

        XCTAssertEqual(comparison.perFrame.count, 3)
        XCTAssertTrue(comparison.isPixelIdentical, "同一处理器跑两遍必须完全一致")
        XCTAssertTrue(try XCTUnwrap(comparison.worstFrame).comparison.psnr.isInfinite)
    }

    func testDifferingBackendsAreReportedWithWorstFrame() throws {
        let context = try makeContext()
        let source = try SyntheticFrameSource(width: 32, height: 32, frameCount: 3)
        let driver = try OfflineReplayDriver(context: context, width: 32, height: 32)

        // nil 处理器不写输出，输出帧保持池给的初始内容——与拷贝结果不同。
        let comparison = try driver.compareBackends(source: source,
                                                    baseline: MetalCopyProcessor(),
                                                    candidate: nil)

        XCTAssertFalse(comparison.isPixelIdentical)
        let worst = try XCTUnwrap(comparison.worstFrame)
        XCTAssertFalse(worst.comparison.isPixelIdentical)
    }

    // MARK: - 指标

    func testMetricsPercentilesUseNearestRankWithoutInterpolation() {
        let samples = (1...10).map { index in
            ReplayMetrics.Sample(frameIndex: index - 1,
                                 encodeSeconds: Double(index) / 1000,
                                 wallSeconds: Double(index) / 1000,
                                 gpuSeconds: Double(index) / 1000)
        }
        let distribution = ReplayMetrics(samples: samples).wallSeconds

        XCTAssertEqual(distribution.count, 10)
        XCTAssertEqual(distribution.minimum, 0.001, accuracy: 1e-12)
        XCTAssertEqual(distribution.maximum, 0.010, accuracy: 1e-12)
        // 最近秩：P50 取第 ceil(0.5*10)=5 个（1-based），即 0.005。
        XCTAssertEqual(distribution.p50, 0.005, accuracy: 1e-12)
        XCTAssertEqual(distribution.p95, 0.010, accuracy: 1e-12)
        XCTAssertEqual(distribution.p99, 0.010, accuracy: 1e-12)
        XCTAssertEqual(distribution.mean, 0.0055, accuracy: 1e-12)
    }

    func testEmptyMetricsDoNotCrash() {
        let distribution = ReplayMetrics(samples: []).gpuSeconds
        XCTAssertEqual(distribution.count, 0)
        XCTAssertEqual(distribution.p50, 0)
        XCTAssertEqual(distribution.mean, 0)
    }
}
