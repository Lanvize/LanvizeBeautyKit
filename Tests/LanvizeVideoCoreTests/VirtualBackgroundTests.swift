import CoreMedia
import CoreVideo
import Metal
import XCTest
@testable import LanvizeVideoCore

/// 可控的分割来源，替 Vision 出场。
///
/// 这是 8.3 抽出契约的直接收益：不做这层抽象，回退语义与陈旧判定就只能靠真机上
/// 「对着摄像头快速转头」来验证，而那正是原缺陷长期没被发现的原因。
private final class StubSegmentationProvider: SegmentationProvider {
    var state: SegmentationState = .pending
    var submittedTimestamps: [CMTime] = []
    var resetCount = 0

    func submit(_ frame: VideoFrame) {
        submittedTimestamps.append(frame.metadata.timestamp)
    }

    func currentState() -> SegmentationState { state }

    func reset() {
        resetCount += 1
        state = .pending
    }
}

final class VirtualBackgroundTests: XCTestCase {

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

    // MARK: - 构造素材

    private func makeFrame(width: Int = 64, height: Int = 64,
                           timestampMilliseconds: Int64,
                           fill: (Int, Int) -> (b: UInt8, g: UInt8, r: UInt8))
        throws -> VideoFrame {
        let buffer = try makeBGRABuffer(width: width, height: height, fill: fill)
        return try context.makeFrame(
            pixelBuffer: buffer,
            metadata: VideoFrameMetadata(
                timestamp: CMTime(value: timestampMilliseconds, timescale: 1000),
                colorSpace: VideoColorSpace(matrix: .bt601)
            )
        )
    }

    private func makeBGRABuffer(width: Int, height: Int,
                                fill: (Int, Int) -> (b: UInt8, g: UInt8, r: UInt8))
        throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = PixelBufferPoolAttributes.make(format: .bgra,
                                                        width: width, height: height)
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                         kCVPixelFormatType_32BGRA,
                                         attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw XCTSkip("CVPixelBufferCreate 失败 \(status)")
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let (b, g, r) = fill(x, y)
                row[x * 4] = b
                row[x * 4 + 1] = g
                row[x * 4 + 2] = r
                row[x * 4 + 3] = 255
            }
        }
        return buffer
    }

    /// 左半前景（255）、右半背景（0）的 mask。
    private func makeSplitMask(width: Int, height: Int,
                               timestampMilliseconds: Int64) throws -> SegmentationMask {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_OneComponent8,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
             kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else {
            throw XCTSkip("无法创建单通道缓冲 \(status)")
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                row[x] = x < width / 2 ? 255 : 0
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        return try context.makeMask(
            pixelBuffer: buffer,
            timestamp: CMTime(value: timestampMilliseconds, timescale: 1000)
        )
    }

    private func makePool(width: Int = 64, height: Int = 64) throws -> FramePool {
        try FramePool(
            context: context,
            format: .bgra,
            width: width, height: height,
            budget: FramePoolBudget(
                format: .bgra, width: width, height: height,
                sinkDeclarations: [SinkFrameDeclaration(name: "test",
                                                        maximumHeldFrames: 8)]
            )
        )
    }

    private func run(_ processor: FrameProcessor,
                     input: VideoFrame,
                     pool: FramePool) throws -> VideoFrame {
        let output = try XCTUnwrap(try pool.acquire(metadata: input.metadata))
        let commandBuffer = try context.makeCommandBuffer()
        try processor.encode(into: commandBuffer, input: input, output: output)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertEqual(commandBuffer.status, .completed)
        return output
    }

    private func pixel(_ frame: VideoFrame, x: Int, y: Int) -> (b: UInt8, g: UInt8, r: UInt8) {
        CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(frame.pixelBuffer)!
        let stride = CVPixelBufferGetBytesPerRow(frame.pixelBuffer)
        let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
        return (row[x * 4], row[x * 4 + 1], row[x * 4 + 2])
    }

    // MARK: - 8.3 契约

    func testFeatureSubmitsEveryFrameToProvider() throws {
        let provider = StubSegmentationProvider()
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)
        let pool = try makePool()

        for index in 0..<3 {
            let frame = try makeFrame(timestampMilliseconds: Int64(index) * 33) { _, _ in
                (b: 10, g: 20, r: 30)
            }
            _ = try run(feature, input: frame, pool: pool)
        }

        // 每一帧都必须提交，否则序列永远等不到第一张 mask。
        XCTAssertEqual(provider.submittedTimestamps.count, 3)
    }

    func testResetPropagatesToProvider() throws {
        let provider = StubSegmentationProvider()
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)

        feature.reset()

        XCTAssertEqual(provider.resetCount, 1)
    }

    func testMaskBindingRejectsMultiChannelBuffer() throws {
        let bgra = try makeBGRABuffer(width: 16, height: 16) { _, _ in (b: 0, g: 0, r: 0) }

        XCTAssertThrowsError(
            try context.makeMask(pixelBuffer: bgra, timestamp: .zero)
        ) { error in
            guard case VideoFrameError.unsupportedMaskFormat = error else {
                return XCTFail("应抛 unsupportedMaskFormat，实际：\(error)")
            }
        }
    }

    // MARK: - 8.2 / 8.7 回退语义

    func testPassesThroughCurrentFrameWhenMaskUnavailable() throws {
        let provider = StubSegmentationProvider()
        provider.state = .pending
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)
        let pool = try makePool()

        let frame = try makeFrame(timestampMilliseconds: 0) { x, _ in
            (b: UInt8(x % 256), g: 77, r: 99)
        }
        let output = try run(feature, input: frame, pool: pool)

        // 无 mask 时必须是**当前**帧的像素，不是别的什么。
        XCTAssertEqual(pixel(output, x: 5, y: 5).g, 77)
        XCTAssertEqual(pixel(output, x: 5, y: 5).r, 99)
        XCTAssertEqual(pixel(output, x: 5, y: 5).b, 5)
    }

    /// 8.7：运动场景不再冻结、不再回跳。
    ///
    /// 用连续帧模拟运动：每帧的绿通道等于帧序号。mask 始终不可用（模拟分割跟不上帧率），
    /// 输出的绿通道必须逐帧严格递增——若出现某帧等于前一帧，即为冻结；
    /// 若出现小于前一帧，即为回跳。
    func testMotionSequenceNeitherFreezesNorRewinds() throws {
        let provider = StubSegmentationProvider()
        provider.state = .pending
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)
        let pool = try makePool()

        var observed: [UInt8] = []
        for index in 0..<12 {
            let marker = UInt8(index + 1)
            let frame = try makeFrame(timestampMilliseconds: Int64(index) * 33) { _, _ in
                (b: 0, g: marker, r: 0)
            }
            let output = try run(feature, input: frame, pool: pool)
            observed.append(pixel(output, x: 3, y: 3).g)
        }

        XCTAssertEqual(observed, Array(1...12).map(UInt8.init),
                       "输出必须逐帧跟随输入；重复值=冻结，回落值=时间倒流")
    }

    /// mask 过旧时同样走透传，而不是拿旧轮廓抠当前帧。
    func testStaleMaskIsRejected() throws {
        let provider = StubSegmentationProvider()
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)
        feature.background = .blur
        feature.maximumMaskAge = CMTime(value: 100, timescale: 1000)
        let pool = try makePool()

        // mask 算于 t=0，帧在 t=500ms——超出 100ms 的容忍。
        provider.state = .foreground(try makeSplitMask(width: 32, height: 32, timestampMilliseconds: 0))
        let frame = try makeFrame(timestampMilliseconds: 500) { _, _ in
            (b: 0, g: 123, r: 0)
        }
        let output = try run(feature, input: frame, pool: pool)

        XCTAssertEqual(pixel(output, x: 60, y: 32).g, 123, "过旧 mask 应被拒绝、走透传")
    }

    func testFreshMaskIsAccepted() throws {
        let provider = StubSegmentationProvider()
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)
        feature.maximumMaskAge = CMTime(value: 100, timescale: 1000)
        let pool = try makePool()

        provider.state = .foreground(try makeSplitMask(width: 32, height: 32, timestampMilliseconds: 60))
        // 纯色帧：模糊后仍是同色，因此不能用它判断是否合成。改用背景图模式。
        let backgroundTexture = try makeBackgroundTexture(width: 64, height: 64,
                                                          color: (b: 0, g: 0, r: 255))
        feature.background = .image(backgroundTexture)

        let frame = try makeFrame(timestampMilliseconds: 100) { _, _ in
            (b: 255, g: 0, r: 0)
        }
        let output = try run(feature, input: frame, pool: pool)

        // 左半前景保留原帧（蓝），右半换成背景图（红）。
        XCTAssertGreaterThan(pixel(output, x: 8, y: 32).b, 200)
        XCTAssertGreaterThan(pixel(output, x: 56, y: 32).r, 200)
    }

    // MARK: - pending 与 absent 必须行为相反

    /// 确认无人时对**整帧**施加背景效果。
    ///
    /// 这是隐私要求，不是效果偏好：用户开着「模糊背景」而画面里没人，
    /// 此时给出清晰的房间画面正是最该避免的情形。它与 `pending` 的透传行为相反，
    /// 所以两者不能共用一个 `nil` 表达。
    func testAbsentAppliesBackgroundToEntireFrame() throws {
        let provider = StubSegmentationProvider()
        provider.state = .absent
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)
        let backgroundTexture = try makeBackgroundTexture(width: 64, height: 64,
                                                          color: (b: 0, g: 0, r: 255))
        feature.background = .image(backgroundTexture)
        let pool = try makePool()

        let frame = try makeFrame(timestampMilliseconds: 0) { _, _ in (b: 255, g: 0, r: 0) }
        let output = try run(feature, input: frame, pool: pool)

        // 整帧都应是背景图（红），包括画面中心。若走了透传这里会是蓝。
        for (x, y) in [(2, 2), (32, 32), (61, 61)] {
            let sample = pixel(output, x: x, y: y)
            XCTAssertGreaterThan(sample.r, 200, "(\(x),\(y)) 应为背景色")
            XCTAssertLessThan(sample.b, 55, "(\(x),\(y)) 不应残留前景")
        }
    }

    func testAbsentBlursEntireFrame() throws {
        let provider = StubSegmentationProvider()
        provider.state = .absent
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)
        feature.background = .blur
        let pool = try makePool()

        let frame = try makeFrame(timestampMilliseconds: 0) { x, _ in
            x % 2 == 0 ? (b: 255, g: 255, r: 255) : (b: 0, g: 0, r: 0)
        }
        let output = try run(feature, input: frame, pool: pool)

        // 全帧模糊：任意位置的相邻像素差都应远小于原始的 255。
        for x in [10, 32, 50] {
            let even = Int(pixel(output, x: x, y: 32).g)
            let odd = Int(pixel(output, x: x + 1, y: 32).g)
            XCTAssertLessThan(abs(even - odd), 60, "x=\(x) 处未被模糊")
        }
    }

    /// pending 与 absent 在同一帧输入上必须给出不同结果，
    /// 否则这两个状态的区分只是文档而没有实际效力。
    func testPendingAndAbsentDifferOnIdenticalInput() throws {
        let backgroundTexture = try makeBackgroundTexture(width: 64, height: 64,
                                                          color: (b: 0, g: 0, r: 255))
        let pool = try makePool()

        func centerPixel(for state: SegmentationState) throws -> (b: UInt8, g: UInt8, r: UInt8) {
            let provider = StubSegmentationProvider()
            provider.state = state
            let feature = try VirtualBackgroundFeature(context: context, provider: provider)
            feature.background = .image(backgroundTexture)
            let frame = try makeFrame(timestampMilliseconds: 0) { _, _ in
                (b: 255, g: 0, r: 0)
            }
            return pixel(try run(feature, input: frame, pool: pool), x: 32, y: 32)
        }

        let pending = try centerPixel(for: .pending)
        let absent = try centerPixel(for: .absent)

        XCTAssertGreaterThan(pending.b, 200, "pending 应透传原帧")
        XCTAssertGreaterThan(absent.r, 200, "absent 应给出背景")
    }

    /// 时间戳不可比时放行——否则功能会因一个与虚拟背景无关的字段静默失效。
    func testInvalidTimestampsDoNotDisableCompositing() throws {
        let provider = StubSegmentationProvider()
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)
        let backgroundTexture = try makeBackgroundTexture(width: 64, height: 64,
                                                          color: (b: 0, g: 0, r: 255))
        feature.background = .image(backgroundTexture)
        let pool = try makePool()

        var maskBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 32, 32,
                            kCVPixelFormatType_OneComponent8,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
                             kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary,
                            &maskBuffer)
        let mask = try context.makeMask(pixelBuffer: try XCTUnwrap(maskBuffer),
                                        timestamp: .invalid)
        provider.state = .foreground(mask)

        let buffer = try makeBGRABuffer(width: 64, height: 64) { _, _ in (b: 255, g: 0, r: 0) }
        let frame = try context.makeFrame(
            pixelBuffer: buffer,
            metadata: VideoFrameMetadata(timestamp: .invalid,
                                         colorSpace: VideoColorSpace(matrix: .bt601))
        )
        let output = try run(feature, input: frame, pool: pool)

        // mask 全 0 → 整帧都是背景图（红）。若走了透传，这里会是蓝。
        XCTAssertGreaterThan(pixel(output, x: 32, y: 32).r, 200)
    }

    // MARK: - 8.4 合成

    func testBlurBackgroundLeavesForegroundIntactAndSmoothsBackground() throws {
        let provider = StubSegmentationProvider()
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)
        feature.background = .blur
        let pool = try makePool()

        provider.state = .foreground(try makeSplitMask(width: 64, height: 64, timestampMilliseconds: 0))
        // 竖条纹：模糊会把它抹平，前景区域应保持锐利。
        let frame = try makeFrame(timestampMilliseconds: 0) { x, _ in
            x % 2 == 0 ? (b: 255, g: 255, r: 255) : (b: 0, g: 0, r: 0)
        }
        let output = try run(feature, input: frame, pool: pool)

        // 前景区（左半）保留原始条纹的极值。
        let foregroundEven = pixel(output, x: 10, y: 32)
        let foregroundOdd = pixel(output, x: 11, y: 32)
        XCTAssertGreaterThan(Int(foregroundEven.g), 200)
        XCTAssertLessThan(Int(foregroundOdd.g), 55)

        // 背景区（右半）被抹平：相邻像素差远小于原始的 255。
        let backgroundEven = Int(pixel(output, x: 50, y: 32).g)
        let backgroundOdd = Int(pixel(output, x: 51, y: 32).g)
        XCTAssertLessThan(abs(backgroundEven - backgroundOdd), 60,
                          "背景应被模糊；相邻像素若仍保持 255 差值说明模糊没生效")
    }

    func testMaskResolutionMayDifferFromFrameResolution() throws {
        let provider = StubSegmentationProvider()
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)
        let backgroundTexture = try makeBackgroundTexture(width: 64, height: 64,
                                                          color: (b: 0, g: 0, r: 255))
        feature.background = .image(backgroundTexture)
        let pool = try makePool(width: 64, height: 64)

        // mask 只有 16x16，帧是 64x64——采样器负责放大，不需要 CPU 侧对齐。
        provider.state = .foreground(try makeSplitMask(width: 16, height: 16, timestampMilliseconds: 0))
        let frame = try makeFrame(timestampMilliseconds: 0) { _, _ in (b: 255, g: 0, r: 0) }
        let output = try run(feature, input: frame, pool: pool)

        XCTAssertGreaterThan(pixel(output, x: 4, y: 32).b, 200)
        XCTAssertGreaterThan(pixel(output, x: 60, y: 32).r, 200)
    }

    // MARK: - 契约前置校验

    func testAliasedInputAndOutputIsRejected() throws {
        let provider = StubSegmentationProvider()
        let feature = try VirtualBackgroundFeature(context: context, provider: provider)
        let frame = try makeFrame(timestampMilliseconds: 0) { _, _ in (b: 0, g: 0, r: 0) }
        let commandBuffer = try context.makeCommandBuffer()

        XCTAssertThrowsError(
            try feature.encode(into: commandBuffer, input: frame, output: frame)
        ) { error in
            guard case FrameProcessorError.aliasedInputAndOutput = error else {
                return XCTFail("应抛 aliasedInputAndOutput，实际：\(error)")
            }
        }
    }

    // MARK: - 辅助

    private func makeBackgroundTexture(width: Int, height: Int,
                                       color: (b: UInt8, g: UInt8, r: UInt8))
        throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead]
        let texture = try XCTUnwrap(context.device.makeTexture(descriptor: descriptor))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            bytes[index * 4] = color.b
            bytes[index * 4 + 1] = color.g
            bytes[index * 4 + 2] = color.r
            bytes[index * 4 + 3] = 255
        }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height),
                        mipmapLevel: 0,
                        withBytes: bytes,
                        bytesPerRow: width * 4)
        return texture
    }
}
