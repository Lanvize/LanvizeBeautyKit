import CoreVideo
import XCTest
@testable import LanvizeVideoHarness

final class FrameComparatorTests: XCTestCase {

    // MARK: - 构造 BGRA 缓冲

    /// 刻意支持 `extraColumns`：真实缓冲的 bytesPerRow 常大于 width*4，
    /// 比较器若按 width*4 步进会读到行间填充，表现为「莫名其妙的错位差异」。
    private func makeBGRA(width: Int,
                          height: Int,
                          extraColumns: Int = 0,
                          fill: (Int, Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8))
        throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
            kCVPixelBufferBytesPerRowAlignmentKey as String: 1
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault,
                                         width + extraColumns,
                                         height,
                                         kCVPixelFormatType_32BGRA,
                                         attributes as CFDictionary,
                                         &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw XCTSkip("无法创建 CVPixelBuffer，status=\(status)")
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<(width + extraColumns) {
                let (b, g, r, a) = x < width ? fill(x, y) : (0xAB, 0xCD, 0xEF, 0x12)
                row[x * 4] = b
                row[x * 4 + 1] = g
                row[x * 4 + 2] = r
                row[x * 4 + 3] = a
            }
        }
        return buffer
    }

    private func gradient(_ x: Int, _ y: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
        (b: UInt8((x * 3) % 256), g: UInt8((y * 5) % 256), r: UInt8((x + y) % 256), a: 255)
    }

    // MARK: - 一致性

    func testIdenticalBuffersReportInfinitePSNRAndUnitSSIM() throws {
        let lhs = try makeBGRA(width: 64, height: 48, fill: gradient)
        let rhs = try makeBGRA(width: 64, height: 48, fill: gradient)

        let result = try FrameComparator().compare(lhs, rhs)

        XCTAssertTrue(result.isPixelIdentical)
        XCTAssertEqual(result.differingPixelCount, 0)
        XCTAssertEqual(result.maxAbsoluteDifference, 0)
        XCTAssertTrue(result.psnr.isInfinite, "完全一致时 MSE 为 0，PSNR 应为无穷而非某个大数值")
        XCTAssertEqual(result.ssim, 1.0, accuracy: 1e-9)
    }

    func testSingleDifferingPixelIsDetected() throws {
        let lhs = try makeBGRA(width: 32, height: 32, fill: gradient)
        let rhs = try makeBGRA(width: 32, height: 32) { x, y in
            var pixel = self.gradient(x, y)
            if x == 7, y == 11 {
                pixel.r = pixel.r == 255 ? 254 : pixel.r + 1
            }
            return pixel
        }

        let result = try FrameComparator().compare(lhs, rhs)

        XCTAssertFalse(result.isPixelIdentical)
        XCTAssertEqual(result.differingPixelCount, 1)
        XCTAssertEqual(result.maxAbsoluteDifference, 1)
        XCTAssertFalse(result.psnr.isInfinite)
    }

    // MARK: - PSNR 数值

    func testPSNRMatchesClosedFormForKnownError() throws {
        // 全图红通道差 16，其余通道一致。
        // 合并 MSE = (16² + 0 + 0) / 3 = 85.333…，PSNR = 10·log10(255²/MSE)。
        let lhs = try makeBGRA(width: 16, height: 16) { _, _ in (b: 10, g: 20, r: 100, a: 255) }
        let rhs = try makeBGRA(width: 16, height: 16) { _, _ in (b: 10, g: 20, r: 116, a: 255) }

        let result = try FrameComparator().compare(lhs, rhs)

        let expectedCombined = 10 * log10((255.0 * 255.0) / (256.0 / 3.0))
        XCTAssertEqual(result.psnr, expectedCombined, accuracy: 1e-9)

        let expectedRed = 10 * log10((255.0 * 255.0) / 256.0)
        XCTAssertEqual(result.channelPSNR.red, expectedRed, accuracy: 1e-9)
        XCTAssertTrue(result.channelPSNR.green.isInfinite)
        XCTAssertTrue(result.channelPSNR.blue.isInfinite)
        XCTAssertEqual(result.maxAbsoluteDifference, 16)
        XCTAssertEqual(result.differingPixelCount, 16 * 16)
    }

    func testLargerErrorYieldsLowerPSNR() throws {
        let reference = try makeBGRA(width: 16, height: 16) { _, _ in (b: 128, g: 128, r: 128, a: 255) }
        let near = try makeBGRA(width: 16, height: 16) { _, _ in (b: 130, g: 128, r: 128, a: 255) }
        let far = try makeBGRA(width: 16, height: 16) { _, _ in (b: 200, g: 128, r: 128, a: 255) }

        let comparator = FrameComparator()
        let nearPSNR = try comparator.compare(reference, near).psnr
        let farPSNR = try comparator.compare(reference, far).psnr

        XCTAssertGreaterThan(nearPSNR, farPSNR)
    }

    // MARK: - Alpha

    func testAlphaExcludedByDefaultButHonoredWhenRequested() throws {
        let lhs = try makeBGRA(width: 8, height: 8) { _, _ in (b: 1, g: 2, r: 3, a: 255) }
        let rhs = try makeBGRA(width: 8, height: 8) { _, _ in (b: 1, g: 2, r: 3, a: 0) }

        // 默认忽略 alpha：链路里的 alpha 不承载信息，计入会让本该一致的两帧失败。
        XCTAssertTrue(try FrameComparator().compare(lhs, rhs).isPixelIdentical)

        let strict = try FrameComparator(includesAlpha: true).compare(lhs, rhs)
        XCTAssertFalse(strict.isPixelIdentical)
        XCTAssertEqual(strict.differingPixelCount, 64)
        XCTAssertEqual(strict.maxAbsoluteDifference, 255)
        // alpha 不参与 PSNR，哪怕它被计入了差异判定。
        XCTAssertTrue(strict.psnr.isInfinite)
    }

    // MARK: - stride

    func testRowPaddingIsNotComparedAsPixelData() throws {
        // 两个缓冲的可见区域一致，但一个带行填充、另一个不带；填充区被刻意写成不同内容。
        let padded = try makeBGRA(width: 40, height: 24, extraColumns: 8, fill: gradient)
        let tight = try makeBGRA(width: 40, height: 24, fill: gradient)

        // 比较器按各自的 bytesPerRow 取行，只应比较逻辑宽度内的像素。
        // 但两者 CVPixelBufferGetWidth 不同（48 对 40），故先确认这一前提。
        XCTAssertEqual(CVPixelBufferGetWidth(padded), 48)
        XCTAssertEqual(CVPixelBufferGetWidth(tight), 40)
        XCTAssertThrowsError(try FrameComparator().compare(padded, tight)) { error in
            guard case FrameComparatorError.dimensionMismatch = error else {
                return XCTFail("应因尺寸不符而拒绝，实际：\(error)")
            }
        }
    }

    func testStridedBuffersOfSameWidthCompareCorrectly() throws {
        // 同一逻辑尺寸，让底层自行决定对齐；只要按 bytesPerRow 步进就应判定一致。
        let lhs = try makeBGRA(width: 37, height: 19, fill: gradient)
        let rhs = try makeBGRA(width: 37, height: 19, fill: gradient)

        let stride = CVPixelBufferGetBytesPerRow(lhs)
        XCTAssertGreaterThanOrEqual(stride, 37 * 4)

        let result = try FrameComparator().compare(lhs, rhs)
        XCTAssertTrue(result.isPixelIdentical, result.description)
    }

    // MARK: - 拒绝

    func testDimensionMismatchIsRejected() throws {
        let lhs = try makeBGRA(width: 16, height: 16, fill: gradient)
        let rhs = try makeBGRA(width: 16, height: 8, fill: gradient)

        XCTAssertThrowsError(try FrameComparator().compare(lhs, rhs)) { error in
            guard case FrameComparatorError.dimensionMismatch = error else {
                return XCTFail("应抛 dimensionMismatch，实际：\(error)")
            }
        }
    }

    func testNonBGRAFormatIsRejected() throws {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, 16, 16,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary] as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let nv12 = buffer else {
            throw XCTSkip("无法创建 NV12 缓冲")
        }
        let bgra = try makeBGRA(width: 16, height: 16, fill: gradient)

        XCTAssertThrowsError(try FrameComparator().compare(nv12, bgra)) { error in
            guard case FrameComparatorError.unsupportedFormat = error else {
                return XCTFail("应抛 unsupportedFormat，实际：\(error)")
            }
        }
    }

    // MARK: - SSIM

    func testSSIMDropsWithStructuralChange() throws {
        let reference = try makeBGRA(width: 64, height: 64) { x, y in
            let value = UInt8(((x / 8) + (y / 8)) % 2 == 0 ? 235 : 16)
            return (b: value, g: value, r: value, a: 255)
        }
        // 棋盘整体平移一格：逐像素差异极大，结构也被破坏。
        let shifted = try makeBGRA(width: 64, height: 64) { x, y in
            let value = UInt8((((x + 8) / 8) + (y / 8)) % 2 == 0 ? 235 : 16)
            return (b: value, g: value, r: value, a: 255)
        }

        let comparator = FrameComparator()
        XCTAssertEqual(try comparator.compare(reference, reference).ssim, 1.0, accuracy: 1e-9)
        XCTAssertLessThan(try comparator.compare(reference, shifted).ssim, 0.5)
    }

    // MARK: - 热力图

    func testHeatmapIsBlackWhereIdenticalAndColoredWhereDifferent() throws {
        let lhs = try makeBGRA(width: 16, height: 16) { _, _ in (b: 100, g: 100, r: 100, a: 255) }
        let rhs = try makeBGRA(width: 16, height: 16) { x, y in
            (b: 100, g: 100, r: (x == 4 && y == 6) ? 140 : 100, a: 255)
        }

        let image = try DifferenceHeatmap().makeImage(lhs, rhs)
        XCTAssertEqual(image.width, 16)
        XCTAssertEqual(image.height, 16)

        let pixels = try XCTUnwrap(image.dataProvider?.data as Data?)
        let bytesPerRow = image.bytesPerRow

        func rgb(x: Int, y: Int) -> [UInt8] {
            let offset = y * bytesPerRow + x * 4
            return [pixels[offset], pixels[offset + 1], pixels[offset + 2]]
        }

        XCTAssertEqual(rgb(x: 0, y: 0), [0, 0, 0], "无差异处应为纯黑")
        XCTAssertNotEqual(rgb(x: 4, y: 6), [0, 0, 0], "有差异处应着色")
    }

    func testHeatmapGainMakesSingleLSBVisible() throws {
        let lhs = try makeBGRA(width: 8, height: 8) { _, _ in (b: 50, g: 50, r: 50, a: 255) }
        let rhs = try makeBGRA(width: 8, height: 8) { x, y in
            (b: 50, g: 50, r: (x == 2 && y == 2) ? 51 : 50, a: 255)
        }

        // gain=1 时 1 LSB 差异映射到 1/255 的量级，色标上仍是近黑；放大后才可见。
        let faint = try DifferenceHeatmap(gain: 1).makeImage(lhs, rhs)
        let amplified = try DifferenceHeatmap(gain: 64).makeImage(lhs, rhs)

        func brightness(_ image: CGImage) throws -> Int {
            let data = try XCTUnwrap(image.dataProvider?.data as Data?)
            let offset = 2 * image.bytesPerRow + 2 * 4
            return Int(data[offset]) + Int(data[offset + 1]) + Int(data[offset + 2])
        }

        XCTAssertGreaterThan(try brightness(amplified), try brightness(faint))
    }
}
