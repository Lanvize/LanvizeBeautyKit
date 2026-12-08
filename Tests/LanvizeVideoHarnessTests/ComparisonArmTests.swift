import CoreVideo
import Metal
import XCTest
@testable import LanvizeVideoCore
@testable import LanvizeVideoHarness

/// 覆盖「按臂对比」这条新轴（任务 1.6）。
///
/// 旧的 `compareBackends` 只能换处理器，而 9b.5 要换的是**入口格式**。本文件里最要紧的
/// 一条是 `testSameConversionInEitherPositionIsPixelIdentical`：它验证的不是被测代码，
/// 而是**这套对比机制本身公平**——同一个转换放在源侧还是处理器侧，输出必须逐像素相同。
/// 这一条不过，9b.5 拿到的任何「不一致」都无法归因。
final class ComparisonArmTests: XCTestCase {

    private func makeContext() throws -> GPUContext {
        do {
            return try GPUContext()
        } catch {
            throw XCTSkip("无可用 MTLDevice：\(error)")
        }
    }

    private func makeDriver(_ context: GPUContext,
                            width: Int,
                            height: Int) throws -> OfflineReplayDriver {
        try OfflineReplayDriver(context: context, width: width, height: height)
    }

    // MARK: - TransformingFrameSource

    func testTransformingSourcePreservesFrameCountAndDimensions() throws {
        let context = try makeContext()
        let upstream = try SyntheticFrameSource(width: 32, height: 24, frameCount: 4)
        let nv12 = try TransformingFrameSource.nv12(from: upstream, context: context)

        var count = 0
        while let frame = try nv12.nextFrame() {
            XCTAssertEqual(CVPixelBufferGetWidth(frame.pixelBuffer), 32)
            XCTAssertEqual(CVPixelBufferGetHeight(frame.pixelBuffer), 24)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame.pixelBuffer),
                           kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            count += 1
        }
        XCTAssertEqual(count, 4)
        XCTAssertEqual(nv12.frameCount, 4, "帧数应透传上游")
    }

    func testTransformingSourceOutputIsIOSurfaceBacked() throws {
        let context = try makeContext()
        let upstream = try SyntheticFrameSource(width: 16, height: 16, frameCount: 1)
        let nv12 = try TransformingFrameSource.nv12(from: upstream, context: context)
        let frame = try XCTUnwrap(try nv12.nextFrame())

        // 转换级的产物同样要能绑纹理，否则它只能喂给 CPU 消费者，接不进链路。
        XCTAssertNotNil(CVPixelBufferGetIOSurface(frame.pixelBuffer))
    }

    func testTransformingSourceResetReplaysIdenticalSequence() throws {
        let context = try makeContext()
        let upstream = try SyntheticFrameSource(width: 32, height: 32, frameCount: 3)
        let source = try TransformingFrameSource.normalized(
            from: try TransformingFrameSource.nv12(from: upstream, context: context),
            context: context
        )
        let comparator = FrameComparator()

        var first: [CVPixelBuffer] = []
        while let frame = try source.nextFrame() { first.append(frame.pixelBuffer) }
        try source.reset()
        var second: [CVPixelBuffer] = []
        while let frame = try source.nextFrame() { second.append(frame.pixelBuffer) }

        XCTAssertEqual(first.count, 3)
        XCTAssertEqual(first.count, second.count)
        // reset 必须一路透传到最上游，否则两条臂共用一条源时第二条会拿到空序列。
        for (index, pair) in zip(first, second).enumerated() {
            let result = try comparator.compare(pair.0, pair.1)
            XCTAssertTrue(result.isPixelIdentical, "第 \(index) 帧不可复现：\(result)")
        }
    }

    func testTransformingSourceYieldsDistinctBuffersPerFrame() throws {
        let context = try makeContext()
        let upstream = try SyntheticFrameSource(width: 16, height: 16, frameCount: 3)
        let nv12 = try TransformingFrameSource.nv12(from: upstream, context: context)

        // 同时持有全部帧——回放的比对阶段正是这样用的。若池复用了同一块，
        // 后写的内容会覆盖先前的帧，表现为「所有帧都一样」。
        var buffers: [CVPixelBuffer] = []
        while let frame = try nv12.nextFrame() { buffers.append(frame.pixelBuffer) }

        XCTAssertEqual(buffers.count, 3)
        let identities = Set(buffers.map { ObjectIdentifier($0) })
        XCTAssertEqual(identities.count, 3, "同时在用的帧不得是同一块缓冲")
    }

    // MARK: - 机制的公平性

    /// 同一个转换放在源侧或处理器侧，输出必须逐像素相同。
    ///
    /// 这正是 9b.5 的拓扑：
    /// ```
    ///   同一段 NV12 ─┬─ 归一化臂：源侧跑 YCbCrToBGRA ─▶ 拷贝处理器 ─▶ BGRA
    ///                └─ 直入臂：  源原样 NV12 ─▶ 处理器跑 YCbCrToBGRA ─▶ BGRA
    /// ```
    /// 生产里「直入臂」的换算在 GL 的 fragment shader 里、「归一化臂」在 Metal kernel 里，
    /// 两份实现共用 `YCbCrToRGBParameters` 一套系数。此处两侧都用 Metal 那份，
    /// 所以测的是**位置无关性**——机制公平。不一致就说明差异来自对比流程自身，
    /// 那时 9b.5 的读数全部作废。
    func testSameConversionInEitherPositionIsPixelIdentical() throws {
        let context = try makeContext()
        let upstream = try SyntheticFrameSource(width: 32, height: 32, frameCount: 3)
        let nv12 = try TransformingFrameSource.nv12(from: upstream, context: context)
        let driver = try makeDriver(context, width: 32, height: 32)

        let comparison = try driver.compare(
            baseline: ComparisonArm(name: "归一化在源侧",
                                    source: try TransformingFrameSource.normalized(
                                        from: nv12, context: context),
                                    processor: MetalCopyProcessor()),
            candidate: ComparisonArm(name: "归一化在处理器侧",
                                     source: nv12,
                                     processor: try YCbCrToBGRAConverter(context: context))
        )

        XCTAssertEqual(comparison.perFrame.count, 3)
        XCTAssertTrue(comparison.isPixelIdentical,
                      "对比机制不公平，最差帧：\(String(describing: comparison.worstFrame))")
        XCTAssertEqual(comparison.baselineName, "归一化在源侧")
        XCTAssertEqual(comparison.candidateName, "归一化在处理器侧")
        XCTAssertTrue(comparison.differingFrameIndices.isEmpty)
    }

    /// 4:2:0 子采样确实有损——用来确认上一条的「一致」不是因为比较器钝。
    ///
    /// 若比较器对色度差异不敏感，上一条会假通过。这一条走 BGRA→NV12→BGRA 一个来回，
    /// 断言它**必然**被检出为不一致：色度按 2×2 块平均，渐变图案上不可能无损。
    func testChromaSubsamplingRoundTripIsDetectedAsDifferent() throws {
        let context = try makeContext()
        let upstream = try SyntheticFrameSource(width: 32, height: 32, frameCount: 2,
                                               pattern: .gradient)
        let roundTrip = try TransformingFrameSource.normalized(
            from: try TransformingFrameSource.nv12(from: upstream, context: context),
            context: context
        )
        let driver = try makeDriver(context, width: 32, height: 32)

        let comparison = try driver.compare(
            baseline: ComparisonArm(name: "原始 BGRA",
                                    source: upstream,
                                    processor: MetalCopyProcessor()),
            candidate: ComparisonArm(name: "NV12 往返后",
                                     source: roundTrip,
                                     processor: MetalCopyProcessor())
        )

        XCTAssertFalse(comparison.isPixelIdentical,
                       "色度子采样有损，比较器必须检出——检不出说明它对色度不敏感")
        let worst = try XCTUnwrap(comparison.worstFrame)
        XCTAssertFalse(worst.comparison.psnr.isInfinite)
    }

    // MARK: - 错位对齐的防护

    func testMismatchedArmFrameCountsThrowRatherThanMisalign() throws {
        let context = try makeContext()
        let driver = try makeDriver(context, width: 16, height: 16)
        let short = try SyntheticFrameSource(width: 16, height: 16, frameCount: 2)
        let long = try SyntheticFrameSource(width: 16, height: 16, frameCount: 5)

        // 帧数不等时逐帧配对会把之后的帧全部错位，差异遍布全序列、看起来像算法变了。
        // 拒绝比较比给出一份误导性报告便宜得多。
        XCTAssertThrowsError(
            try driver.compare(
                baseline: ComparisonArm(name: "短", source: short, processor: nil),
                candidate: ComparisonArm(name: "长", source: long, processor: nil)
            )
        ) { error in
            guard case ReplayError.armFrameCountMismatch(let baseline, let candidate) =
                    error as? ReplayError ?? .missingArmError else {
                return XCTFail("应抛 armFrameCountMismatch，实际 \(error)")
            }
            XCTAssertEqual(baseline.count, 2)
            XCTAssertEqual(candidate.count, 5)
            XCTAssertTrue("\(error)".contains("错位"), "错误文案应指出错位对齐这个后果")
        }
    }

    func testCompareBackendsStillWorksAsTheSharedSourceSpecialCase() throws {
        let context = try makeContext()
        let driver = try makeDriver(context, width: 16, height: 16)
        let source = try SyntheticFrameSource(width: 16, height: 16, frameCount: 3)

        // 7.6 是这个形状：同一素材，两个不同的处理器对象。
        let comparison = try driver.compareBackends(source: source,
                                                    baseline: MetalCopyProcessor(),
                                                    candidate: MetalCopyProcessor())

        XCTAssertEqual(comparison.perFrame.count, 3)
        XCTAssertTrue(comparison.isPixelIdentical)
    }
}

private extension ReplayError {
    /// `XCTAssertThrowsError` 的闭包里做 `as?` 转换需要一个失败分支的占位值。
    static let missingArmError = ReplayError.outputFrameUnavailable(frameIndex: -1)
}
