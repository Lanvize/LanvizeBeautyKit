import CoreMedia
import CoreVideo
import Metal
import XCTest

@testable import LanvizeVideoCore

final class FramePoolTests: XCTestCase {

    private var context: GPUContext!

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("当前环境无可用 MTLDevice")
        }
        context = try GPUContext()
        PipelineDiagnostics.shared.resetCounters()
    }

    override func tearDown() {
        context = nil
        super.tearDown()
    }

    private func makePool(sinkDeclarations: [SinkFrameDeclaration],
                          format: VideoPixelFormat = .bgra,
                          width: Int = 64,
                          height: Int = 48,
                          inFlight: Int = 1,
                          memoryBudget: Int = FramePoolBudget.defaultMemoryBudgetBytes)
        throws -> FramePool {
        let budget = FramePoolBudget(format: format,
                                     width: width,
                                     height: height,
                                     sinkDeclarations: sinkDeclarations,
                                     inFlightProcessingFrames: inFlight,
                                     memoryBudgetBytes: memoryBudget)
        return try FramePool(context: context,
                             format: format,
                             width: width,
                             height: height,
                             budget: budget)
    }

    private var metadata: VideoFrameMetadata {
        VideoFrameMetadata(timestamp: .zero, colorSpace: VideoColorSpace(matrix: .bt709))
    }

    // MARK: - 5.3 池深推导

    func testInitialDepthIsLargestSinkDemandPlusInFlightPlusOne() {
        let budget = FramePoolBudget(
            format: .bgra,
            width: 1280,
            height: 720,
            sinkDeclarations: [
                SinkFrameDeclaration(name: "preview", maximumHeldFrames: 1),
                SinkFrameDeclaration(name: "webrtc", maximumHeldFrames: 3),
            ],
            inFlightProcessingFrames: 1
        )

        XCTAssertEqual(budget.initialDepth, 5, "max(3) + 在途 1 + 生产中 1")
        XCTAssertEqual(budget.hardLimit, 10, "硬上限为初始的两倍")
        XCTAssertFalse(budget.isClampedByMemoryBudget)
    }

    /// 5.4 双输出分支的占用须单独计入，否则贴纸镜像那类场景会一路扩张。
    func testOutputBranchesMultiplySinkDemand() {
        let single = SinkFrameDeclaration(name: "recorder", maximumHeldFrames: 2)
        let mirrored = SinkFrameDeclaration(name: "recorder",
                                            maximumHeldFrames: 2,
                                            outputBranches: 2)

        XCTAssertEqual(single.effectiveHeldFrames, 2)
        XCTAssertEqual(mirrored.effectiveHeldFrames, 4)

        let budget = FramePoolBudget(format: .bgra, width: 1280, height: 720,
                                     sinkDeclarations: [mirrored],
                                     inFlightProcessingFrames: 1)
        XCTAssertEqual(budget.initialDepth, 6)
    }

    func testBytesPerFrameMatchesFormatLayout() {
        let bgra = FramePoolBudget(format: .bgra, width: 1920, height: 1080,
                                   sinkDeclarations: [])
        let nv12 = FramePoolBudget(format: .nv12VideoRange, width: 1920, height: 1080,
                                   sinkDeclarations: [])

        XCTAssertEqual(bgra.bytesPerFrame, 1920 * 1080 * 4)
        // NV12 为 1.5 字节/像素：Y 全分辨率 1 字节 + UV 四分之一分辨率 2 字节。
        XCTAssertEqual(nv12.bytesPerFrame, 1920 * 1080 + 960 * 540 * 2)
    }

    /// 5.4 的另一半：1080p 下预算不足时硬上限必须被下调，且这件事要可见。
    func testHardLimitIsClampedByMemoryBudget() {
        let budget = FramePoolBudget(
            format: .bgra,
            width: 1920,
            height: 1080,
            sinkDeclarations: [SinkFrameDeclaration(name: "webrtc",
                                                    maximumHeldFrames: 4,
                                                    outputBranches: 2)],
            inFlightProcessingFrames: 2,
            memoryBudgetBytes: 100 * 1024 * 1024
        )

        XCTAssertEqual(budget.initialDepth, 11)
        XCTAssertTrue(budget.isClampedByMemoryBudget, "22 帧 1080p BGRA 约 182MB，超出 100MB 预算")
        XCTAssertLessThan(budget.hardLimit, budget.initialDepth * 2)
        XCTAssertGreaterThanOrEqual(budget.hardLimit, budget.initialDepth,
                                    "下调不得低于初始池深，否则起步即丢帧")
    }

    // MARK: - 5.1 ARC 归还

    func testFrameIsReturnedWhenReleased() throws {
        let pool = try makePool(sinkDeclarations: [
            SinkFrameDeclaration(name: "preview", maximumHeldFrames: 1)
        ])

        do {
            let frame = try pool.acquire(metadata: metadata)
            XCTAssertNotNil(frame)
            XCTAssertEqual(pool.statistics.inUseFrames, 1)
        }
        XCTAssertEqual(pool.statistics.inUseFrames, 0, "帧出作用域即应归还，无需显式调用")
    }

    /// 归还可能发生在任意线程——第三方 SDK 不保证在处理队列上释放。
    func testReturnIsThreadSafe() throws {
        let pool = try makePool(sinkDeclarations: [
            SinkFrameDeclaration(name: "webrtc", maximumHeldFrames: 4)
        ])

        let iterations = 200
        let finished = expectation(description: "并发取放完成")
        finished.expectedFulfillmentCount = iterations

        let queue = DispatchQueue(label: "test.concurrent", attributes: .concurrent)
        for _ in 0..<iterations {
            queue.async {
                do {
                    _ = try pool.acquire(metadata: self.metadata)
                } catch {
                    XCTFail("取帧失败：\(error)")
                }
                finished.fulfill()
            }
        }
        wait(for: [finished], timeout: 30)

        // 所有帧都已出作用域，占用须归零。
        let settled = expectation(description: "归还落定")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 5)
        XCTAssertEqual(pool.statistics.inUseFrames, 0)
    }

    /// 归还必须发生在纹理绑定释放之后，否则池认为缓冲仍在用而一路新分配。
    func testFrameWithBoundTexturesStillReturns() throws {
        let pool = try makePool(sinkDeclarations: [
            SinkFrameDeclaration(name: "preview", maximumHeldFrames: 1)
        ])

        do {
            let frame = try XCTUnwrap(pool.acquire(metadata: metadata))
            _ = try frame.planeTextures()
            XCTAssertEqual(frame.boundPlaneCount, 1)
        }
        XCTAssertEqual(pool.statistics.inUseFrames, 0)
    }

    // MARK: - 5.2 扩张、硬上限、丢帧

    func testExceedingInitialDepthExpandsAndReportsIt() throws {
        let pool = try makePool(sinkDeclarations: [
            SinkFrameDeclaration(name: "preview", maximumHeldFrames: 1)
        ])
        XCTAssertEqual(pool.budget.initialDepth, 3)

        var held: [VideoFrame] = []
        for _ in 0..<4 {
            held.append(try XCTUnwrap(pool.acquire(metadata: metadata)))
        }

        XCTAssertEqual(pool.statistics.inUseFrames, 4)
        XCTAssertGreaterThan(pool.statistics.expansionCount, 0)
        XCTAssertGreaterThan(PipelineDiagnostics.shared.framePoolExpansionCount, 0)
        XCTAssertGreaterThan(pool.statistics.declarationExceededCount, 0,
                             "峰值超过初始池深必须可见")
    }

    /// 触达硬上限返回 nil 而非抛错：背压丢帧是预期内的稳态行为。
    func testHardLimitDropsFramesInsteadOfThrowing() throws {
        let pool = try makePool(sinkDeclarations: [
            SinkFrameDeclaration(name: "preview", maximumHeldFrames: 1)
        ])
        let hardLimit = pool.budget.hardLimit

        var held: [VideoFrame] = []
        for _ in 0..<hardLimit {
            held.append(try XCTUnwrap(pool.acquire(metadata: metadata)))
        }

        XCTAssertNil(try pool.acquire(metadata: metadata), "超出硬上限应丢帧")
        XCTAssertEqual(pool.statistics.backpressureDropCount, 1)
        XCTAssertGreaterThan(PipelineDiagnostics.shared.droppedFrameCount, 0)

        // 放掉一帧后应恢复供给。
        held.removeLast()
        XCTAssertNotNil(try pool.acquire(metadata: metadata))
    }

    func testPeakOccupancyIsRecorded() throws {
        let pool = try makePool(sinkDeclarations: [
            SinkFrameDeclaration(name: "recorder", maximumHeldFrames: 2)
        ])

        do {
            var held: [VideoFrame] = []
            for _ in 0..<3 {
                held.append(try XCTUnwrap(pool.acquire(metadata: metadata)))
            }
            XCTAssertEqual(pool.statistics.peakInUseFrames, 3)
        }
        XCTAssertEqual(pool.statistics.inUseFrames, 0)
        XCTAssertEqual(pool.statistics.peakInUseFrames, 3, "峰值是历史值，不随归还回落")
    }

    // MARK: - 9.10 帧池占用（可归因的内存口径）

    /// 常驻字节按**池深**算而非在用帧数：`prewarm` 在构造时就把整池分配出来且不归还，
    /// 所以在用帧数只是其中被借走的那一部分，用它会把常驻量报得偏低。
    func testFootprintResidentBytesFollowInitialDepthNotOccupancy() throws {
        let pool = try makePool(sinkDeclarations: [
            SinkFrameDeclaration(name: "preview", maximumHeldFrames: 1)
        ])
        XCTAssertEqual(pool.budget.initialDepth, 3)

        let idle = pool.footprint
        XCTAssertEqual(idle.poolCount, 1)
        XCTAssertEqual(idle.capacityFrames, 3)
        XCTAssertEqual(idle.inUseFrames, 0)
        XCTAssertEqual(idle.residentBytes, 3 * 64 * 48 * 4)

        let frame = try XCTUnwrap(pool.acquire(metadata: metadata))
        let busy = pool.footprint
        XCTAssertEqual(busy.inUseFrames, 1, "在用帧数应跟着动")
        XCTAssertEqual(busy.residentBytes, idle.residentBytes,
                       "常驻字节不随占用变化——池已经全部分配出来了")
        withExtendedLifetime(frame) {}
    }

    /// `expansionCount > 0` 是「Sink 声明值定小了」的判据，必须能从占合计里读出来，
    /// 否则那件事仍然只能靠 Instruments 猜。
    func testFootprintSurfacesExpansionAsDeclarationUndersizedSignal() throws {
        let pool = try makePool(sinkDeclarations: [
            SinkFrameDeclaration(name: "preview", maximumHeldFrames: 1)
        ])
        XCTAssertEqual(pool.footprint.expansionCount, 0)

        var held: [VideoFrame] = []
        for _ in 0..<(pool.budget.initialDepth + 1) {
            held.append(try XCTUnwrap(pool.acquire(metadata: metadata)))
        }
        XCTAssertGreaterThan(pool.footprint.expansionCount, 0)
    }

    /// 多份池相加：运动自适应分辨率会让同一条链同时攥着两个尺寸的池，
    /// 而那正是常驻翻倍的来源，所以合计必须是真的相加而不是取其一。
    func testFootprintsAddAcrossPools() throws {
        let small = try makePool(sinkDeclarations: [
            SinkFrameDeclaration(name: "preview", maximumHeldFrames: 1)
        ], width: 64, height: 48)
        let large = try makePool(sinkDeclarations: [
            SinkFrameDeclaration(name: "preview", maximumHeldFrames: 1)
        ], width: 128, height: 96)

        let total = small.footprint + large.footprint
        XCTAssertEqual(total.poolCount, 2)
        XCTAssertEqual(total.capacityFrames, 6)
        XCTAssertEqual(total.residentBytes,
                       small.footprint.residentBytes + large.footprint.residentBytes)
        XCTAssertEqual(FramePoolFootprint.zero + small.footprint, small.footprint,
                       "zero 须是加法单位元，否则累加的起点会污染结果")
    }

    /// 把 `GLBeautyPipeline` 主输出池的实际配置钉住：声明 3 帧 + 在途 2 级 + 生产中 1。
    ///
    /// 这几个数是 verification.md Dc-1 那套内存算术的全部输入——改了这里就等于改了
    /// 那份文档里的结论，所以让它在这儿失败，而不是等到有人拿着对不上的数去测。
    func testGLPipelineOutputPoolBudgetMatchesDocumentedArithmetic() {
        func budget(width: Int, height: Int) -> FramePoolBudget {
            FramePoolBudget(format: .bgra,
                            width: width,
                            height: height,
                            sinkDeclarations: [SinkFrameDeclaration(name: "gl-pipeline-output",
                                                                    maximumHeldFrames: 3)],
                            inFlightProcessingFrames: 2)
        }

        let preview720 = budget(width: 720, height: 1280)
        XCTAssertEqual(preview720.initialDepth, 6, "3 + 2 + 1")
        XCTAssertEqual(preview720.bytesPerFrame, 720 * 1280 * 4)
        // 21.09 MiB。运动自适应下与全分辨率那份并存，合计约 68.9 MiB——那个数是
        // 「纹理链路内存净增」的主体，也是把尺寸缓存容量从 2 调成 1 的依据。
        XCTAssertEqual(preview720.initialDepthBytes, 6 * 720 * 1280 * 4)
        XCTAssertFalse(preview720.isClampedByMemoryBudget)

        let full1080 = budget(width: 1088, height: 1920)
        XCTAssertEqual(full1080.initialDepth, 6)
        // 47.81 MiB，与 `GLBeautyPipeline` 注释里「1080p 下同步分配 6 块、约 50 MB」一致。
        XCTAssertEqual(full1080.initialDepthBytes, 6 * 1088 * 1920 * 4)
        // 恰好卡在 100MB 预算的边界上（12 帧 × 7.97 MiB ≈ 95.6 MiB），没有被下调。
        // 再涨一级就会触发裁剪，那时 `isClampedByMemoryBudget` 应当翻转——
        // 断言它此刻为 false 是为了让那次翻转被看见，而不是悄悄发生。
        XCTAssertEqual(full1080.hardLimit, 12)
        XCTAssertFalse(full1080.isClampedByMemoryBudget)
    }

    /// QuickVO 音视频场景稳态下三类池的合计。
    ///
    /// 这条存在的理由是 HUD 上读到的 `3 份 在用 0/6` 对不上账：份数是 3，池深却只等于
    /// 主输出池自己那一份。要么是聚合漏加了归一化与出口适配，要么是读数时抄串了行。
    /// 在这儿把三者相加的结果钉死，就不必再靠肉眼比对 HUD 来区分这两种可能——
    /// 聚合真漏了这条会红，聚合没漏则说明问题在读数。
    ///
    /// 三个池深各自的来历（与 `GLBeautyPipeline` / `InputNormalizer` /
    /// `SinkFormatAdapter` 里的构造一一对应）：
    ///
    /// ```
    /// 主输出   声明 3（预览 1 + 编码在途 1 + 拍照 1）+ 在途 2（美颜、VB）+ 生产中 1 = 6
    /// 归一化   声明 1（只在归一化期间在途）        + 在途 1              + 1 = 3
    /// 出口适配 声明 2（SinkRequirement 默认）      + 在途 1              + 1 = 4
    /// ```
    func testQuickVOSceneFootprintSumsAllThreePoolKinds() throws {
        let width = 720
        let height = 1280

        let output = try FramePool(context: context, format: .bgra,
                                   width: width, height: height,
                                   budget: FramePoolBudget(
                                    format: .bgra, width: width, height: height,
                                    sinkDeclarations: [SinkFrameDeclaration(
                                        name: "gl-pipeline-output", maximumHeldFrames: 3)],
                                    inFlightProcessingFrames: 2))
        let normalizer = try FramePool(context: context, format: .bgra,
                                       width: width, height: height,
                                       budget: FramePoolBudget(
                                        format: .bgra, width: width, height: height,
                                        sinkDeclarations: [SinkFrameDeclaration(
                                            name: "input-normalizer", maximumHeldFrames: 1)]))
        let requirement = SinkRequirement.nv12(range: .video)
        let adapter = try FramePool(context: context, format: requirement.pixelFormat,
                                    width: width, height: height,
                                    budget: FramePoolBudget(
                                     format: requirement.pixelFormat, width: width, height: height,
                                     sinkDeclarations: [requirement.declaration(
                                        name: "format-adapter")]))

        XCTAssertEqual(output.budget.initialDepth, 6)
        XCTAssertEqual(normalizer.budget.initialDepth, 3)
        XCTAssertEqual(adapter.budget.initialDepth, 4)

        let total = output.footprint + normalizer.footprint + adapter.footprint
        XCTAssertEqual(total.poolCount, 3)
        XCTAssertEqual(total.capacityFrames, 13,
                       "份数是 3 时池深就得是 13；等于 6 说明只算了主输出池")

        // NV12 每帧只有 BGRA 的 3/8，所以出口适配这一级在字节上很便宜——
        // 它值得单独可见不是因为占用大，而是因为它非零就证明出口真在转格式。
        let bgraFrame = width * height * 4
        let nv12Frame = width * height * 3 / 2
        XCTAssertEqual(total.residentBytes, (6 + 3) * bgraFrame + 4 * nv12Frame)
        XCTAssertEqual(Int(total.residentMB.rounded()), 37)
    }

    // MARK: - 5.9 处理内核不含帧分配设施

    /// 处理器只能写进调用方给的输出帧。若它自己能分配，池的账就不再可信。
    func testProcessingDoesNotAllocateFrames() throws {
        let pool = try makePool(sinkDeclarations: [
            SinkFrameDeclaration(name: "preview", maximumHeldFrames: 2)
        ])
        let input = try XCTUnwrap(pool.acquire(metadata: metadata))
        let output = try XCTUnwrap(pool.acquire(metadata: metadata))
        let before = pool.statistics.inUseFrames

        let commandBuffer = try context.makeCommandBuffer()
        try MetalCopyProcessor().encode(into: commandBuffer, input: input, output: output)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        XCTAssertEqual(pool.statistics.inUseFrames, before,
                       "处理过程不得从池里取帧")
    }
}
