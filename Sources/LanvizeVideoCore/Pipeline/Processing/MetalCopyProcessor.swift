import Metal

/// 逐平面把输入拷贝到输出的处理器。
///
/// 它不是美颜后端，而是三件事的载体：契约的参考实现、视觉 diff 的恒等基准
/// （任何后端在效果全关时都应与它逐像素一致）、以及出入口零拷贝的验证对象
/// ——若这条路径需要任何 CPU 参与，说明帧抽象没做对。
public final class MetalCopyProcessor: FrameProcessor {

    public init() {}

    public func encode(into commandBuffer: MTLCommandBuffer,
                       input: VideoFrame,
                       output: VideoFrame) throws {
        try validateInPlaceSafety(input: input, output: output)

        guard let blit = commandBuffer.makeBlitCommandEncoder() else {
            throw FrameProcessorError.encoderCreationFailed
        }
        defer { blit.endEncoding() }

        for planeIndex in 0..<input.format.planeCount {
            let source = try input.planeTexture(at: planeIndex)
            let destination = try output.planeTexture(at: planeIndex)
            blit.copy(from: source.texture, to: destination.texture)
        }
    }
}
