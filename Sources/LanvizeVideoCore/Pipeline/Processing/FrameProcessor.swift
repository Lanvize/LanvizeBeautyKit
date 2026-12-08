import Metal

public enum FrameProcessorError: Error, CustomStringConvertible {
    case unsupportedInputFormat(VideoPixelFormat)
    case formatMismatch(input: VideoPixelFormat, output: VideoPixelFormat)
    case dimensionMismatch(input: (width: Int, height: Int), output: (width: Int, height: Int))
    case aliasedInputAndOutput
    case encoderCreationFailed

    public var description: String {
        switch self {
        case .unsupportedInputFormat(let format):
            return "处理器不支持输入格式 \(format)。"
        case .formatMismatch(let input, let output):
            return "输入格式 \(input) 与输出格式 \(output) 不匹配，该处理器不做格式转换。"
        case .dimensionMismatch(let input, let output):
            return """
            尺寸不匹配：输入 \(input.width)x\(input.height)，输出 \
            \(output.width)x\(output.height)。
            """
        case .aliasedInputAndOutput:
            return """
            输入与输出指向同一块 IOSurface。就地处理会让采样读到已被覆写的像素，\
            结果依赖执行顺序而不可复现。
            """
        case .encoderCreationFailed:
            return "无法从命令缓冲创建编码器。"
        }
    }
}

/// 处理内核的契约。
///
/// 三条刻意的设计：
///
/// **输出帧由调用方提供。** 池与生命周期归调度层，处理器不持有帧状态，因而可单测，
/// 也可对同一输入跑两个后端做视觉 A/B。
///
/// **只编码，不提交。** 多个处理器可以串进同一个命令缓冲，一次提交、无中间往返。
/// 实现不得调用 `commit()` 或任何 `waitUntil*`。
///
/// **不返回纹理。** 返回裸 `MTLTexture` 会丢掉生命周期契约：`CVMetalTextureGetTexture()`
/// 得到的纹理系于 `CVMetalTexture` 之上，只交出前者会让调用方在释放 ref 后拿到失效纹理，
/// 表现为间歇性花屏而不一定崩。
///
/// ## 不属于处理器的职责
///
/// - **不编码 readiness 等待**。`input.readiness.encodeWait(into:)` 由调度层调用一次；
///   若每个处理器各自等待，串在同一命令缓冲里的 N 个阶段会重复登记同一个依赖。
/// - **不设置 `output.readiness`**。那要等命令缓冲提交时才能确定，只有持有它的调度层知道。
public protocol FrameProcessor: AnyObject {
    /// 把本阶段的工作编码进 `commandBuffer`。
    ///
    /// - Throws: `FrameProcessorError`，当输入输出的格式、尺寸或身份不满足前置条件。
    func encode(into commandBuffer: MTLCommandBuffer,
                input: VideoFrame,
                output: VideoFrame) throws

    /// 本处理器的工作是否完整表达在传入的命令缓冲里。
    ///
    /// 默认 `.complete`。GL 后端须显式声明 `.partial`——见 `CommandBufferFidelity`。
    var commandBufferFidelity: CommandBufferFidelity { get }
}

/// 处理器的工作与传入命令缓冲的对应关系。
///
/// 这个声明存在的理由是：调度层用「命令缓冲完成」作为输出帧就绪的依据。若某个处理器的一部分
/// 工作发生在命令缓冲之外（GL 后端就是如此——GL 在自己的上下文与队列里跑，Metal 命令缓冲
/// 无法表达对它的依赖），那么命令缓冲完成时输出帧未必真的就绪。
///
/// 不加这个声明的后果不是报错，而是间歇性花屏：大多数时候 GL 恰好先跑完，偶尔没有。
/// 让每个处理器自报，调度层才能判断能否只等命令缓冲。
public enum CommandBufferFidelity: Equatable {
    /// 全部工作都编码进了命令缓冲。命令缓冲完成即输出帧就绪。
    case complete
    /// 有工作发生在命令缓冲之外。调度层须额外等待该处理器给出的就绪信号。
    ///
    /// - Parameter reason: 供打点与日志定位，说明哪部分在外面。
    case partial(reason: String)

    public var isComplete: Bool { self == .complete }
}

extension FrameProcessor {
    /// 绝大多数处理器是纯 Metal 的，工作完整落在命令缓冲里。
    public var commandBufferFidelity: CommandBufferFidelity { .complete }
}

extension FrameProcessor {
    /// 逐平面处理的处理器共用的前置校验。
    ///
    /// 别名检查（输入输出同一 IOSurface）值得单独一条：那类 bug 的表现是「大部分时候对，
    /// 偶尔一条边或一块区域花」，取决于 GPU 的执行切分，极难复现。
    ///
    /// 公开而非仅模块内可见：GL 后端住在 `LanvizeBeautyKit`（内核不得反向依赖美颜 SDK），
    /// 若它拿不到这个校验就只能各自重写一遍，而重写时最先被省掉的就是别名检查。
    public func validateInPlaceSafety(input: VideoFrame, output: VideoFrame) throws {
        guard input.format == output.format else {
            throw FrameProcessorError.formatMismatch(input: input.format,
                                                     output: output.format)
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
    }
}
