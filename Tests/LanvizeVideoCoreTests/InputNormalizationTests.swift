import CoreMedia
import CoreVideo
import Metal
import XCTest

@testable import LanvizeVideoCore

/// 入口归一化的色彩正确性。
///
/// 期望值与出口测试同源：BT.601 / BT.709 标准原色三元组。出口验证 RGB→YCbCr，
/// 这里验证 YCbCr→RGB，两侧用同一组数字互为反向，从而「往返一致」是可断言的。
final class InputNormalizationTests: XCTestCase {

    private var context: GPUContext!
    private let width = 16
    private let height = 16

    /// 容差 3：fast math + 8 位量化 + 色度最近邻上采样。
    private let tolerance = 3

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

    // MARK: - 驱动

    private struct RGB {
        let red: Int
        let green: Int
        let blue: Int
    }

    /// 用给定的 Y/Cb/Cr 常量填满一个 NV12 缓冲，转成 BGRA，读回中心像素。
    private func convertNV12(luma: UInt8,
                             chromaBlue: UInt8,
                             chromaRed: UInt8,
                             matrix: VideoColorMatrix,
                             format: VideoPixelFormat) throws -> RGB {
        let sourcePool = try context.makePool(format: format, width: width, height: height,
                                              minimumBufferCount: 2)
        let source = try PixelBufferFactory.dequeue(from: sourcePool)
        PixelBufferInspector.fillPlane(source, plane: 0, withBytes: [luma])
        PixelBufferInspector.fillPlane(source, plane: 1, withBytes: [chromaBlue, chromaRed])

        let metadata = VideoFrameMetadata(timestamp: .zero,
                                          colorSpace: VideoColorSpace(matrix: matrix))
        let normalizer = InputNormalizer(context: context, width: width, height: height)
        let frame = try context.makeFrame(pixelBuffer: source, metadata: metadata)

        let commandBuffer = try context.makeCommandBuffer()
        let output = try XCTUnwrap(try normalizer.normalize(frame, into: commandBuffer))
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertNil(commandBuffer.error)

        let bytes = PixelBufferInspector.planeBytes(output.pixelBuffer, plane: 0)
        // BGRA 的内存序是 B、G、R、A；取中间某个像素的起点。
        let offset = ((bytes.count / 4) / 2) * 4
        return RGB(red: Int(bytes[offset + 2]),
                   green: Int(bytes[offset + 1]),
                   blue: Int(bytes[offset]))
    }

    private func assertMatches(_ actual: RGB,
                              red: Int,
                              green: Int,
                              blue: Int,
                              _ label: String,
                              file: StaticString = #filePath,
                              line: UInt = #line) {
        XCTAssertTrue(abs(actual.red - red) <= tolerance,
                      "\(label) 的 R：期望 \(red) ± \(tolerance)，实际 \(actual.red)",
                      file: file, line: line)
        XCTAssertTrue(abs(actual.green - green) <= tolerance,
                      "\(label) 的 G：期望 \(green) ± \(tolerance)，实际 \(actual.green)",
                      file: file, line: line)
        XCTAssertTrue(abs(actual.blue - blue) <= tolerance,
                      "\(label) 的 B：期望 \(blue) ± \(tolerance)，实际 \(actual.blue)",
                      file: file, line: line)
    }

    // MARK: - 5b.2 NV12 → BGRA 的标准原色

    /// BT.601 video range 的原色三元组，反向验证。数字与 `ColorConversionTests` 同源。
    func testBT601PrimariesDecodeToStandardRGB() throws {
        assertMatches(try convertNV12(luma: 81, chromaBlue: 90, chromaRed: 240,
                                      matrix: .bt601, format: .nv12VideoRange),
                      red: 255, green: 0, blue: 0, "BT.601 红")
        assertMatches(try convertNV12(luma: 145, chromaBlue: 54, chromaRed: 34,
                                      matrix: .bt601, format: .nv12VideoRange),
                      red: 0, green: 255, blue: 0, "BT.601 绿")
        assertMatches(try convertNV12(luma: 41, chromaBlue: 240, chromaRed: 110,
                                      matrix: .bt601, format: .nv12VideoRange),
                      red: 0, green: 0, blue: 255, "BT.601 蓝")
    }

    func testBT709PrimariesDecodeToStandardRGB() throws {
        assertMatches(try convertNV12(luma: 63, chromaBlue: 102, chromaRed: 240,
                                      matrix: .bt709, format: .nv12VideoRange),
                      red: 255, green: 0, blue: 0, "BT.709 红")
        assertMatches(try convertNV12(luma: 173, chromaBlue: 42, chromaRed: 26,
                                      matrix: .bt709, format: .nv12VideoRange),
                      red: 0, green: 255, blue: 0, "BT.709 绿")
        assertMatches(try convertNV12(luma: 32, chromaBlue: 240, chromaRed: 118,
                                      matrix: .bt709, format: .nv12VideoRange),
                      red: 0, green: 0, blue: 255, "BT.709 蓝")
    }

    // MARK: - 5b.2 range 由 fourcc 驱动

    /// `420v` 的 Y=235 是白；若按 full range 解释会得到约 235 的灰。
    func testVideoRangeWhiteDecodesToFullWhite() throws {
        assertMatches(try convertNV12(luma: 235, chromaBlue: 128, chromaRed: 128,
                                      matrix: .bt601, format: .nv12VideoRange),
                      red: 255, green: 255, blue: 255, "video range 白")
    }

    /// `420v` 的 Y=16 是黑；按 full range 解释会得到约 16 的深灰。
    func testVideoRangeBlackDecodesToFullBlack() throws {
        assertMatches(try convertNV12(luma: 16, chromaBlue: 128, chromaRed: 128,
                                      matrix: .bt601, format: .nv12VideoRange),
                      red: 0, green: 0, blue: 0, "video range 黑")
    }

    /// 同一组字节在两种 fourcc 下必须解出不同亮度，否则 range 参数没生效。
    ///
    /// 取值必须靠近区间端点。两种 range 都把「中点映射到中点」，Y=128 处两者只差 2，
    /// 用中点做判据的测试即使 range 完全失效也会通过。
    func testSameBytesDecodeDifferentlyPerFourCC() throws {
        let video = try convertNV12(luma: 235, chromaBlue: 128, chromaRed: 128,
                                    matrix: .bt601, format: .nv12VideoRange)
        let full = try convertNV12(luma: 235, chromaBlue: 128, chromaRed: 128,
                                   matrix: .bt601, format: .nv12FullRange)
        XCTAssertEqual(video.green, 255, accuracy: tolerance, "video range 的 235 是白")
        XCTAssertEqual(full.green, 235, accuracy: tolerance, "full range 的 235 就是 235")
    }

    /// 矩阵必须真的传进 shader。纯色的白与黑对矩阵不敏感，必须用彩色验。
    func testMatrixSelectionChangesDecodedColor() throws {
        let bt601 = try convertNV12(luma: 145, chromaBlue: 54, chromaRed: 34,
                                    matrix: .bt601, format: .nv12VideoRange)
        let bt709 = try convertNV12(luma: 145, chromaBlue: 54, chromaRed: 34,
                                    matrix: .bt709, format: .nv12VideoRange)
        let difference = abs(bt601.red - bt709.red) + abs(bt601.green - bt709.green)
            + abs(bt601.blue - bt709.blue)
        XCTAssertGreaterThan(difference, 20, "两套矩阵对同一组 YCbCr 必须解出不同 RGB")
    }

    // MARK: - 5b.5 入口与出口往返

    /// BGRA → NV12 → BGRA 往返后应回到原色附近。
    ///
    /// 这条把入口与出口锁在一起：任一侧的系数写错，往返都会漂。单向测试各自通过
    /// 却往返漂移，说明两侧用的不是互逆的矩阵。
    func testRoundTripThroughNV12PreservesColor() throws {
        let originals: [(String, UInt8, UInt8, UInt8)] = [
            ("红", 255, 0, 0),
            ("绿", 0, 255, 0),
            ("蓝", 0, 0, 255),
            ("中灰", 128, 128, 128),
        ]

        for (label, red, green, blue) in originals {
            let bgraPool = try context.makePool(format: .bgra, width: width, height: height,
                                                minimumBufferCount: 2)
            let nv12Pool = try context.makePool(format: .nv12VideoRange,
                                                width: width, height: height,
                                                minimumBufferCount: 2)
            let sourceBuffer = try PixelBufferFactory.dequeue(from: bgraPool)
            let midBuffer = try PixelBufferFactory.dequeue(from: nv12Pool)
            PixelBufferInspector.fillSolidBGRA(sourceBuffer, red: red, green: green, blue: blue)

            let metadata = VideoFrameMetadata(timestamp: .zero,
                                              colorSpace: VideoColorSpace(matrix: .bt709))
            let source = try context.makeFrame(pixelBuffer: sourceBuffer, metadata: metadata)
            let middle = try context.makeFrame(pixelBuffer: midBuffer, metadata: metadata)

            let commandBuffer = try context.makeCommandBuffer()
            try BGRAToNV12Converter(context: context)
                .encode(into: commandBuffer, input: source, output: middle)

            let normalizer = InputNormalizer(context: context, width: width, height: height)
            let result = try XCTUnwrap(try normalizer.normalize(middle, into: commandBuffer))
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            XCTAssertNil(commandBuffer.error)

            let bytes = PixelBufferInspector.planeBytes(result.pixelBuffer, plane: 0)
            let offset = ((bytes.count / 4) / 2) * 4
            // 往返容差放宽到 6：两次 8 位量化叠加，且 video range 只有 219 级可用。
            XCTAssertTrue(abs(Int(bytes[offset + 2]) - Int(red)) <= 6, "\(label) 往返 R")
            XCTAssertTrue(abs(Int(bytes[offset + 1]) - Int(green)) <= 6, "\(label) 往返 G")
            XCTAssertTrue(abs(Int(bytes[offset]) - Int(blue)) <= 6, "\(label) 往返 B")
        }
    }

    // MARK: - 5b.1 直通

    func testBGRAInputIsPassedThroughUntouched() throws {
        let pool = try context.makePool(format: .bgra, width: width, height: height,
                                        minimumBufferCount: 2)
        let frame = try context.makeFrame(
            pixelBuffer: try PixelBufferFactory.dequeue(from: pool),
            timestamp: .zero
        )
        let normalizer = InputNormalizer(context: context, width: width, height: height)
        let commandBuffer = try context.makeCommandBuffer()

        let delivered = try normalizer.normalize(frame, into: commandBuffer)

        XCTAssertTrue(delivered === frame, "BGRA 入口应原样返回入参")
        XCTAssertEqual(normalizer.passthroughCount, 1)
        XCTAssertEqual(normalizer.convertedCount, 0)
        XCTAssertFalse(normalizer.hasAllocatedConversionResources,
                       "BGRA 采集下不应分配任何转换资源")
        commandBuffer.commit()
    }

    // MARK: - 5b.3 I420 平面入口

    private func makeI420Planes(luma: UInt8,
                                chromaBlue: UInt8,
                                chromaRed: UInt8) -> ([UInt8], [UInt8], [UInt8]) {
        (Array(repeating: luma, count: width * height),
         Array(repeating: chromaBlue, count: (width / 2) * (height / 2)),
         Array(repeating: chromaRed, count: (width / 2) * (height / 2)))
    }

    private func convertPlanes(luma: UInt8,
                               chromaBlue: UInt8,
                               chromaRed: UInt8,
                               matrix: VideoColorMatrix,
                               range: VideoColorRange) throws -> RGB {
        let (y, u, v) = makeI420Planes(luma: luma, chromaBlue: chromaBlue, chromaRed: chromaRed)
        let normalizer = InputNormalizer(context: context, width: width, height: height)

        return try y.withUnsafeBytes { yBuffer in
            try u.withUnsafeBytes { uBuffer in
                try v.withUnsafeBytes { vBuffer in
                    let source = I420PlaneSource(
                        luma: yBuffer.baseAddress!,
                        lumaStride: width,
                        chromaBlue: uBuffer.baseAddress!,
                        chromaBlueStride: width / 2,
                        chromaRed: vBuffer.baseAddress!,
                        chromaRedStride: width / 2,
                        width: width,
                        height: height,
                        colorSpace: VideoColorSpace(matrix: matrix),
                        colorRange: range,
                        timestamp: .zero
                    )
                    let commandBuffer = try context.makeCommandBuffer()
                    let output = try XCTUnwrap(try normalizer.normalize(source,
                                                                       into: commandBuffer))
                    commandBuffer.commit()
                    commandBuffer.waitUntilCompleted()
                    XCTAssertNil(commandBuffer.error)

                    let bytes = PixelBufferInspector.planeBytes(output.pixelBuffer, plane: 0)
                    let offset = ((bytes.count / 4) / 2) * 4
                    return RGB(red: Int(bytes[offset + 2]),
                               green: Int(bytes[offset + 1]),
                               blue: Int(bytes[offset]))
                }
            }
        }
    }

    /// 平面入口与 NV12 入口对同一组 YCbCr 必须给出一致结果——两条路径共用同一套系数。
    func testPlaneSourceMatchesBiPlanarResult() throws {
        let viaPlanes = try convertPlanes(luma: 145, chromaBlue: 54, chromaRed: 34,
                                         matrix: .bt601, range: .video)
        let viaNV12 = try convertNV12(luma: 145, chromaBlue: 54, chromaRed: 34,
                                     matrix: .bt601, format: .nv12VideoRange)
        assertMatches(viaPlanes, red: viaNV12.red, green: viaNV12.green, blue: viaNV12.blue,
                      "I420 平面入口与 NV12 入口")
    }

    func testPlaneSourceDecodesStandardPrimaries() throws {
        assertMatches(try convertPlanes(luma: 81, chromaBlue: 90, chromaRed: 240,
                                        matrix: .bt601, range: .video),
                      red: 255, green: 0, blue: 0, "I420 BT.601 红")
    }

    /// stride 大于宽度（有行填充）时不得斜向撕裂。
    func testPlaneSourceHonoursSourceStride() throws {
        let padding = 7
        let lumaStride = width + padding
        let chromaStride = width / 2 + padding
        var y = [UInt8](repeating: 0, count: lumaStride * height)
        var u = [UInt8](repeating: 0, count: chromaStride * (height / 2))
        var v = [UInt8](repeating: 0, count: chromaStride * (height / 2))
        // 只填有效区域；填充字节留作与有效数据截然不同的 0，若被误读即可见。
        for row in 0..<height {
            for column in 0..<width { y[row * lumaStride + column] = 145 }
        }
        for row in 0..<(height / 2) {
            for column in 0..<(width / 2) {
                u[row * chromaStride + column] = 54
                v[row * chromaStride + column] = 34
            }
        }

        let normalizer = InputNormalizer(context: context, width: width, height: height)
        let result: RGB = try y.withUnsafeBytes { yBuffer in
            try u.withUnsafeBytes { uBuffer in
                try v.withUnsafeBytes { vBuffer in
                    let source = I420PlaneSource(
                        luma: yBuffer.baseAddress!,
                        lumaStride: lumaStride,
                        chromaBlue: uBuffer.baseAddress!,
                        chromaBlueStride: chromaStride,
                        chromaRed: vBuffer.baseAddress!,
                        chromaRedStride: chromaStride,
                        width: width,
                        height: height,
                        colorSpace: VideoColorSpace(matrix: .bt601),
                        colorRange: .video,
                        timestamp: .zero
                    )
                    let commandBuffer = try context.makeCommandBuffer()
                    let output = try XCTUnwrap(try normalizer.normalize(source,
                                                                       into: commandBuffer))
                    commandBuffer.commit()
                    commandBuffer.waitUntilCompleted()

                    let bytes = PixelBufferInspector.planeBytes(output.pixelBuffer, plane: 0)
                    // 取最后一行的中间像素：若按来源 stride 整块拷贝，末行错位最严重。
                    let rowStart = (height - 1) * width * 4
                    let offset = rowStart + (width / 2) * 4
                    return RGB(red: Int(bytes[offset + 2]),
                               green: Int(bytes[offset + 1]),
                               blue: Int(bytes[offset]))
                }
            }
        }
        assertMatches(result, red: 0, green: 255, blue: 0, "带行填充的末行")
    }

    // MARK: - 5b.4 拒绝非法平面入口

    func testOddDimensionsAreRejected() throws {
        let plane = [UInt8](repeating: 128, count: 64)
        let normalizer = InputNormalizer(context: context, width: 15, height: 15)
        let commandBuffer = try context.makeCommandBuffer()
        try plane.withUnsafeBytes { buffer in
            let source = I420PlaneSource(
                luma: buffer.baseAddress!, lumaStride: 15,
                chromaBlue: buffer.baseAddress!, chromaBlueStride: 8,
                chromaRed: buffer.baseAddress!, chromaRedStride: 8,
                width: 15, height: 15,
                colorSpace: VideoColorSpace(matrix: .bt601),
                colorRange: .video,
                timestamp: .zero
            )
            XCTAssertThrowsError(try normalizer.normalize(source, into: commandBuffer)) { error in
                guard case ColorConversionError.planeSourceInvalid = error else {
                    return XCTFail("期望 planeSourceInvalid，实际 \(error)")
                }
            }
        }
        commandBuffer.commit()
    }

    func testUndersizedStrideIsRejected() throws {
        let plane = [UInt8](repeating: 128, count: 1024)
        let normalizer = InputNormalizer(context: context, width: width, height: height)
        let commandBuffer = try context.makeCommandBuffer()
        try plane.withUnsafeBytes { buffer in
            let source = I420PlaneSource(
                luma: buffer.baseAddress!, lumaStride: width - 1,
                chromaBlue: buffer.baseAddress!, chromaBlueStride: width / 2,
                chromaRed: buffer.baseAddress!, chromaRedStride: width / 2,
                width: width, height: height,
                colorSpace: VideoColorSpace(matrix: .bt601),
                colorRange: .video,
                timestamp: .zero
            )
            XCTAssertThrowsError(try normalizer.normalize(source, into: commandBuffer)) { error in
                guard case ColorConversionError.planeSourceInvalid = error else {
                    return XCTFail("期望 planeSourceInvalid，实际 \(error)")
                }
            }
        }
        commandBuffer.commit()
    }

    /// I420 的 fourcc 必须由 range 决定，与出口同一原则。
    func testPlaneSourceFourCCFollowsRange() {
        let plane = [UInt8](repeating: 0, count: 4)
        plane.withUnsafeBytes { buffer in
            let makeSource = { (range: VideoColorRange) in
                I420PlaneSource(
                    luma: buffer.baseAddress!, lumaStride: 2,
                    chromaBlue: buffer.baseAddress!, chromaBlueStride: 1,
                    chromaRed: buffer.baseAddress!, chromaRedStride: 1,
                    width: 2, height: 2,
                    colorSpace: VideoColorSpace(matrix: .bt601),
                    colorRange: range,
                    timestamp: .zero
                )
            }
            XCTAssertEqual(makeSource(.full).pixelFormat, .i420FullRange)
            XCTAssertEqual(makeSource(.video).pixelFormat, .i420VideoRange)
        }
    }

    // MARK: - 元数据与无头

    func testMetadataSurvivesNormalization() throws {
        let pool = try context.makePool(format: .nv12VideoRange, width: width, height: height,
                                        minimumBufferCount: 2)
        let buffer = try PixelBufferFactory.dequeue(from: pool)
        PixelBufferInspector.fillPlane(buffer, plane: 0, withBytes: [128])
        PixelBufferInspector.fillPlane(buffer, plane: 1, withBytes: [128, 128])

        let timestamp = CMTime(value: 9_876, timescale: 600)
        var metadata = VideoFrameMetadata(timestamp: timestamp,
                                          colorSpace: VideoColorSpace(matrix: .bt709))
        metadata.rotation = .rotation270
        metadata.isMirrored = true

        let normalizer = InputNormalizer(context: context, width: width, height: height)
        let commandBuffer = try context.makeCommandBuffer()
        let output = try XCTUnwrap(try normalizer.normalize(
            try context.makeFrame(pixelBuffer: buffer, metadata: metadata),
            into: commandBuffer
        ))
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        XCTAssertEqual(output.format, .bgra)
        XCTAssertEqual(output.metadata.timestamp, timestamp)
        XCTAssertEqual(output.metadata.rotation, .rotation270)
        XCTAssertTrue(output.metadata.isMirrored)
        XCTAssertEqual(output.metadata.colorSpace.matrix, .bt709)
    }

    func testNormalizationRunsHeadlessOffTheMainThread() throws {
        let pool = try context.makePool(format: .nv12VideoRange, width: width, height: height,
                                        minimumBufferCount: 2)
        let buffer = try PixelBufferFactory.dequeue(from: pool)
        PixelBufferInspector.fillPlane(buffer, plane: 0, withBytes: [200])
        PixelBufferInspector.fillPlane(buffer, plane: 1, withBytes: [128, 128])

        let metadata = VideoFrameMetadata(timestamp: .zero,
                                          colorSpace: VideoColorSpace(matrix: .bt601))
        let frame = try context.makeFrame(pixelBuffer: buffer, metadata: metadata)
        let normalizer = InputNormalizer(context: context, width: width, height: height)
        let finished = expectation(description: "headless normalization")

        DispatchQueue.global(qos: .userInitiated).async {
            XCTAssertFalse(Thread.isMainThread)
            do {
                let commandBuffer = try self.context.makeCommandBuffer()
                XCTAssertNotNil(try normalizer.normalize(frame, into: commandBuffer))
                commandBuffer.commit()
                commandBuffer.waitUntilCompleted()
                XCTAssertNil(commandBuffer.error)
            } catch {
                XCTFail("无头归一化失败：\(error)")
            }
            finished.fulfill()
        }

        wait(for: [finished], timeout: 10)
    }

    /// BGRA 输入不该被送进 YCbCr kernel——那会白付一次全帧拷贝。
    func testConverterRejectsBGRAInput() throws {
        let pool = try context.makePool(format: .bgra, width: width, height: height,
                                        minimumBufferCount: 3)
        let converter = try YCbCrToBGRAConverter(context: context)
        let input = try context.makeFrame(
            pixelBuffer: try PixelBufferFactory.dequeue(from: pool), timestamp: .zero
        )
        let output = try context.makeFrame(
            pixelBuffer: try PixelBufferFactory.dequeue(from: pool), timestamp: .zero
        )
        let commandBuffer = try context.makeCommandBuffer()

        XCTAssertThrowsError(
            try converter.encode(into: commandBuffer, input: input, output: output)
        ) { error in
            guard case ColorConversionError.unsupportedConversion = error else {
                return XCTFail("期望 unsupportedConversion，实际 \(error)")
            }
        }
        commandBuffer.commit()
    }
}
