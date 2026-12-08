import CoreMedia
import CoreVideo
import Metal
import XCTest

@testable import LanvizeVideoCore

final class VideoFrameTests: XCTestCase {

    private var binder: MetalTextureBinder!

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("当前环境无可用 MTLDevice")
        }
        binder = try MetalTextureBinder(device: device)
    }

    override func tearDown() {
        binder = nil
        super.tearDown()
    }

    private func makeFrame(_ pixelBuffer: CVPixelBuffer) throws -> VideoFrame {
        try VideoFrame(camera: pixelBuffer,
                       timestamp: CMTime(value: 1, timescale: 30),
                       binder: binder)
    }

    // MARK: - 2.2 IOSurface 断言

    func testMallocBackedBufferIsRejected() throws {
        let buffer = try PixelBufferFactory.makeMallocBacked(format: .bgra)
        XCTAssertNil(CVPixelBufferGetIOSurface(buffer),
                     "前置条件：不带 IOSurface 属性的缓冲不应有 surface")

        XCTAssertThrowsError(try makeFrame(buffer)) { error in
            guard case VideoFrameError.notIOSurfaceBacked = error else {
                return XCTFail("期望 notIOSurfaceBacked，实际 \(error)")
            }
        }
    }

    func testZeroCopyBufferIsAccepted() throws {
        let buffer = try PixelBufferFactory.makeZeroCopy(format: .bgra)
        let frame = try makeFrame(buffer)

        XCTAssertEqual(frame.format, .bgra)
        XCTAssertEqual(frame.width, 64)
        XCTAssertEqual(frame.height, 48)
        XCTAssertNotEqual(frame.surfaceID, 0)
    }

    func testUnsupportedPixelFormatIsRejected() {
        // 24RGB 不在支持列表内，构造前就应被格式映射拒绝。
        XCTAssertNil(VideoPixelFormat(cvPixelFormat: kCVPixelFormatType_24RGB))
    }

    /// 两个 `VideoFrame` 包裹同一缓冲时，surface 身份必须一致——池管理依赖这一点做归属判断。
    func testSurfaceIdentityIsStableAcrossFrames() throws {
        let buffer = try PixelBufferFactory.makeZeroCopy(format: .nv12VideoRange)
        let first = try makeFrame(buffer)
        let second = try makeFrame(buffer)
        XCTAssertEqual(first.surfaceID, second.surfaceID)
    }

    // MARK: - 2.3 池属性断言

    func testCanonicalPoolAttributesPassValidation() throws {
        let attributes = PixelBufferPoolAttributes.make(format: .nv12VideoRange,
                                                        width: 1280,
                                                        height: 720)
        XCTAssertNoThrow(try PixelBufferPoolAttributes.validate(attributes))
    }

    func testPoolAttributesMissingIOSurfaceAreRejected() {
        let attributes: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        XCTAssertThrowsError(try PixelBufferPoolAttributes.validate(attributes)) { error in
            guard case VideoFrameError.poolAttributesMissingIOSurface = error else {
                return XCTFail("期望 poolAttributesMissingIOSurface，实际 \(error)")
            }
        }
    }

    func testPoolAttributesMissingMetalCompatibilityAreRejected() {
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        XCTAssertThrowsError(try PixelBufferPoolAttributes.validate(attributes)) { error in
            guard case VideoFrameError.poolAttributesMetalIncompatible = error else {
                return XCTFail("期望 poolAttributesMetalIncompatible，实际 \(error)")
            }
        }
    }

    /// 这是历史上真实出现过的配置：声明了 IOSurface 又把 Metal 兼容显式设为 false。
    func testContradictoryPoolAttributesAreRejected() {
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: false,
        ]
        XCTAssertThrowsError(try PixelBufferPoolAttributes.validate(attributes)) { error in
            guard case VideoFrameError.poolAttributesContradictory = error else {
                return XCTFail("期望 poolAttributesContradictory，实际 \(error)")
            }
        }
    }

    func testPoolFromCanonicalAttributesYieldsIOSurfaceBackedBuffers() throws {
        let pool = try PixelBufferPoolAttributes.makePool(format: .nv12VideoRange,
                                                          width: 128,
                                                          height: 96,
                                                          minimumBufferCount: 3)
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let unwrapped = try XCTUnwrap(buffer)
        XCTAssertNotNil(CVPixelBufferGetIOSurface(unwrapped))
        XCTAssertNoThrow(try makeFrame(unwrapped).validateAllPlaneBindings())
    }

    // MARK: - 2.4 惰性多平面纹理视图

    func testBGRAExposesSinglePlane() throws {
        let frame = try makeFrame(try PixelBufferFactory.makeZeroCopy(format: .bgra))
        let textures = try frame.planeTextures()

        XCTAssertEqual(textures.count, 1)
        XCTAssertEqual(textures[0].pixelFormat, .bgra8Unorm)
        XCTAssertEqual(textures[0].width, 64)
        XCTAssertEqual(textures[0].height, 48)
    }

    func testNV12ExposesLumaAndChromaPlanes() throws {
        let frame = try makeFrame(try PixelBufferFactory.makeZeroCopy(format: .nv12VideoRange))
        let textures = try frame.planeTextures()

        XCTAssertEqual(textures.count, 2)
        XCTAssertEqual(textures[0].pixelFormat, .r8Unorm)
        XCTAssertEqual(textures[0].width, 64)
        XCTAssertEqual(textures[0].height, 48)
        XCTAssertEqual(textures[1].pixelFormat, .rg8Unorm)
        XCTAssertEqual(textures[1].width, 32, "色度平面应为亮度的一半")
        XCTAssertEqual(textures[1].height, 24)
    }

    /// 惰性缓存必须命中：同一平面重复取应返回同一个 MTLTexture 对象，而非每帧重新绑定。
    func testPlaneTextureIsCachedPerPlane() throws {
        let frame = try makeFrame(try PixelBufferFactory.makeZeroCopy(format: .nv12VideoRange))

        let firstLuma = try frame.planeTexture(at: 0).texture
        let secondLuma = try frame.planeTexture(at: 0).texture
        XCTAssertTrue(firstLuma === secondLuma)

        let chroma = try frame.planeTexture(at: 1).texture
        XCTAssertFalse(firstLuma === chroma, "不同平面不得共用纹理")
    }

    func testPlaneIndexOutOfRangeIsRejected() throws {
        let frame = try makeFrame(try PixelBufferFactory.makeZeroCopy(format: .bgra))
        XCTAssertThrowsError(try frame.planeTexture(at: 1)) { error in
            guard case VideoFrameError.planeIndexOutOfRange(let requested, let count) = error else {
                return XCTFail("期望 planeIndexOutOfRange，实际 \(error)")
            }
            XCTAssertEqual(requested, 1)
            XCTAssertEqual(count, 1)
        }
    }

    // MARK: - 2.5 纹理视图不得脱离绑定单独存在

    func testPlaneTextureOutlivesItsFrame() throws {
        var frame: VideoFrame? = try makeFrame(
            try PixelBufferFactory.makeZeroCopy(format: .bgra)
        )
        let plane = try XCTUnwrap(frame).planeTexture(at: 0)
        frame = nil

        // PlaneTexture 持有 CVMetalTexture，绑定在帧释放后依然成立。
        XCTAssertEqual(plane.width, 64)
        XCTAssertEqual(plane.pixelFormat, .bgra8Unorm)
    }

    // MARK: - 2.6 归还路径刷新纹理缓存

    /// 归还必须放掉帧自己持有的纹理引用——只要还有 `CVMetalTexture` 钉着 IOSurface，
    /// 池就认为该缓冲在用，被迫新分配，内存单调上涨。
    ///
    /// 这里不断言重新绑定会得到新的对象身份：CoreVideo 完全可以复用同一个 `MTLTexture`，
    /// 那是实现细节，不是契约。
    func testReleasingBindingsDropsFrameHeldReferences() throws {
        let frame = try makeFrame(try PixelBufferFactory.makeZeroCopy(format: .nv12VideoRange))
        _ = try frame.planeTextures()
        XCTAssertEqual(frame.boundPlaneCount, 2)

        frame.releaseTextureBindings()
        XCTAssertEqual(frame.boundPlaneCount, 0)

        // 归还后仍可重新绑定，归还不是终态。
        let rebound = try frame.planeTextures()
        XCTAssertEqual(rebound.count, 2)
        XCTAssertEqual(frame.boundPlaneCount, 2)
        XCTAssertEqual(rebound[1].width, 32)
    }

    /// 惰性语义：没取过纹理的帧不应持有任何绑定。
    func testFrameHoldsNoBindingsUntilTextureRequested() throws {
        let frame = try makeFrame(try PixelBufferFactory.makeZeroCopy(format: .nv12VideoRange))
        XCTAssertEqual(frame.boundPlaneCount, 0)

        _ = try frame.planeTexture(at: 1)
        XCTAssertEqual(frame.boundPlaneCount, 1, "只应绑定被请求的那个平面")
    }

    // MARK: - 2.10 元数据透传

    func testMetadataSurvivesFrameConstruction() throws {
        let buffer = try PixelBufferFactory.makeZeroCopy(format: .nv12VideoRange)
        let timestamp = CMTime(value: 7, timescale: 30)
        let frame = try VideoFrame(camera: buffer,
                                   timestamp: timestamp,
                                   rotation: .rotation90,
                                   isMirrored: true,
                                   binder: binder)

        XCTAssertEqual(frame.metadata.timestamp, timestamp)
        XCTAssertEqual(frame.metadata.rotation, .rotation90)
        XCTAssertTrue(frame.metadata.isMirrored)
        XCTAssertTrue(frame.metadata.rotation.swapsDimensions)
    }

    func testColorRangeIsDerivedFromFourCC() {
        XCTAssertEqual(VideoPixelFormat.nv12VideoRange.colorRange, .video)
        XCTAssertEqual(VideoPixelFormat.nv12FullRange.colorRange, .full)
        XCTAssertEqual(VideoPixelFormat.bgra.colorRange, .full)
    }
}
