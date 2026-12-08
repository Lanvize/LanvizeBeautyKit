import CoreVideo
import Metal

public enum ColorConversionError: Error, CustomStringConvertible {
    case metalLibraryUnavailable
    case kernelNotFound(String)
    case unsupportedConversion(from: VideoPixelFormat, to: VideoPixelFormat)
    case rangeFourCCMismatch(format: VideoPixelFormat, requestedRange: VideoColorRange)
    case planeSourceInvalid(reason: String)

    public var description: String {
        switch self {
        case .planeSourceInvalid(let reason):
            return "平面入口参数非法：\(reason)"
        case .metalLibraryUnavailable:
            return """
            无法加载 LanvizeVideoCore 的 Metal 库。构建系统未编译 .metal 源文件，\
            或资源 bundle 未随包一起交付。
            """
        case .kernelNotFound(let name):
            return "Metal 库中找不到 kernel「\(name)」。"
        case .unsupportedConversion(let from, let to):
            return "不支持的转换：\(from) → \(to)。"
        case .rangeFourCCMismatch(let format, let requestedRange):
            return """
            范围与 fourcc 不一致：格式 \(format) 蕴含 \(format.colorRange)，\
            但请求的是 \(requestedRange)。下游会按 fourcc 反解，因此 fourcc 是唯一事实来源。
            """
        }
    }
}

/// BGRA → NV12 的 GPU 转换。
///
/// 转换只发生在需要它的那一支：预览走 BGRA 直通，不付这笔钱。
public final class BGRAToNV12Converter: FrameProcessor {

    private let pipelineState: MTLComputePipelineState

    public init(context: GPUContext) throws {
        self.pipelineState = try MetalLibrary.makeComputePipeline(device: context.device,
                                                                 functionName: "bgraToNV12")
    }

    public func encode(into commandBuffer: MTLCommandBuffer,
                       input: VideoFrame,
                       output: VideoFrame) throws {
        guard input.format == .bgra,
              output.format == .nv12FullRange || output.format == .nv12VideoRange
        else {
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

        let source = try input.planeTexture(at: 0)
        let luma = try output.planeTexture(at: 0)
        let chroma = try output.planeTexture(at: 1)

        // 范围取自输出格式的 fourcc，不接受调用方另行指定——两者是同一件事。
        var parameters = ColorConversionParameters(
            matrix: output.metadata.colorSpace.matrix,
            range: output.format.colorRange
        )

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw FrameProcessorError.encoderCreationFailed
        }
        defer { encoder.endEncoding() }

        encoder.setComputePipelineState(pipelineState)
        encoder.setTexture(source.texture, index: 0)
        encoder.setTexture(luma.texture, index: 1)
        encoder.setTexture(chroma.texture, index: 2)
        encoder.setBytes(&parameters,
                         length: MemoryLayout<ColorConversionParameters>.stride,
                         index: 0)

        // 网格按色度平面划分：一个线程一个色度像素，对应亮度平面的 2×2 块。
        MetalLibrary.dispatch(encoder,
                              pipeline: pipelineState,
                              width: chroma.width,
                              height: chroma.height)

        // 色彩描述必须随帧落到 attachments 上，否则各下游按自己的默认值解释，
        // 同一帧在不同消费者处呈现不同颜色。
        output.metadata.colorSpace.write(to: output.pixelBuffer)
    }
}
