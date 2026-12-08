import CoreMedia
import CoreVideo
import Metal
import XCTest
import simd
@testable import LanvizeVideoCore

final class MetalPreviewRendererTests: XCTestCase {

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

    // MARK: - 几何推导

    private func parameters(frame: (Int, Int),
                            target: (Int, Int),
                            rotation: VideoRotation = .rotation0,
                            isMirrored: Bool = false,
                            fillMode: PreviewFillMode) -> PreviewParameters {
        MetalPreviewRenderer.makeParameters(frameWidth: frame.0,
                                           frameHeight: frame.1,
                                           targetWidth: target.0,
                                           targetHeight: target.1,
                                           rotation: rotation,
                                           isMirrored: isMirrored,
                                           fillMode: fillMode)
    }

    func testMatchingAspectNeedsNoScaling() {
        let fill = parameters(frame: (1280, 720), target: (640, 360), fillMode: .aspectFill)
        let fit = parameters(frame: (1280, 720), target: (640, 360), fillMode: .aspectFit)

        XCTAssertEqual(fill.sampleScale.x, 1, accuracy: 1e-5)
        XCTAssertEqual(fill.sampleScale.y, 1, accuracy: 1e-5)
        XCTAssertEqual(fit.sampleScale.x, 1, accuracy: 1e-5)
        XCTAssertEqual(fit.sampleScale.y, 1, accuracy: 1e-5)
    }

    /// aspectFill 必须**收窄**取样范围（裁切），aspectFit 必须**外扩**（留黑）。
    /// 两者的缩放方向相反，这是最容易写反的一处。
    func testFillCropsAndFitLetterboxesInOppositeDirections() {
        // 视图比帧更宽（16:9 帧放进 2:1 视图）。
        let fill = parameters(frame: (1280, 720), target: (1000, 500), fillMode: .aspectFill)
        let fit = parameters(frame: (1280, 720), target: (1000, 500), fillMode: .aspectFit)

        // 视图更宽 → fill 裁上下（y 收窄），fit 留左右黑边（x 外扩）。
        XCTAssertLessThan(fill.sampleScale.y, 1)
        XCTAssertEqual(fill.sampleScale.x, 1, accuracy: 1e-5)

        XCTAssertGreaterThan(fit.sampleScale.x, 1)
        XCTAssertEqual(fit.sampleScale.y, 1, accuracy: 1e-5)
    }

    func testTallTargetCropsHorizontallyOnFill() {
        // 视图比帧更窄（16:9 帧放进 1:1 视图）。
        let fill = parameters(frame: (1280, 720), target: (500, 500), fillMode: .aspectFill)
        let fit = parameters(frame: (1280, 720), target: (500, 500), fillMode: .aspectFit)

        XCTAssertLessThan(fill.sampleScale.x, 1)
        XCTAssertEqual(fill.sampleScale.y, 1, accuracy: 1e-5)

        XCTAssertGreaterThan(fit.sampleScale.y, 1)
        XCTAssertEqual(fit.sampleScale.x, 1, accuracy: 1e-5)
    }

    /// 旋转 90° 后参与长宽比比较的是交换过的帧尺寸，缩放也须落在交换后的轴上。
    ///
    /// 写错的表现是「竖屏下画面被拉长」——只看画面很难判断是拉长还是本该如此，
    /// 所以这里断言数值。
    func testRotationSwapsAspectComparison() {
        // 1280x720 的帧转 90° 后有效朝向是 720x1280（竖），放进竖的 500x1000 视图。
        let rotated = parameters(frame: (1280, 720), target: (500, 1000),
                                 rotation: .rotation90, fillMode: .aspectFill)
        // 同一帧不旋转放进同一视图，需要大幅裁切；旋转后长宽比接近，几乎不需要裁。
        let unrotated = parameters(frame: (1280, 720), target: (500, 1000),
                                   rotation: .rotation0, fillMode: .aspectFill)

        let rotatedCrop = min(rotated.sampleScale.x, rotated.sampleScale.y)
        let unrotatedCrop = min(unrotated.sampleScale.x, unrotated.sampleScale.y)
        XCTAssertGreaterThan(rotatedCrop, unrotatedCrop,
                             "旋转后长宽比更接近视图，需要的裁切应更少")
    }

    func testRotationMatrixIsOrthonormal() {
        for rotation in [VideoRotation.rotation0, .rotation90, .rotation180, .rotation270] {
            let params = parameters(frame: (640, 640), target: (640, 640),
                                    rotation: rotation, fillMode: .aspectFill)
            let matrix = params.orientation
            let determinant = matrix[0][0] * matrix[1][1] - matrix[0][1] * matrix[1][0]
            // 纯旋转的行列式为 +1；带镜像才是 −1。
            XCTAssertEqual(determinant, 1, accuracy: 1e-5,
                           "\(rotation) 的取样矩阵不应含翻转")
        }
    }

    func testMirrorFlipsDeterminantSign() {
        let plain = parameters(frame: (640, 640), target: (640, 640), fillMode: .aspectFill)
        let mirrored = parameters(frame: (640, 640), target: (640, 640),
                                  isMirrored: true, fillMode: .aspectFill)

        func determinant(_ m: simd_float2x2) -> Float {
            m[0][0] * m[1][1] - m[0][1] * m[1][0]
        }

        XCTAssertEqual(determinant(plain.orientation), 1, accuracy: 1e-5)
        XCTAssertEqual(determinant(mirrored.orientation), -1, accuracy: 1e-5,
                       "镜像必须体现为行列式变号")
    }

    func testZeroSizedTargetDoesNotProduceNaN() {
        let params = parameters(frame: (1280, 720), target: (0, 0), fillMode: .aspectFill)
        XCTAssertFalse(params.sampleScale.x.isNaN)
        XCTAssertFalse(params.sampleScale.y.isNaN)
        XCTAssertEqual(params.sampleScale.x, 1, accuracy: 1e-5)
        XCTAssertEqual(params.sampleScale.y, 1, accuracy: 1e-5)
    }

    // MARK: - 实际渲染

    private func makeFrame(width: Int, height: Int,
                           rotation: VideoRotation = .rotation0,
                           isMirrored: Bool = false,
                           fill: (Int, Int) -> (b: UInt8, g: UInt8, r: UInt8))
        throws -> VideoFrame {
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
        CVPixelBufferUnlockBaseAddress(buffer, [])

        return try context.makeFrame(pixelBuffer: buffer,
                                     timestamp: .zero,
                                     rotation: rotation,
                                     isMirrored: isMirrored)
    }

    private func render(_ frame: VideoFrame,
                        targetWidth: Int, targetHeight: Int,
                        fillMode: PreviewFillMode) throws -> [UInt8] {
        let renderer = try MetalPreviewRenderer(context: context)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: targetWidth, height: targetHeight,
            mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let target = try XCTUnwrap(context.device.makeTexture(descriptor: descriptor))

        let commandBuffer = try context.makeCommandBuffer()
        try renderer.encode(into: commandBuffer, frame: frame,
                            target: target, fillMode: fillMode)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertEqual(commandBuffer.status, .completed)

        var bytes = [UInt8](repeating: 0, count: targetWidth * targetHeight * 4)
        bytes.withUnsafeMutableBytes { raw in
            target.getBytes(raw.baseAddress!,
                            bytesPerRow: targetWidth * 4,
                            from: MTLRegionMake2D(0, 0, targetWidth, targetHeight),
                            mipmapLevel: 0)
        }
        return bytes
    }

    private func pixel(_ bytes: [UInt8], width: Int, x: Int, y: Int)
        -> (b: UInt8, g: UInt8, r: UInt8) {
        let offset = (y * width + x) * 4
        return (bytes[offset], bytes[offset + 1], bytes[offset + 2])
    }

    func testSolidFramePassesThroughUnchanged() throws {
        let frame = try makeFrame(width: 64, height: 64) { _, _ in (b: 30, g: 60, r: 90) }
        let bytes = try render(frame, targetWidth: 64, targetHeight: 64,
                               fillMode: .aspectFill)

        let sample = pixel(bytes, width: 64, x: 32, y: 32)
        XCTAssertEqual(sample.b, 30, accuracy: 2)
        XCTAssertEqual(sample.g, 60, accuracy: 2)
        XCTAssertEqual(sample.r, 90, accuracy: 2)
    }

    /// aspectFit 必须真的产生黑边，而不是把边缘像素拉成条纹。
    func testAspectFitProducesBlackBars() throws {
        // 方形帧放进宽视图 → 左右应为黑边。
        let frame = try makeFrame(width: 64, height: 64) { _, _ in (b: 255, g: 255, r: 255) }
        let bytes = try render(frame, targetWidth: 128, targetHeight: 64,
                               fillMode: .aspectFit)

        let leftEdge = pixel(bytes, width: 128, x: 1, y: 32)
        let center = pixel(bytes, width: 128, x: 64, y: 32)
        let rightEdge = pixel(bytes, width: 128, x: 126, y: 32)

        XCTAssertLessThan(leftEdge.g, 10, "左侧应为黑边")
        XCTAssertLessThan(rightEdge.g, 10, "右侧应为黑边")
        XCTAssertGreaterThan(center.g, 240, "中间应是画面")
    }

    /// aspectFill 不留黑边：同样的输入下整个视图都应有内容。
    func testAspectFillLeavesNoBlackBars() throws {
        let frame = try makeFrame(width: 64, height: 64) { _, _ in (b: 255, g: 255, r: 255) }
        let bytes = try render(frame, targetWidth: 128, targetHeight: 64,
                               fillMode: .aspectFill)

        for x in [1, 64, 126] {
            let sample = pixel(bytes, width: 128, x: x, y: 32)
            XCTAssertGreaterThan(sample.g, 240, "x=\(x) 处不应有黑边")
        }
    }

    /// 镜像必须是水平翻转：左半的标记色应出现在右半。
    func testMirrorFlipsHorizontally() throws {
        let frame = try makeFrame(width: 64, height: 64, isMirrored: true) { x, _ in
            x < 32 ? (b: 0, g: 0, r: 255) : (b: 255, g: 0, r: 0)
        }
        let bytes = try render(frame, targetWidth: 64, targetHeight: 64,
                               fillMode: .aspectFill)

        // 原本在左的红，镜像后应在右。
        XCTAssertGreaterThan(pixel(bytes, width: 64, x: 56, y: 32).r, 200)
        XCTAssertGreaterThan(pixel(bytes, width: 64, x: 8, y: 32).b, 200)
    }

    /// I420 仍然被拒。预览上没有 I420 来源，为它加一路 shader 就是加一条
    /// 无人走、也无人验的路径。
    func testI420FrameIsRejected() throws {
        var buffer: CVPixelBuffer?
        let attributes = PixelBufferPoolAttributes.make(format: .i420FullRange,
                                                        width: 64, height: 64)
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 64,
                            kCVPixelFormatType_420YpCbCr8PlanarFullRange,
                            attributes as CFDictionary, &buffer)
        let frame = try context.makeFrame(pixelBuffer: try XCTUnwrap(buffer),
                                          timestamp: .zero)
        let renderer = try MetalPreviewRenderer(context: context)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
        descriptor.usage = [.renderTarget]
        let target = try XCTUnwrap(context.device.makeTexture(descriptor: descriptor))
        let commandBuffer = try context.makeCommandBuffer()

        XCTAssertThrowsError(
            try renderer.encode(into: commandBuffer, frame: frame,
                                target: target, fillMode: .aspectFill)
        ) { error in
            guard case PreviewRenderError.unsupportedFrameFormat = error else {
                return XCTFail("应抛 unsupportedFrameFormat，实际：\(error)")
            }
        }
    }

    // MARK: - NV12 直显

    /// 造一帧 NV12。`chroma` 给的是 (Cb, Cr)，全帧同值。
    private func makeNV12Frame(width: Int, height: Int,
                               fullRange: Bool,
                               luma: UInt8,
                               chroma: (cb: UInt8, cr: UInt8)) throws -> VideoFrame {
        let format: VideoPixelFormat = fullRange ? .nv12FullRange : .nv12VideoRange
        var buffer: CVPixelBuffer?
        let attributes = PixelBufferPoolAttributes.make(format: format,
                                                        width: width, height: height)
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                         format.cvPixelFormat,
                                         attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw XCTSkip("CVPixelBufferCreate 失败 \(status)")
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        let lumaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for y in 0..<height {
            let row = lumaBase.advanced(by: y * lumaStride)
                .assumingMemoryBound(to: UInt8.self)
            for x in 0..<width { row[x] = luma }
        }
        let chromaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let chromaWidth = CVPixelBufferGetWidthOfPlane(buffer, 1)
        let chromaHeight = CVPixelBufferGetHeightOfPlane(buffer, 1)
        for y in 0..<chromaHeight {
            let row = chromaBase.advanced(by: y * chromaStride)
                .assumingMemoryBound(to: UInt8.self)
            for x in 0..<chromaWidth {
                row[x * 2] = chroma.cb
                row[x * 2 + 1] = chroma.cr
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        return try context.makeFrame(pixelBuffer: buffer, timestamp: .zero)
    }

    /// full range 下 Y=128、色度中点应解出 128 灰。
    ///
    /// 这条用例真正在验的是**预览 shader 与入口归一化 shader 用的是同一份系数**：
    /// 两者现在 `#include` 同一个 `YCbCrToRGB.h`，若哪天有人在预览里另写一份，
    /// 偏差会先出现在灰阶上。
    func testNV12FullRangeNeutralGrayRendersNeutral() throws {
        let frame = try makeNV12Frame(width: 64, height: 64, fullRange: true,
                                      luma: 128, chroma: (cb: 128, cr: 128))
        let bytes = try render(frame, targetWidth: 64, targetHeight: 64,
                               fillMode: .aspectFill)

        let sample = pixel(bytes, width: 64, x: 32, y: 32)
        XCTAssertEqual(sample.b, 128, accuracy: 3)
        XCTAssertEqual(sample.g, 128, accuracy: 3)
        XCTAssertEqual(sample.r, 128, accuracy: 3)
    }

    /// video range 的 Y=16 是黑、Y=235 是白。若 shader 漏掉 scale/bias 反解，
    /// 黑会抬成深灰、白会压成浅灰——这条用例卡的就是那个。
    func testNV12VideoRangeExpandsToFullBlackAndWhite() throws {
        let black = try makeNV12Frame(width: 32, height: 32, fullRange: false,
                                      luma: 16, chroma: (cb: 128, cr: 128))
        let white = try makeNV12Frame(width: 32, height: 32, fullRange: false,
                                      luma: 235, chroma: (cb: 128, cr: 128))

        let blackBytes = try render(black, targetWidth: 32, targetHeight: 32,
                                    fillMode: .aspectFill)
        let whiteBytes = try render(white, targetWidth: 32, targetHeight: 32,
                                    fillMode: .aspectFill)

        XCTAssertLessThan(pixel(blackBytes, width: 32, x: 16, y: 16).g, 4,
                          "video range 的 16 应展开成 0，读到深灰说明没做 bias 反解")
        XCTAssertGreaterThan(pixel(whiteBytes, width: 32, x: 16, y: 16).g, 251,
                             "video range 的 235 应展开成 255")
    }

    /// 色度必须落在正确的通道上：Cr 抬高应变红，Cb 抬高应变蓝。
    /// 两者接错的表现是红蓝互换，是最容易在改平面绑定时引入的错误。
    func testNV12ChromaChannelsMapToCorrectColors() throws {
        let reddish = try makeNV12Frame(width: 32, height: 32, fullRange: true,
                                        luma: 128, chroma: (cb: 128, cr: 220))
        let bluish = try makeNV12Frame(width: 32, height: 32, fullRange: true,
                                       luma: 128, chroma: (cb: 220, cr: 128))

        let red = pixel(try render(reddish, targetWidth: 32, targetHeight: 32,
                                   fillMode: .aspectFill), width: 32, x: 16, y: 16)
        let blue = pixel(try render(bluish, targetWidth: 32, targetHeight: 32,
                                    fillMode: .aspectFill), width: 32, x: 16, y: 16)

        XCTAssertGreaterThan(red.r, red.b, "Cr 抬高应偏红")
        XCTAssertGreaterThan(blue.b, blue.r, "Cb 抬高应偏蓝")
    }

    /// 几何变换与格式无关：NV12 走的是另一个 fragment，但顶点着色器是同一个，
    /// 所以留黑必须一样成立。漏了这条，「NV12 快路下 aspectFit 不留黑」这类
    /// 只在关掉美颜时才出现的缺陷就没人挡。
    func testNV12HonoursAspectFitBlackBars() throws {
        let frame = try makeNV12Frame(width: 64, height: 64, fullRange: true,
                                      luma: 235, chroma: (cb: 128, cr: 128))
        let bytes = try render(frame, targetWidth: 128, targetHeight: 64,
                               fillMode: .aspectFit)

        XCTAssertLessThan(pixel(bytes, width: 128, x: 1, y: 32).g, 10, "左侧应为黑边")
        XCTAssertLessThan(pixel(bytes, width: 128, x: 126, y: 32).g, 10, "右侧应为黑边")
        XCTAssertGreaterThan(pixel(bytes, width: 128, x: 64, y: 32).g, 220, "中间应是画面")
    }

    // MARK: - Sink 契约

    func testPreviewSinkDeclaresSingleHeldFrame() {
        XCTAssertEqual(SinkRequirement.metalPreview.maximumHeldFrames,
                       SinkRequirement.maximumPreviewHeldFrames)
        XCTAssertEqual(SinkRequirement.metalPreview.maximumHeldFrames, 1)
        XCTAssertTrue(SinkRequirement.metalPreview.wantsMetalTexture)
        XCTAssertEqual(SinkRequirement.metalPreview.pixelFormat, .bgra)
    }
}

private func XCTAssertEqual(_ lhs: UInt8, _ rhs: UInt8, accuracy: UInt8,
                            file: StaticString = #filePath, line: UInt = #line) {
    let difference = lhs > rhs ? lhs - rhs : rhs - lhs
    XCTAssertLessThanOrEqual(difference, accuracy,
                             "\(lhs) 与 \(rhs) 相差超过 \(accuracy)",
                             file: file, line: line)
}
