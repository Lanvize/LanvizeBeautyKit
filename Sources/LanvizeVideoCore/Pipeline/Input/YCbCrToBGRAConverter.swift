import CoreVideo
import Metal

/// NV12 / I420 → BGRA。入口归一化的 GPU 实现。
///
/// 与出口的 `BGRAToNV12Converter` 成对：同一套矩阵推导、同一套 scale/bias 定义。
/// 入口过去由宿主的 `CIContext` 承担，那是个黑盒——矩阵与 range 用的是什么无从断言，
/// 而入口的色偏会被整条处理链继承。
public final class YCbCrToBGRAConverter: FrameProcessor {

    private let biPlanarPipeline: MTLComputePipelineState
    private let triPlanarPipeline: MTLComputePipelineState

    public init(context: GPUContext) throws {
        biPlanarPipeline = try MetalLibrary.makeComputePipeline(device: context.device,
                                                               functionName: "nv12ToBGRA")
        triPlanarPipeline = try MetalLibrary.makeComputePipeline(device: context.device,
                                                                functionName: "i420ToBGRA")
    }

    public func encode(into commandBuffer: MTLCommandBuffer,
                       input: VideoFrame,
                       output: VideoFrame) throws {
        guard output.format == .bgra else {
            throw ColorConversionError.unsupportedConversion(from: input.format,
                                                             to: output.format)
        }
        guard input.width == output.width, input.height == output.height else {
            throw FrameProcessorError.dimensionMismatch(
                input: (input.width, input.height),
                output: (output.width, output.height)
            )
        }
        guard input.surfaceID != output.surfaceID else {
            throw FrameProcessorError.aliasedInputAndOutput
        }

        let pipeline: MTLComputePipelineState
        switch input.format {
        case .nv12FullRange, .nv12VideoRange: pipeline = biPlanarPipeline
        case .i420FullRange, .i420VideoRange: pipeline = triPlanarPipeline
        case .bgra:
            // 调用方应走直通路径而非在此浪费一次全帧拷贝。
            throw ColorConversionError.unsupportedConversion(from: .bgra, to: .bgra)
        }

        // range 取自输入格式的 fourcc，与出口同一原则：fourcc 是唯一事实来源。
        var parameters = YCbCrToRGBParameters(matrix: input.metadata.colorSpace.matrix,
                                              range: input.format.colorRange)

        let planes = try input.planeTextures()
        let destination = try output.planeTexture(at: 0)

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw FrameProcessorError.encoderCreationFailed
        }
        defer { encoder.endEncoding() }

        encoder.setComputePipelineState(pipeline)
        for (index, plane) in planes.enumerated() {
            encoder.setTexture(plane.texture, index: index)
        }
        encoder.setTexture(destination.texture, index: planes.count)
        encoder.setBytes(&parameters,
                         length: MemoryLayout<YCbCrToRGBParameters>.stride,
                         index: 0)

        MetalLibrary.dispatch(encoder,
                              pipeline: pipeline,
                              width: destination.width,
                              height: destination.height)

        // BGRA 是全范围 RGB，不再携带 YCbCr 矩阵语义；但色域与传递函数仍需随帧走，
        // 否则出口再转回 YCbCr 时无从知道该用哪套矩阵。
        output.metadata.colorSpace.write(to: output.pixelBuffer)
    }
}
