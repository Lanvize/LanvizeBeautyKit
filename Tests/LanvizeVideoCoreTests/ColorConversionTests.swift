import CoreMedia
import CoreVideo
import Metal
import XCTest

@testable import LanvizeVideoCore

/// BGRA → NV12 的色彩正确性。
///
/// 期望值全部取自 BT.601 / BT.709 标准里公认的原色 Y'CbCr 三元组，**不复用生产代码的系数表**
/// ——否则测试只是把同一份系数抄了两遍，系数写错时两边一起错。
final class ColorConversionTests: XCTestCase {

    private var context: GPUContext!
    private var converter: BGRAToNV12Converter!

    /// 容差 2：着色器以 fast math 编译，加上 8 位量化与四舍五入。
    private let tolerance = 2

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("当前环境无可用 MTLDevice")
        }
        context = try GPUContext()
        converter = try BGRAToNV12Converter(context: context)
    }

    override func tearDown() {
        converter = nil
        context = nil
        super.tearDown()
    }

    // MARK: - 驱动

    private struct YCbCr {
        let luma: Int
        let chromaBlue: Int
        let chromaRed: Int
    }

    private func convert(red: UInt8,
                         green: UInt8,
                         blue: UInt8,
                         matrix: VideoColorMatrix,
                         outputFormat: VideoPixelFormat,
                         width: Int = 8,
                         height: Int = 8) throws -> YCbCr {
        let sourcePool = try context.makePool(format: .bgra, width: width, height: height,
                                              minimumBufferCount: 2)
        let targetPool = try context.makePool(format: outputFormat, width: width, height: height,
                                              minimumBufferCount: 2)

        let sourceBuffer = try PixelBufferFactory.dequeue(from: sourcePool)
        let targetBuffer = try PixelBufferFactory.dequeue(from: targetPool)
        PixelBufferInspector.fillSolidBGRA(sourceBuffer, red: red, green: green, blue: blue)

        let metadata = VideoFrameMetadata(timestamp: .zero,
                                          colorSpace: VideoColorSpace(matrix: matrix))
        let input = try context.makeFrame(pixelBuffer: sourceBuffer, metadata: metadata)
        let output = try context.makeFrame(pixelBuffer: targetBuffer, metadata: metadata)

        let commandBuffer = try context.makeCommandBuffer()
        try converter.encode(into: commandBuffer, input: input, output: output)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertNil(commandBuffer.error)

        let luma = PixelBufferInspector.planeBytes(targetBuffer, plane: 0)
        let chroma = PixelBufferInspector.planeBytes(targetBuffer, plane: 1)
        XCTAssertFalse(luma.isEmpty)
        XCTAssertFalse(chroma.isEmpty)

        // 纯色输入下整个平面应当一致；取中间样本避免边界钳制的影响。
        return YCbCr(luma: Int(luma[luma.count / 2]),
                     chromaBlue: Int(chroma[(chroma.count / 4) * 2]),
                     chromaRed: Int(chroma[(chroma.count / 4) * 2 + 1]))
    }

    private func assertMatches(_ actual: YCbCr,
                               luma: Int,
                               chromaBlue: Int,
                               chromaRed: Int,
                               _ label: String,
                               file: StaticString = #filePath,
                               line: UInt = #line) {
        XCTAssertEqual(actual.luma, luma, accuracy: tolerance,
                       "\(label) 的 Y", file: file, line: line)
        XCTAssertEqual(actual.chromaBlue, chromaBlue, accuracy: tolerance,
                       "\(label) 的 Cb", file: file, line: line)
        XCTAssertEqual(actual.chromaRed, chromaRed, accuracy: tolerance,
                       "\(label) 的 Cr", file: file, line: line)
    }

    // MARK: - 6.5 range 必须与 fourcc 一致

    /// `420v` 的白色是 235 而非 255。若这里得到 255，说明范围按 full 处理了，
    /// 下游会把它当 video 反解，表现为高光溢出。
    func testVideoRangeWhiteIsClampedTo235() throws {
        let result = try convert(red: 255, green: 255, blue: 255,
                                 matrix: .bt601, outputFormat: .nv12VideoRange)
        assertMatches(result, luma: 235, chromaBlue: 128, chromaRed: 128, "video range 白")
    }

    /// `420v` 的黑色是 16 而非 0。得到 0 则下游反解后暗部被压死。
    func testVideoRangeBlackIsLiftedTo16() throws {
        let result = try convert(red: 0, green: 0, blue: 0,
                                 matrix: .bt601, outputFormat: .nv12VideoRange)
        assertMatches(result, luma: 16, chromaBlue: 128, chromaRed: 128, "video range 黑")
    }

    /// `420f` 占满 [0,255]。与上面两条对照，验证范围确实由 fourcc 驱动。
    func testFullRangeUsesTheWholeCodeRange() throws {
        let white = try convert(red: 255, green: 255, blue: 255,
                                matrix: .bt601, outputFormat: .nv12FullRange)
        let black = try convert(red: 0, green: 0, blue: 0,
                                matrix: .bt601, outputFormat: .nv12FullRange)

        assertMatches(white, luma: 255, chromaBlue: 128, chromaRed: 128, "full range 白")
        assertMatches(black, luma: 0, chromaBlue: 128, chromaRed: 128, "full range 黑")
    }

    /// 每一个 fourcc 都必须蕴含唯一确定的范围。这条覆盖全部格式而非只覆盖 NV12：
    /// 曾经 `.i420` 单独映射 `y420` 却报告 full range，正是这类不一致。
    func testEveryFourCCImpliesItsOwnRange() {
        let expected: [VideoPixelFormat: VideoColorRange] = [
            .bgra: .full,
            .nv12FullRange: .full,
            .nv12VideoRange: .video,
            .i420FullRange: .full,
            .i420VideoRange: .video,
        ]
        for (format, range) in expected {
            XCTAssertEqual(format.colorRange, range, "\(format) 的范围")
            XCTAssertNoThrow(try format.validateRangeConsistency(range))
        }
        // fourcc 必须两两不同，否则 init(cvPixelFormat:) 无法区分。
        XCTAssertEqual(Set(expected.keys.map(\.cvPixelFormat)).count, expected.count)
        for format in expected.keys {
            XCTAssertEqual(VideoPixelFormat(cvPixelFormat: format.cvPixelFormat), format)
        }
    }

    func testRangeConsistencyValidationRejectsMismatchedPairs() {
        XCTAssertNoThrow(try VideoPixelFormat.nv12VideoRange.validateRangeConsistency(.video))
        XCTAssertNoThrow(try VideoPixelFormat.nv12FullRange.validateRangeConsistency(.full))

        XCTAssertThrowsError(
            try VideoPixelFormat.nv12VideoRange.validateRangeConsistency(.full)
        ) { error in
            guard case ColorConversionError.rangeFourCCMismatch = error else {
                return XCTFail("期望 rangeFourCCMismatch，实际 \(error)")
            }
        }
    }

    /// 用构造器选 fourcc，让不一致无法表达。
    func testNV12RequirementPicksFourCCFromRange() {
        XCTAssertEqual(SinkRequirement.nv12(range: .full).pixelFormat, .nv12FullRange)
        XCTAssertEqual(SinkRequirement.nv12(range: .video).pixelFormat, .nv12VideoRange)
    }

    // MARK: - 6.3 矩阵选择

    /// BT.601 video range 的原色三元组，取自标准。
    func testBT601PrimariesMatchStandardValues() throws {
        assertMatches(try convert(red: 255, green: 0, blue: 0,
                                  matrix: .bt601, outputFormat: .nv12VideoRange),
                      luma: 81, chromaBlue: 90, chromaRed: 240, "BT.601 红")
        assertMatches(try convert(red: 0, green: 255, blue: 0,
                                  matrix: .bt601, outputFormat: .nv12VideoRange),
                      luma: 145, chromaBlue: 54, chromaRed: 34, "BT.601 绿")
        assertMatches(try convert(red: 0, green: 0, blue: 255,
                                  matrix: .bt601, outputFormat: .nv12VideoRange),
                      luma: 41, chromaBlue: 240, chromaRed: 110, "BT.601 蓝")
    }

    /// BT.709 video range 的原色三元组，取自标准。
    func testBT709PrimariesMatchStandardValues() throws {
        assertMatches(try convert(red: 255, green: 0, blue: 0,
                                  matrix: .bt709, outputFormat: .nv12VideoRange),
                      luma: 63, chromaBlue: 102, chromaRed: 240, "BT.709 红")
        assertMatches(try convert(red: 0, green: 255, blue: 0,
                                  matrix: .bt709, outputFormat: .nv12VideoRange),
                      luma: 173, chromaBlue: 42, chromaRed: 26, "BT.709 绿")
        assertMatches(try convert(red: 0, green: 0, blue: 255,
                                  matrix: .bt709, outputFormat: .nv12VideoRange),
                      luma: 32, chromaBlue: 240, chromaRed: 118, "BT.709 蓝")
    }

    /// 两套矩阵对同一输入必须给出不同结果，否则矩阵参数根本没生效。
    func testMatrixSelectionActuallyChangesOutput() throws {
        let bt601 = try convert(red: 0, green: 255, blue: 0,
                                matrix: .bt601, outputFormat: .nv12VideoRange)
        let bt709 = try convert(red: 0, green: 255, blue: 0,
                                matrix: .bt709, outputFormat: .nv12VideoRange)
        XCTAssertGreaterThan(abs(bt601.luma - bt709.luma), 20,
                             "BT.709 的绿色权重远高于 BT.601，Y 应有明显差异")
    }

    // MARK: - 6.4 attachments

    func testColorDescriptionIsWrittenToAttachments() throws {
        let sourcePool = try context.makePool(format: .bgra, width: 8, height: 8,
                                              minimumBufferCount: 2)
        let targetPool = try context.makePool(format: .nv12VideoRange, width: 8, height: 8,
                                              minimumBufferCount: 2)
        let sourceBuffer = try PixelBufferFactory.dequeue(from: sourcePool)
        let targetBuffer = try PixelBufferFactory.dequeue(from: targetPool)
        PixelBufferInspector.fillSolidBGRA(sourceBuffer, red: 128, green: 128, blue: 128)

        let metadata = VideoFrameMetadata(timestamp: .zero,
                                          colorSpace: VideoColorSpace(matrix: .bt709))
        let commandBuffer = try context.makeCommandBuffer()
        try converter.encode(
            into: commandBuffer,
            input: try context.makeFrame(pixelBuffer: sourceBuffer, metadata: metadata),
            output: try context.makeFrame(pixelBuffer: targetBuffer, metadata: metadata)
        )
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        let matrix = CVBufferCopyAttachment(targetBuffer, kCVImageBufferYCbCrMatrixKey, nil)
        let primaries = CVBufferCopyAttachment(targetBuffer, kCVImageBufferColorPrimariesKey, nil)
        let transfer = CVBufferCopyAttachment(targetBuffer,
                                              kCVImageBufferTransferFunctionKey, nil)

        XCTAssertEqual(matrix as? NSString, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        XCTAssertEqual(primaries as? NSString, kCVImageBufferColorPrimaries_ITU_R_709_2)
        XCTAssertEqual(transfer as? NSString, kCVImageBufferTransferFunction_ITU_R_709_2)
    }

    /// 写进 attachments 的矩阵必须能被读回，构成闭环。
    func testColorSpaceRoundTripsThroughAttachments() throws {
        let pool = try context.makePool(format: .nv12VideoRange, width: 8, height: 8,
                                       minimumBufferCount: 2)
        let buffer = try PixelBufferFactory.dequeue(from: pool)

        for matrix in [VideoColorMatrix.bt601, .bt709, .bt2020] {
            VideoColorSpace(matrix: matrix).write(to: buffer)
            XCTAssertEqual(VideoColorSpace.read(from: buffer).matrix, matrix)
        }
    }

    // MARK: - 前置条件

    func testConverterRejectsNonBGRAInput() throws {
        let pool = try context.makePool(format: .nv12VideoRange, width: 8, height: 8,
                                       minimumBufferCount: 3)
        let metadata = VideoFrameMetadata(timestamp: .zero,
                                          colorSpace: VideoColorSpace(matrix: .bt709))
        let input = try context.makeFrame(pixelBuffer: try PixelBufferFactory.dequeue(from: pool),
                                          metadata: metadata)
        let output = try context.makeFrame(pixelBuffer: try PixelBufferFactory.dequeue(from: pool),
                                           metadata: metadata)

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

private func XCTAssertEqual(_ actual: Int,
                            _ expected: Int,
                            accuracy: Int,
                            _ message: String,
                            file: StaticString = #filePath,
                            line: UInt = #line) {
    XCTAssertTrue(abs(actual - expected) <= accuracy,
                  "\(message)：期望 \(expected) ± \(accuracy)，实际 \(actual)",
                  file: file, line: line)
}
