import CoreVideo
import Metal
import XCTest
@testable import LanvizeVideoCore
@testable import LanvizeVideoHarness

final class DiffReportWriterTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diff-report-tests-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        if let directory, FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func makeContext() throws -> GPUContext {
        do {
            return try GPUContext()
        } catch {
            throw XCTSkip("无可用 MTLDevice：\(error)")
        }
    }

    /// 一致的那条路：写摘要，不写热力图。
    private func makeIdenticalComparison(_ context: GPUContext) throws -> ArmComparison {
        let driver = try OfflineReplayDriver(context: context, width: 16, height: 16)
        let source = try SyntheticFrameSource(width: 16, height: 16, frameCount: 3)
        return try driver.compareBackends(source: source,
                                          baseline: MetalCopyProcessor(),
                                          candidate: MetalCopyProcessor())
    }

    /// 有差异的那条路：BGRA→NV12→BGRA 往返，色度子采样必然产生差异。
    private func makeDifferingComparison(_ context: GPUContext) throws -> ArmComparison {
        let driver = try OfflineReplayDriver(context: context, width: 32, height: 32)
        let upstream = try SyntheticFrameSource(width: 32, height: 32, frameCount: 3,
                                               pattern: .gradient)
        let roundTrip = try TransformingFrameSource.normalized(
            from: try TransformingFrameSource.nv12(from: upstream, context: context),
            context: context
        )
        return try driver.compare(
            baseline: ComparisonArm(name: "原始", source: upstream,
                                    processor: MetalCopyProcessor()),
            candidate: ComparisonArm(name: "往返", source: roundTrip,
                                     processor: MetalCopyProcessor())
        )
    }

    func testIdenticalComparisonWritesSummaryAndNoHeatmaps() throws {
        let context = try makeContext()
        let report = try DiffReportWriter().write(try makeIdenticalComparison(context),
                                                 to: directory,
                                                 label: "7.6-probe")

        XCTAssertTrue(report.isPixelIdentical)
        // 一致时不写热力图：一叠纯黑的图对诊断毫无帮助，只会让报告目录显得有内容。
        XCTAssertTrue(report.heatmapURLs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: report.summaryURL.path))

        let summary = try String(contentsOf: report.summaryURL, encoding: .utf8)
        XCTAssertTrue(summary.contains("7.6-probe"))
        XCTAssertTrue(summary.contains("通过"))
        XCTAssertTrue(summary.contains("baseline"), "臂名应出现在摘要里")
    }

    func testDifferingComparisonWritesHeatmapsAndMarksFailure() throws {
        let context = try makeContext()
        let report = try DiffReportWriter().write(try makeDifferingComparison(context),
                                                 to: directory,
                                                 label: "9b.5-probe",
                                                 notes: "iPhone 17 模拟器\n合成渐变")

        XCTAssertFalse(report.isPixelIdentical)
        XCTAssertFalse(report.heatmapURLs.isEmpty)
        for url in report.heatmapURLs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(url.pathExtension, "png")
        }

        let summary = try String(contentsOf: report.summaryURL, encoding: .utf8)
        XCTAssertTrue(summary.contains("失败"))
        XCTAssertTrue(summary.contains("最差帧"))
        // 备注必须落进报告：不写明设备与配置的报告几周后无法归因。
        XCTAssertTrue(summary.contains("iPhone 17 模拟器"))
        XCTAssertTrue(summary.contains("合成渐变"))
        XCTAssertTrue(summary.contains("原始"))
        XCTAssertTrue(summary.contains("往返"))
    }

    func testHeatmapCountIsCappedAndWorstFrameComesFirst() throws {
        let context = try makeContext()
        let comparison = try makeDifferingComparison(context)
        let report = try DiffReportWriter(maximumHeatmapCount: 1).write(
            comparison, to: directory, label: "capped"
        )

        XCTAssertEqual(report.heatmapURLs.count, 1)
        // 上限生效时取的是最差那帧，不是第一帧——只有末尾出问题时取前 N 帧会写出全黑图。
        let worst = try XCTUnwrap(comparison.worstFrame)
        XCTAssertTrue(
            report.heatmapURLs[0].lastPathComponent.contains(String(format: "frame%04d", worst.index)),
            "上限内应优先写最差帧，实际 \(report.heatmapURLs[0].lastPathComponent)"
        )

        let summary = try String(contentsOf: report.summaryURL, encoding: .utf8)
        XCTAssertTrue(summary.contains("按上限只写了"), "截断这件事必须写进报告，否则读者会以为只有一帧有差异")
    }

    func testEmptyComparisonIsRejectedRatherThanReportedAsPass() throws {
        let empty = ArmComparison(baselineName: "a", candidateName: "b",
                                  baseline: ReplayRun(frames: [],
                                                      metrics: ReplayMetrics(samples: [])),
                                  candidate: ReplayRun(frames: [],
                                                       metrics: ReplayMetrics(samples: [])),
                                  perFrame: [])

        // 零帧不是「通过」：素材路径写错、reader 拒了输出配置都会得到零帧。
        XCTAssertFalse(empty.isPixelIdentical)
        XCTAssertThrowsError(try DiffReportWriter().write(empty,
                                                         to: directory,
                                                         label: "empty"))
    }

    func testReportDirectoryIsCreatedIfMissing() throws {
        let context = try makeContext()
        let nested = directory.appendingPathComponent("a/b/c")
        XCTAssertFalse(FileManager.default.fileExists(atPath: nested.path))

        let report = try DiffReportWriter().write(try makeIdenticalComparison(context),
                                                 to: nested,
                                                 label: "nested")

        XCTAssertTrue(FileManager.default.fileExists(atPath: report.summaryURL.path))
    }
}
