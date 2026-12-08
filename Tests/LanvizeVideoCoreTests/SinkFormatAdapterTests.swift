import CoreMedia
import CoreVideo
import Metal
import XCTest

@testable import LanvizeVideoCore

final class SinkFormatAdapterTests: XCTestCase {

    private var context: GPUContext!
    private let width = 64
    private let height = 48

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("当前环境无可用 MTLDevice")
        }
        context = try GPUContext()
    }

    override func tearDown() {
        context = nil
        super.tearDown()
    }

    private func makeBGRAFrame() throws -> VideoFrame {
        let pool = try context.makePool(format: .bgra, width: width, height: height,
                                        minimumBufferCount: 4)
        let buffer = try PixelBufferFactory.dequeue(from: pool)
        PixelBufferInspector.fillSolidBGRA(buffer, red: 200, green: 100, blue: 50)
        return try context.makeFrame(pixelBuffer: buffer, timestamp: .zero)
    }

    /// 内容不填：用它的测试断言的是「有没有被转换」，与像素值无关。
    private func makeNV12Frame() throws -> VideoFrame {
        let pool = try context.makePool(format: .nv12FullRange, width: width, height: height,
                                        minimumBufferCount: 4)
        let buffer = try PixelBufferFactory.dequeue(from: pool)
        return try context.makeFrame(pixelBuffer: buffer, timestamp: .zero)
    }

    // MARK: - 6.2 直通

    /// 格式匹配时必须返回**同一个帧对象**。返回拷贝也能通过功能测试，
    /// 但那正是这条路径要消灭的开销，所以这里断言的是身份而非内容。
    func testMatchingFormatIsDeliveredWithoutConversion() throws {
        let adapter = SinkFormatAdapter(context: context,
                                        requirement: .metalPreview,
                                        width: width,
                                        height: height)
        let frame = try makeBGRAFrame()
        let commandBuffer = try context.makeCommandBuffer()

        let delivered = try adapter.adapt(frame, into: commandBuffer)

        XCTAssertTrue(delivered === frame, "BGRA 直通应原样返回入参")
        XCTAssertEqual(adapter.passthroughCount, 1)
        XCTAssertEqual(adapter.convertedCount, 0)
        commandBuffer.commit()
    }

    /// 直通分支不应创建 compute pipeline 与帧池——「转换只发生在需要它的那一支」。
    func testPassthroughAllocatesNoConversionResources() throws {
        let adapter = SinkFormatAdapter(context: context,
                                        requirement: .metalPreview,
                                        width: width,
                                        height: height)
        let commandBuffer = try context.makeCommandBuffer()
        for _ in 0..<10 {
            _ = try adapter.adapt(try makeBGRAFrame(), into: commandBuffer)
        }
        commandBuffer.commit()

        XCTAssertFalse(adapter.hasAllocatedConversionResources,
                       "预览分支不应为转换付出任何分配")
    }

    // MARK: - 6.1 + 6.2 转换

    func testNV12RequirementTriggersConversion() throws {
        let adapter = SinkFormatAdapter(context: context,
                                        requirement: .nv12(range: .video),
                                        width: width,
                                        height: height)
        let frame = try makeBGRAFrame()
        let commandBuffer = try context.makeCommandBuffer()

        let delivered = try adapter.adapt(frame, into: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        let output = try XCTUnwrap(delivered)
        XCTAssertFalse(output === frame)
        XCTAssertEqual(output.format, .nv12VideoRange)
        XCTAssertEqual(output.width, width)
        XCTAssertEqual(output.height, height)
        XCTAssertEqual(adapter.convertedCount, 1)
        XCTAssertEqual(adapter.passthroughCount, 0)
        XCTAssertNil(commandBuffer.error)
    }

    /// 元数据必须穿过转换。时间戳丢失会让下游的音画同步失准，而这类问题
    /// 在功能测试里完全看不出来。
    func testMetadataSurvivesConversion() throws {
        let adapter = SinkFormatAdapter(context: context,
                                        requirement: .nv12(range: .full),
                                        width: width,
                                        height: height)
        let pool = try context.makePool(format: .bgra, width: width, height: height,
                                        minimumBufferCount: 2)
        let buffer = try PixelBufferFactory.dequeue(from: pool)
        PixelBufferInspector.fillSolidBGRA(buffer, red: 10, green: 20, blue: 30)

        let timestamp = CMTime(value: 12_345, timescale: 600)
        var metadata = VideoFrameMetadata(timestamp: timestamp,
                                          colorSpace: VideoColorSpace(matrix: .bt709))
        metadata.rotation = .rotation90
        metadata.isMirrored = true

        let frame = try context.makeFrame(pixelBuffer: buffer, metadata: metadata)
        let commandBuffer = try context.makeCommandBuffer()
        let output = try XCTUnwrap(try adapter.adapt(frame, into: commandBuffer))
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        XCTAssertEqual(output.metadata.timestamp, timestamp)
        XCTAssertEqual(output.metadata.rotation, .rotation90)
        XCTAssertTrue(output.metadata.isMirrored)
        XCTAssertEqual(output.metadata.colorSpace.matrix, .bt709)
    }

    /// 多次转换应复用同一份资源，而不是每帧重编译 pipeline、重建池。
    func testConversionResourcesAreCreatedOnce() throws {
        let adapter = SinkFormatAdapter(context: context,
                                        requirement: .nv12(range: .video),
                                        width: width,
                                        height: height)
        for _ in 0..<8 {
            let commandBuffer = try context.makeCommandBuffer()
            _ = try adapter.adapt(try makeBGRAFrame(), into: commandBuffer)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        }
        XCTAssertTrue(adapter.hasAllocatedConversionResources)
        XCTAssertEqual(adapter.convertedCount, 8)
    }

    /// 适配器只会 BGRA→NV12 一种转换，其余组合必须**显式抛错**而非静默交付。
    ///
    /// 举的例子是 range 不符（`420f` 进、要求 `420v`）。原先举的是「预览要 BGRA、
    /// 来了 NV12」，而那一对已成为合法直通——`MetalPreviewRenderer` 有 NV12 管线，
    /// 见 `SinkRequirement.acceptedPixelFormats`。换成 range 不符反而更贴近实际风险：
    /// 两个 fourcc 只差一个字母，静默放过的表现是整幅画面对比度错位而非报错。
    func testUnsupportedSourceFormatIsRejected() throws {
        let adapter = SinkFormatAdapter(context: context,
                                        requirement: .nv12(range: .video),
                                        width: width,
                                        height: height)
        let frame = try makeNV12Frame()
        XCTAssertEqual(frame.format, .nv12FullRange, "本例的前提是 range 与要求不符")
        let commandBuffer = try context.makeCommandBuffer()

        XCTAssertThrowsError(try adapter.adapt(frame, into: commandBuffer)) { error in
            guard case ColorConversionError.unsupportedConversion = error else {
                return XCTFail("期望 unsupportedConversion，实际 \(error)")
            }
        }
        commandBuffer.commit()
    }

    // MARK: - 6.1 契约

    func testRequirementNormalisesDegenerateCounts() {
        let requirement = SinkRequirement(pixelFormat: .bgra,
                                          maximumHeldFrames: 0,
                                          outputBranches: -3)
        XCTAssertEqual(requirement.maximumHeldFrames, 1)
        XCTAssertEqual(requirement.outputBranches, 1)
    }

    func testRequirementProducesPoolDeclaration() {
        let requirement = SinkRequirement(pixelFormat: .bgra,
                                          maximumHeldFrames: 3,
                                          outputBranches: 2)
        let declaration = requirement.declaration(name: "sticker-mirror")

        XCTAssertEqual(declaration.name, "sticker-mirror")
        XCTAssertEqual(declaration.maximumHeldFrames, 3)
        XCTAssertEqual(declaration.outputBranches, 2)
        XCTAssertEqual(declaration.effectiveHeldFrames, 6)
    }

    func testMetalPreviewRequirementWantsTextureAndHoldsOneFrame() {
        XCTAssertEqual(SinkRequirement.metalPreview.pixelFormat, .bgra)
        XCTAssertTrue(SinkRequirement.metalPreview.wantsMetalTexture)
        XCTAssertEqual(SinkRequirement.metalPreview.maximumHeldFrames, 1)
    }

    // MARK: - 首选格式 vs 可接受格式

    func testAcceptedFormatsAlwaysContainThePreferredOne() {
        // 不必重复列出首选，否则「列了首选」与「忘了列」会各自产生一种行为。
        let requirement = SinkRequirement(pixelFormat: .bgra)
        XCTAssertEqual(requirement.acceptedPixelFormats, [.bgra])
        XCTAssertTrue(requirement.accepts(.bgra))
        XCTAssertFalse(requirement.accepts(.nv12FullRange))
    }

    func testMetalPreviewAcceptsBothNV12RangesWithoutConversion() {
        let requirement = SinkRequirement.metalPreview
        // MetalPreviewRenderer 为 NV12 建了独立管线，两条 range 共用同一个
        // （range 只改着色器里的 scale/bias），故两条都必须收。
        XCTAssertTrue(requirement.accepts(.bgra))
        XCTAssertTrue(requirement.accepts(.nv12FullRange))
        XCTAssertTrue(requirement.accepts(.nv12VideoRange))
        // 首选仍是 BGRA：处理链产出 BGRA，NV12 只来自绕过处理链的快路。
        XCTAssertEqual(requirement.pixelFormat, .bgra)
    }

    func testAdapterPassesThroughAnAcceptedNonPreferredFormat() throws {
        let adapter = SinkFormatAdapter(context: context,
                                        requirement: .metalPreview,
                                        width: width,
                                        height: height)
        let frame = try makeNV12Frame()
        let commandBuffer = try context.makeCommandBuffer()

        let delivered = try adapter.adapt(frame, into: commandBuffer)

        // 原样返回入参，不是「转出一块内容相同的新帧」——身份相等才证明没有分配。
        XCTAssertTrue(delivered === frame, "预览收 NV12，不该被转换")
        XCTAssertEqual(adapter.passthroughCount, 1)
        XCTAssertEqual(adapter.convertedCount, 0)
        // 这一条是本次改动的要点：谎报格式的代价是一次每帧都发生、不进任何日志的
        // 多余 GPU pass，唯一的迹象就是这个标志在本该恒 false 的预览分支上变成 true。
        XCTAssertFalse(adapter.hasAllocatedConversionResources)
        XCTAssertEqual(adapter.framePoolFootprint.residentBytes, 0)
        commandBuffer.commit()
    }

    func testAdapterStillConvertsAFormatOutsideTheAcceptedSet() throws {
        // 只收 NV12 的消费者（编码器那类）遇到 BGRA 仍须转换——
        // 不能因为引入了「可接受集合」就把所有格式都当直通。
        let adapter = SinkFormatAdapter(context: context,
                                        requirement: .nv12(range: .full),
                                        width: width,
                                        height: height)
        let frame = try makeBGRAFrame()
        let commandBuffer = try context.makeCommandBuffer()

        let delivered = try adapter.adapt(frame, into: commandBuffer)

        XCTAssertNotNil(delivered)
        XCTAssertFalse(delivered === frame)
        XCTAssertEqual(delivered?.format, .nv12FullRange)
        XCTAssertEqual(adapter.convertedCount, 1)
        XCTAssertEqual(adapter.passthroughCount, 0)
        XCTAssertTrue(adapter.hasAllocatedConversionResources)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }

    func testRequirementsDifferingOnlyInAcceptedSetAreNotEqual() {
        // Hashable 合成会把新字段纳入。若不纳入，两个行为不同的要求会被当成同一个
        // ——而 SinkRequirement 是被当作字典键用的（FrameFanOut 的注册表）。
        let narrow = SinkRequirement(pixelFormat: .bgra, wantsMetalTexture: true,
                                     maximumHeldFrames: 1)
        XCTAssertNotEqual(narrow, .metalPreview)
        XCTAssertNotEqual(narrow.hashValue, SinkRequirement.metalPreview.hashValue)
    }

    /// 无视图、无窗口、非主线程完成一次格式适配——输出适配同样不依赖 UI。
    func testAdaptationRunsHeadlessOffTheMainThread() throws {
        let adapter = SinkFormatAdapter(context: context,
                                        requirement: .nv12(range: .video),
                                        width: width,
                                        height: height)
        let frame = try makeBGRAFrame()
        let finished = expectation(description: "headless conversion")

        DispatchQueue.global(qos: .userInitiated).async {
            XCTAssertFalse(Thread.isMainThread)
            do {
                let commandBuffer = try self.context.makeCommandBuffer()
                let output = try adapter.adapt(frame, into: commandBuffer)
                commandBuffer.commit()
                commandBuffer.waitUntilCompleted()
                XCTAssertNotNil(output)
                XCTAssertNil(commandBuffer.error)
            } catch {
                XCTFail("无头转换失败：\(error)")
            }
            finished.fulfill()
        }

        wait(for: [finished], timeout: 10)
    }
}
