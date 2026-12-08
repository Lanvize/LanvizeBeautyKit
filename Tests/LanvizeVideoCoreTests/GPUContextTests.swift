import CoreMedia
import CoreVideo
import Metal
import XCTest

@testable import LanvizeVideoCore

final class GPUContextTests: XCTestCase {

    private var device: MTLDevice!

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("当前环境无可用 MTLDevice")
        }
        self.device = device
        PipelineDiagnostics.shared.resetCounters()
    }

    override func tearDown() {
        device = nil
        super.tearDown()
    }

    // MARK: - 3.1 三种初始化形态

    func testInitWithoutInjectionCreatesOwnedQueue() throws {
        let context = try GPUContext()
        XCTAssertEqual(context.queueOwnership, .owned)
    }

    func testInitWithDeviceOnlyCreatesOwnedQueueOnThatDevice() throws {
        let context = try GPUContext(device: device)
        XCTAssertEqual(context.queueOwnership, .owned)
        XCTAssertTrue(context.device === device, "应复用注入的 device，而非另建一个")
    }

    func testInitWithInjectedExclusiveQueue() throws {
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let context = try GPUContext(device: device, commandQueue: queue, isExclusive: true)
        XCTAssertEqual(context.queueOwnership, .injectedExclusive)
    }

    func testInitWithInjectedSharedQueue() throws {
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let context = try GPUContext(device: device, commandQueue: queue, isExclusive: false)
        XCTAssertEqual(context.queueOwnership, .injectedShared)
    }

    // MARK: - 3.2 / 3.4 顺序保证的边界

    /// 自建与「注入且独占」在顺序保证上必须完全等价，差别只在于谁负责释放。
    func testOwnedAndInjectedExclusiveGiveIdenticalOrderingGuarantees() throws {
        let owned = try GPUContext(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let injected = try GPUContext(device: device, commandQueue: queue, isExclusive: true)

        XCTAssertTrue(owned.guaranteesStageOrdering)
        XCTAssertTrue(injected.guaranteesStageOrdering)
        XCTAssertEqual(owned.guaranteesStageOrdering, injected.guaranteesStageOrdering)
    }

    /// 共享 queue 下引擎只保证自己 encode 的相对顺序，契约必须如实反映。
    func testSharedQueueDoesNotGuaranteeStageOrdering() throws {
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let context = try GPUContext(device: device, commandQueue: queue, isExclusive: false)
        XCTAssertFalse(context.guaranteesStageOrdering)
    }

    // MARK: - 3.3 单一 queue 约束

    /// 命令缓冲只能经 `makeCommandBuffer()` 取得——queue 不公开，
    /// 因此不存在「某个阶段偷偷用了别的 queue」的可能。
    func testCommandBuffersComeFromTheContext() throws {
        let context = try GPUContext(device: device)
        let first = try context.makeCommandBuffer()
        let second = try context.makeCommandBuffer()

        XCTAssertTrue(first.commandQueue === second.commandQueue,
                      "同一上下文产出的命令缓冲必须来自同一个 queue")
        first.commit()
        second.commit()
        second.waitUntilCompleted()
        XCTAssertNil(first.error)
        XCTAssertNil(second.error)
    }

    // MARK: - 3.5 独占声明的核查打点

    /// 声明独占且确实独占时，不应产生误报。
    func testExclusiveClaimOnQuietQueueDoesNotReportSuspicion() throws {
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let context = try GPUContext(device: device, commandQueue: queue, isExclusive: true)

        let commandBuffer = try context.makeCommandBuffer()
        let completed = expectation(description: "命令缓冲完成")
        commandBuffer.addCompletedHandler { _ in completed.fulfill() }
        commandBuffer.commit()
        wait(for: [completed], timeout: 10)

        // 完成回调的执行顺序不保证，给核查回调留出时间。
        let settled = expectation(description: "核查回调落定")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { settled.fulfill() }
        wait(for: [settled], timeout: 5)

        XCTAssertEqual(PipelineDiagnostics.shared.suspectedSharedQueueCount, 0)
    }

    /// 共享 queue 不做核查——宿主已如实声明，再打点只是噪音。
    func testSharedQueueIsNotAudited() throws {
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let context = try GPUContext(device: device, commandQueue: queue, isExclusive: false)

        let commandBuffer = try context.makeCommandBuffer()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        XCTAssertEqual(PipelineDiagnostics.shared.suspectedSharedQueueCount, 0)
    }

    // MARK: - 帧工厂

    func testContextIsTheEntryPointForFrames() throws {
        let context = try GPUContext(device: device)
        let buffer = try PixelBufferFactory.makeZeroCopy(format: .nv12VideoRange)

        let frame = try context.makeFrame(pixelBuffer: buffer,
                                          timestamp: CMTime(value: 3, timescale: 30),
                                          rotation: .rotation270,
                                          isMirrored: true)

        XCTAssertEqual(frame.format, .nv12VideoRange)
        XCTAssertEqual(frame.metadata.rotation, .rotation270)
        XCTAssertTrue(frame.metadata.isMirrored)
        XCTAssertEqual(try frame.planeTextures().count, 2)
    }

    func testContextRejectsNonIOSurfaceBackedBuffers() throws {
        let context = try GPUContext(device: device)
        let buffer = try PixelBufferFactory.makeMallocBacked(format: .bgra)

        XCTAssertThrowsError(
            try context.makeFrame(pixelBuffer: buffer,
                                  timestamp: .zero)
        ) { error in
            guard case VideoFrameError.notIOSurfaceBacked = error else {
                return XCTFail("期望 notIOSurfaceBacked，实际 \(error)")
            }
        }
    }

    func testPoolFromContextYieldsUsableFrames() throws {
        let context = try GPUContext(device: device)
        let pool = try context.makePool(format: .bgra,
                                        width: 128,
                                        height: 96,
                                        minimumBufferCount: 3)

        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer),
                       kCVReturnSuccess)
        let frame = try context.makeFrame(pixelBuffer: try XCTUnwrap(buffer), timestamp: .zero)
        XCTAssertNoThrow(try frame.validateAllPlaneBindings())
    }

    // MARK: - 3.6 销毁

    /// 销毁只放掉派生资源；注入的 device 与 queue 归宿主所有，必须仍然可用。
    func testInvalidateLeavesInjectedResourcesUsable() throws {
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let context = try GPUContext(device: device, commandQueue: queue, isExclusive: true)

        context.invalidate()
        context.invalidate()  // 幂等

        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertNil(commandBuffer.error)
    }

    /// 上下文释放后，此前取出的纹理视图仍应有效——PlaneTexture 自己锚住了绑定。
    func testPlaneTextureSurvivesContextRelease() throws {
        var context: GPUContext? = try GPUContext(device: device)
        let buffer = try PixelBufferFactory.makeZeroCopy(format: .bgra)
        let plane = try XCTUnwrap(context).makeFrame(pixelBuffer: buffer,
                                                    timestamp: .zero).planeTexture(at: 0)
        context = nil

        XCTAssertEqual(plane.width, 64)
        XCTAssertEqual(plane.pixelFormat, .bgra8Unorm)
    }
}
