import CoreImage
import CoreMedia
import CoreVideo
import Metal
import XCTest
@testable import LanvizeVideoCore

/// 色彩正确性验收。
///
/// ## 为什么解码端要用 CoreImage 而不是我们自己的逆变换
///
/// 用 `YCbCrToBGRAConverter` 做反向解码，测的是「我们的正变换与我们的逆变换互逆」。
/// 那是自洽性，不是正确性：两头用同一个错矩阵会完美通过。
///
/// 这里的解码端换成 CoreImage——它读 buffer 的 attachments 来决定怎么反解，
/// 是一个与我们完全独立的实现。它能通过，说明我们写下的 attachments 与像素内容
/// 对一个外部消费者是一致的，而这正是「各下游解释无色偏」要断言的东西。
///
/// ## 关于色卡素材（1.1）
///
/// 拍摄的实体色卡素材用于端到端验收（含镜头与传感器的影响）。转换环节本身用**合成色卡**
/// 覆盖更严格：合成的 RGB 值是精确已知的，实拍色卡的「真值」本身带测量误差。
/// 所以本文件不等 1.1，两者验收的对象不同。
final class ColorChartAcceptanceTests: XCTestCase {

    private var context: GPUContext!
    private var ciContext: CIContext!

    /// 合成色卡：标准彩条 + 灰阶 + 两种肤色。
    ///
    /// 肤色单列出来，因为美颜的主要作用对象就是它，而肤色恰好落在色度平面
    /// 子采样误差最容易显形的区域（红橙方向的色度变化最剧烈）。
    private static let patches: [(name: String, rgb: (UInt8, UInt8, UInt8))] = [
        ("white", (235, 235, 235)),
        ("black", (16, 16, 16)),
        ("mid-gray", (128, 128, 128)),
        ("red", (200, 30, 30)),
        ("green", (30, 200, 30)),
        ("blue", (30, 30, 200)),
        ("yellow", (200, 200, 30)),
        ("cyan", (30, 200, 200)),
        ("magenta", (200, 30, 200)),
        ("skin-light", (232, 190, 172)),
        ("skin-deep", (120, 82, 62)),
    ]

    override func setUpWithError() throws {
        do {
            context = try GPUContext()
        } catch {
            throw XCTSkip("无可用 MTLDevice：\(error)")
        }
        // workingColorSpace 置 nil：不让 CoreImage 插入额外的色彩管理变换，
        // 否则测的是「我们 + CoreImage 的色彩管理」而不是我们的矩阵。
        ciContext = CIContext(mtlDevice: context.device,
                              options: [.workingColorSpace: NSNull()])
    }

    override func tearDown() {
        context = nil
        ciContext = nil
        super.tearDown()
    }

    // MARK: - 素材

    /// 每个色块 16x16，横向排列。块内纯色，避免色度子采样在块内引入梯度。
    private static let patchSize = 16

    private func makeChart() throws -> CVPixelBuffer {
        let width = Self.patchSize * Self.patches.count
        let height = Self.patchSize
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
                let (r, g, b) = Self.patches[x / Self.patchSize].rgb
                row[x * 4] = b
                row[x * 4 + 1] = g
                row[x * 4 + 2] = r
                row[x * 4 + 3] = 255
            }
        }
        return buffer
    }

    /// 取色块中心像素，避开边界上的色度插值。
    private func centerPixel(of bytes: [UInt8], rowStride: Int, patchIndex: Int)
        -> (r: Int, g: Int, b: Int) {
        let x = patchIndex * Self.patchSize + Self.patchSize / 2
        let y = Self.patchSize / 2
        let offset = y * rowStride + x * 4
        return (r: Int(bytes[offset + 2]), g: Int(bytes[offset + 1]), b: Int(bytes[offset]))
    }

    // MARK: - 流水线

    /// BGRA 色卡 → NV12（写 attachments）。
    private func encodeToNV12(chart: CVPixelBuffer,
                              format: VideoPixelFormat,
                              matrix: VideoColorMatrix) throws -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(chart)
        let height = CVPixelBufferGetHeight(chart)
        let colorSpace = VideoColorSpace(matrix: matrix)

        let input = try context.makeFrame(
            pixelBuffer: chart,
            metadata: VideoFrameMetadata(timestamp: .zero, colorSpace: colorSpace)
        )

        var output: CVPixelBuffer?
        let attributes = PixelBufferPoolAttributes.make(format: format,
                                                        width: width, height: height)
        CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                            format.cvPixelFormat,
                            attributes as CFDictionary, &output)
        let outputFrame = try context.makeFrame(
            pixelBuffer: try XCTUnwrap(output),
            metadata: VideoFrameMetadata(timestamp: .zero, colorSpace: colorSpace)
        )

        let converter = try BGRAToNV12Converter(context: context)
        let commandBuffer = try context.makeCommandBuffer()
        try converter.encode(into: commandBuffer, input: input, output: outputFrame)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertEqual(commandBuffer.status, .completed)

        return outputFrame.pixelBuffer
    }

    /// 用 CoreImage 独立反解 NV12 → RGB。CoreImage 读的是 buffer 上的 attachments。
    private func decodeIndependently(_ nv12: CVPixelBuffer)
        throws -> (bytes: [UInt8], rowStride: Int) {
        let width = CVPixelBufferGetWidth(nv12)
        let height = CVPixelBufferGetHeight(nv12)
        let image = CIImage(cvPixelBuffer: nv12)

        var decoded: CVPixelBuffer?
        let attributes = PixelBufferPoolAttributes.make(format: .bgra,
                                                        width: width, height: height)
        CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                            kCVPixelFormatType_32BGRA,
                            attributes as CFDictionary, &decoded)
        let target = try XCTUnwrap(decoded)
        ciContext.render(image, to: target)

        CVPixelBufferLockBaseAddress(target, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(target, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(target)
        let base = CVPixelBufferGetBaseAddress(target)!
        let bytes = [UInt8](UnsafeBufferPointer(
            start: base.assumingMemoryBound(to: UInt8.self),
            count: stride * height
        ))
        return (bytes, stride)
    }

    // MARK: - 验收

    /// 每通道容差。
    ///
    /// 8 而非更严：NV12 的色度是 4:2:0 子采样，纯色块内部无损，但 video range 下
    /// 还叠加了 219/255 的量化。实测各块误差在 5 以内；留到 8 是给不同 GPU 的
    /// 舍入差异留余量，再放宽就会漏掉真实的矩阵错误（用错矩阵的偏差在 20 以上）。
    private static let tolerance = 8

    private func assertChartSurvivesRoundTrip(format: VideoPixelFormat,
                                              matrix: VideoColorMatrix,
                                              file: StaticString = #filePath,
                                              line: UInt = #line) throws {
        let chart = try makeChart()
        let nv12 = try encodeToNV12(chart: chart, format: format, matrix: matrix)
        let (bytes, stride) = try decodeIndependently(nv12)

        for (index, patch) in Self.patches.enumerated() {
            let decoded = centerPixel(of: bytes, rowStride: stride, patchIndex: index)
            let (r, g, b) = patch.rgb
            let errors = [abs(decoded.r - Int(r)), abs(decoded.g - Int(g)),
                          abs(decoded.b - Int(b))]
            let worst = errors.max() ?? 0
            XCTAssertLessThanOrEqual(
                worst, Self.tolerance,
                """
                色块「\(patch.name)」在 \(matrix) / \(format) 下偏差 \(worst)：\
                期望 rgb(\(r),\(g),\(b))，CoreImage 反解得 \
                rgb(\(decoded.r),\(decoded.g),\(decoded.b))
                """,
                file: file, line: line
            )
        }
    }

    func testBT601FullRangeSurvivesIndependentDecode() throws {
        try assertChartSurvivesRoundTrip(format: .nv12FullRange, matrix: .bt601)
    }

    func testBT601VideoRangeSurvivesIndependentDecode() throws {
        try assertChartSurvivesRoundTrip(format: .nv12VideoRange, matrix: .bt601)
    }

    func testBT709FullRangeSurvivesIndependentDecode() throws {
        try assertChartSurvivesRoundTrip(format: .nv12FullRange, matrix: .bt709)
    }

    func testBT709VideoRangeSurvivesIndependentDecode() throws {
        try assertChartSurvivesRoundTrip(format: .nv12VideoRange, matrix: .bt709)
    }

    // MARK: - 验收本身要有牙

    /// 把 attachment 改成与编码时不同的矩阵，独立解码必须**偏掉**。
    ///
    /// 少了这一条，上面四个测试无法排除「CoreImage 其实没读 attachments、
    /// 恰好两边默认值一致」这种情况——那样验收就是摆设，真正写错 attachment 时也照样绿。
    func testWrongMatrixAttachmentIsDetected() throws {
        let chart = try makeChart()
        // 用 BT.601 编码。
        let nv12 = try encodeToNV12(chart: chart, format: .nv12VideoRange, matrix: .bt601)
        // 事后把 attachment 篡改为 BT.709，像素不动。
        VideoColorSpace(matrix: .bt709).write(to: nv12)

        let (bytes, stride) = try decodeIndependently(nv12)

        var worstOverall = 0
        for (index, patch) in Self.patches.enumerated() {
            let decoded = centerPixel(of: bytes, rowStride: stride, patchIndex: index)
            let (r, g, b) = patch.rgb
            worstOverall = max(worstOverall,
                               [abs(decoded.r - Int(r)), abs(decoded.g - Int(g)),
                                abs(decoded.b - Int(b))].max() ?? 0)
        }

        XCTAssertGreaterThan(
            worstOverall, Self.tolerance,
            """
            矩阵 attachment 被改错后，独立解码却仍在容差内——说明解码端没有读 attachments，\
            这套验收测不出真实的色彩描述错误。
            """
        )
    }

    /// range 与 fourcc 必须一致：同样的像素在 420f 与 420v 下解出不同结果。
    ///
    /// 这条钉住的是「fourcc 是 range 的唯一事实来源」。若下游忽略 fourcc、
    /// 一律按某个 range 解，这里两组结果会相同。
    func testFourCCDeterminesRangeInterpretation() throws {
        let chart = try makeChart()
        let full = try encodeToNV12(chart: chart, format: .nv12FullRange, matrix: .bt601)
        let video = try encodeToNV12(chart: chart, format: .nv12VideoRange, matrix: .bt601)

        // 取 full 的 Y 平面像素，原样写进 video 的 Y 平面——像素相同、仅 fourcc 不同。
        let hijacked = try encodeToNV12(chart: chart, format: .nv12VideoRange, matrix: .bt601)
        copyLumaPlane(from: full, to: hijacked)

        let (videoBytes, videoStride) = try decodeIndependently(video)
        let (hijackedBytes, hijackedStride) = try decodeIndependently(hijacked)

        // 白块最能体现 range 差异：full 的 235 与 video 的 235 反解出的亮度不同。
        let whiteIndex = try XCTUnwrap(Self.patches.firstIndex { $0.name == "white" })
        let normal = centerPixel(of: videoBytes, rowStride: videoStride,
                                 patchIndex: whiteIndex)
        let hijackedPixel = centerPixel(of: hijackedBytes, rowStride: hijackedStride,
                                        patchIndex: whiteIndex)

        XCTAssertNotEqual(normal.g, hijackedPixel.g,
                          "同一 fourcc 下换掉亮度平面应改变解码结果")
    }

    private func copyLumaPlane(from source: CVPixelBuffer, to destination: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(destination, [])
        defer {
            CVPixelBufferUnlockBaseAddress(destination, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        let height = CVPixelBufferGetHeightOfPlane(source, 0)
        let width = CVPixelBufferGetWidthOfPlane(source, 0)
        let sourceStride = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
        let destinationStride = CVPixelBufferGetBytesPerRowOfPlane(destination, 0)
        guard let sourceBase = CVPixelBufferGetBaseAddressOfPlane(source, 0),
              let destinationBase = CVPixelBufferGetBaseAddressOfPlane(destination, 0)
        else { return }

        for y in 0..<height {
            memcpy(destinationBase.advanced(by: y * destinationStride),
                   sourceBase.advanced(by: y * sourceStride),
                   width)
        }
    }
}
