import CoreMedia
import CoreVideo
import Metal
import XCTest

@testable import LanvizeVideoCore

final class FrameProcessorTests: XCTestCase {

    private var context: GPUContext!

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

    private func makeFramePair(format: VideoPixelFormat,
                               width: Int = 64,
                               height: Int = 48)
        throws -> (input: VideoFrame, output: VideoFrame,
                   inputBuffer: CVPixelBuffer, outputBuffer: CVPixelBuffer) {
        let pool = try context.makePool(format: format,
                                        width: width,
                                        height: height,
                                        minimumBufferCount: 4)
        let inputBuffer = try PixelBufferFactory.dequeue(from: pool)
        let outputBuffer = try PixelBufferFactory.dequeue(from: pool)
        return (try context.makeFrame(pixelBuffer: inputBuffer, timestamp: .zero),
                try context.makeFrame(pixelBuffer: outputBuffer, timestamp: .zero),
                inputBuffer,
                outputBuffer)
    }

    // MARK: - 4.7 仅处理不渲染

    /// 一帧处理必须能在没有视图、没有窗口、不碰主线程的情况下走完。
    /// 这是「Kit 交付出去后别人只要处理不要渲染」这一诉求的可证伪版本。
    func testProcessesAFrameHeadlessOffTheMainThread() throws {
        let finished = expectation(description: "无头处理完成")

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { finished.fulfill() }
            do {
                XCTAssertFalse(Thread.isMainThread, "处理不得依赖主线程")

                let pair = try makeFramePair(format: .bgra)
                PixelBufferInspector.fillWithPattern(pair.inputBuffer, seed: 17)
                PixelBufferInspector.fill(pair.outputBuffer, withByte: 0)

                let commandBuffer = try context.makeCommandBuffer()
                try MetalCopyProcessor().encode(into: commandBuffer,
                                                input: pair.input,
                                                output: pair.output)
                commandBuffer.commit()
                commandBuffer.waitUntilCompleted()

                XCTAssertNil(commandBuffer.error)
                XCTAssertEqual(PixelBufferInspector.planeBytes(pair.outputBuffer, plane: 0),
                               PixelBufferInspector.planeBytes(pair.inputBuffer, plane: 0),
                               "GPU 应把像素原样搬到输出帧")
            } catch {
                XCTFail("无头处理失败：\(error)")
            }
        }

        wait(for: [finished], timeout: 30)
    }

    /// 多平面格式的每个平面都要搬到，漏搬色度平面的表现是画面变灰而非报错。
    func testCopiesEveryPlaneOfNV12() throws {
        let pair = try makeFramePair(format: .nv12VideoRange)
        PixelBufferInspector.fillWithPattern(pair.inputBuffer, seed: 5)
        PixelBufferInspector.fill(pair.outputBuffer, withByte: 0)

        let commandBuffer = try context.makeCommandBuffer()
        try MetalCopyProcessor().encode(into: commandBuffer,
                                        input: pair.input,
                                        output: pair.output)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        XCTAssertNil(commandBuffer.error)
        for plane in 0..<2 {
            XCTAssertEqual(PixelBufferInspector.planeBytes(pair.outputBuffer, plane: plane),
                           PixelBufferInspector.planeBytes(pair.inputBuffer, plane: plane),
                           "平面 \(plane) 未被正确搬运")
        }
    }

    /// 多个处理器串进同一个命令缓冲，一次提交。
    func testMultipleProcessorsShareOneCommandBuffer() throws {
        let pool = try context.makePool(format: .bgra,
                                        width: 64,
                                        height: 48,
                                        minimumBufferCount: 6)
        let source = try PixelBufferFactory.dequeue(from: pool)
        let middle = try PixelBufferFactory.dequeue(from: pool)
        let destination = try PixelBufferFactory.dequeue(from: pool)

        PixelBufferInspector.fillWithPattern(source, seed: 42)
        PixelBufferInspector.fill(middle, withByte: 0)
        PixelBufferInspector.fill(destination, withByte: 0)

        let commandBuffer = try context.makeCommandBuffer()
        let processor = MetalCopyProcessor()
        try processor.encode(into: commandBuffer,
                             input: try context.makeFrame(pixelBuffer: source, timestamp: .zero),
                             output: try context.makeFrame(pixelBuffer: middle, timestamp: .zero))
        try processor.encode(into: commandBuffer,
                             input: try context.makeFrame(pixelBuffer: middle, timestamp: .zero),
                             output: try context.makeFrame(pixelBuffer: destination,
                                                           timestamp: .zero))
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        XCTAssertNil(commandBuffer.error)
        XCTAssertEqual(PixelBufferInspector.planeBytes(destination, plane: 0),
                       PixelBufferInspector.planeBytes(source, plane: 0),
                       "同一命令缓冲内的两级串联应保序")
    }

    // MARK: - 前置校验

    /// 输入输出同一块 IOSurface 时必须拒绝：就地采样会读到已被覆写的像素，
    /// 结果依赖 GPU 的执行切分，表现为偶发局部花屏，极难复现。
    func testAliasedInputAndOutputIsRejected() throws {
        let pool = try context.makePool(format: .bgra,
                                        width: 64,
                                        height: 48,
                                        minimumBufferCount: 2)
        let buffer = try PixelBufferFactory.dequeue(from: pool)
        let frame = try context.makeFrame(pixelBuffer: buffer, timestamp: .zero)
        let alias = try context.makeFrame(pixelBuffer: buffer, timestamp: .zero)

        let commandBuffer = try context.makeCommandBuffer()
        XCTAssertThrowsError(
            try MetalCopyProcessor().encode(into: commandBuffer, input: frame, output: alias)
        ) { error in
            guard case FrameProcessorError.aliasedInputAndOutput = error else {
                return XCTFail("期望 aliasedInputAndOutput，实际 \(error)")
            }
        }
        commandBuffer.commit()
    }

    func testFormatMismatchIsRejected() throws {
        let bgra = try makeFramePair(format: .bgra)
        let nv12 = try makeFramePair(format: .nv12VideoRange)

        let commandBuffer = try context.makeCommandBuffer()
        XCTAssertThrowsError(
            try MetalCopyProcessor().encode(into: commandBuffer,
                                            input: bgra.input,
                                            output: nv12.output)
        ) { error in
            guard case FrameProcessorError.formatMismatch = error else {
                return XCTFail("期望 formatMismatch，实际 \(error)")
            }
        }
        commandBuffer.commit()
    }

    func testDimensionMismatchIsRejected() throws {
        let small = try makeFramePair(format: .bgra, width: 64, height: 48)
        let large = try makeFramePair(format: .bgra, width: 128, height: 96)

        let commandBuffer = try context.makeCommandBuffer()
        XCTAssertThrowsError(
            try MetalCopyProcessor().encode(into: commandBuffer,
                                            input: small.input,
                                            output: large.output)
        ) { error in
            guard case FrameProcessorError.dimensionMismatch = error else {
                return XCTFail("期望 dimensionMismatch，实际 \(error)")
            }
        }
        commandBuffer.commit()
    }

    // MARK: - 4.6 后端选择开关

    func testRegistryResolvesRegisteredBackend() throws {
        let registry = FrameProcessorRegistry()
        registry.register(StubFactory(backend: .metal))

        XCTAssertEqual(registry.availableBackends, [.metal])
        XCTAssertNoThrow(try registry.makeProcessor(backend: .metal, context: context))
    }

    /// 缺席的后端必须显式失败。静默兜底到另一个后端会让视觉 A/B 的结论失去意义。
    func testRegistryDoesNotFallBackToAnotherBackend() throws {
        let registry = FrameProcessorRegistry()
        registry.register(StubFactory(backend: .metal))

        XCTAssertThrowsError(try registry.makeProcessor(backend: .openGL, context: context)) {
            error in
            guard case ProcessingBackendError.backendUnavailable(let backend, let registered)
                = error
            else {
                return XCTFail("期望 backendUnavailable，实际 \(error)")
            }
            XCTAssertEqual(backend, .openGL)
            XCTAssertEqual(registered, [.metal])
        }
    }

    func testSelectedBackendIsSwitchableAtRuntime() throws {
        let registry = FrameProcessorRegistry()
        registry.register(StubFactory(backend: .metal))
        registry.register(StubFactory(backend: .openGL))

        registry.selectedBackend = .openGL
        XCTAssertEqual(registry.selectedBackend, .openGL)
        XCTAssertNoThrow(try registry.makeProcessor(context: context))

        registry.selectedBackend = .metal
        XCTAssertEqual(registry.selectedBackend, .metal)
        XCTAssertNoThrow(try registry.makeProcessor(context: context))
    }

    /// 视觉 diff 需要同时持有两个后端的处理器。
    func testBothBackendsCanBeInstantiatedSimultaneously() throws {
        let registry = FrameProcessorRegistry()
        registry.register(StubFactory(backend: .metal))
        registry.register(StubFactory(backend: .openGL))

        let metal = try registry.makeProcessor(backend: .metal, context: context)
        let openGL = try registry.makeProcessor(backend: .openGL, context: context)
        XCTAssertFalse(metal === openGL)
        XCTAssertEqual(registry.availableBackends, [.metal, .openGL])
    }
}

private final class StubFactory: FrameProcessorFactory {
    let backend: ProcessingBackend

    init(backend: ProcessingBackend) {
        self.backend = backend
    }

    func makeProcessor(context: GPUContext) throws -> FrameProcessor {
        MetalCopyProcessor()
    }
}
