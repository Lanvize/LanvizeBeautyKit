import CoreVideo
import Metal

extension SinkRequirement {
    /// 按范围选择正确的 fourcc。
    ///
    /// 提供这个构造器的目的是让「range 与 fourcc 不一致」无法表达：full → `420f`，
    /// video → `420v`。手写这一对是 texture→NV12 最常见的 bug 来源。
    public static func nv12(range: VideoColorRange,
                            maximumHeldFrames: Int = 2,
                            outputBranches: Int = 1) -> SinkRequirement {
        SinkRequirement(pixelFormat: range == .full ? .nv12FullRange : .nv12VideoRange,
                        wantsMetalTexture: false,
                        maximumHeldFrames: maximumHeldFrames,
                        outputBranches: outputBranches)
    }
}

extension VideoPixelFormat {
    /// 校验外部给定的（格式, 范围）对是否自洽。
    ///
    /// 供从第三方 SDK 配置映射过来的场景使用：那些配置里格式与范围是两个独立字段，
    /// 可以填成矛盾的组合。fourcc 是唯一事实来源，因为下游只看它。
    public func validateRangeConsistency(_ range: VideoColorRange) throws {
        guard colorRange == range else {
            throw ColorConversionError.rangeFourCCMismatch(format: self,
                                                           requestedRange: range)
        }
    }
}

/// 把处理链的输出帧转成某个 Sink 要求的格式。
///
/// 格式已匹配时**原样返回入参**，不分配、不转换、不触碰 GPU。这条直通路径是
/// 「转换只发生在需要它的那一支」的落点：预览要 BGRA 而处理链产出 BGRA，
/// 于是预览分支连帧池和 compute pipeline 都不会被创建。
public final class SinkFormatAdapter {

    public let requirement: SinkRequirement
    public let width: Int
    public let height: Int

    private let context: GPUContext
    private let lock = createLock()
    private var converter: BGRAToNV12Converter?
    private var pool: FramePool?
    private var _passthroughCount = 0
    private var _convertedCount = 0

    public init(context: GPUContext,
                requirement: SinkRequirement,
                width: Int,
                height: Int) {
        self.context = context
        self.requirement = requirement
        self.width = width
        self.height = height
    }

    /// - Returns: 符合要求的帧；转换所需的帧池触达硬上限时返回 `nil`（丢帧）。
    public func adapt(_ frame: VideoFrame,
                      into commandBuffer: MTLCommandBuffer) throws -> VideoFrame? {
        // 判据是「消费者收不收」而非「是否等于首选」。这两者不同，且差别只在多能力的
        // 消费者身上显现——预览的 NV12 快路正是如此。见 `SinkRequirement.acceptedPixelFormats`。
        if requirement.accepts(frame.format) {
            lock.sync { _passthroughCount += 1 }
            return frame
        }

        guard frame.format == .bgra else {
            throw ColorConversionError.unsupportedConversion(from: frame.format,
                                                             to: requirement.pixelFormat)
        }

        let (converter, pool) = try resolveConversionResources()
        guard let output = try pool.acquire(metadata: frame.metadata,
                                           readiness: frame.readiness)
        else {
            return nil
        }
        try converter.encode(into: commandBuffer, input: frame, output: output)
        lock.sync { _convertedCount += 1 }
        return output
    }

    /// 惰性创建转换资源。首次真正需要转换时才编译 pipeline、分配帧池。
    private func resolveConversionResources() throws -> (BGRAToNV12Converter, FramePool) {
        if let converter = lock.sync({ self.converter }),
           let pool = lock.sync({ self.pool }) {
            return (converter, pool)
        }

        // 在锁外构建：编译 compute pipeline 与预热帧池都是耗时操作，持锁会阻塞投递。
        let newConverter = try BGRAToNV12Converter(context: context)
        let budget = FramePoolBudget(
            format: requirement.pixelFormat,
            width: width,
            height: height,
            sinkDeclarations: [requirement.declaration(name: "format-adapter")]
        )
        let newPool = try FramePool(context: context,
                                    format: requirement.pixelFormat,
                                    width: width,
                                    height: height,
                                    budget: budget)

        return lock.sync {
            // 并发首帧可能都走到这里，先到者胜，后到者丢弃自己那份。
            if let converter = self.converter, let pool = self.pool {
                return (converter, pool)
            }
            self.converter = newConverter
            self.pool = newPool
            return (newConverter, newPool)
        }
    }

    // MARK: - 观测

    /// 走直通路径的帧数。
    public var passthroughCount: Int { lock.sync { _passthroughCount } }
    /// 经过格式转换的帧数。
    public var convertedCount: Int { lock.sync { _convertedCount } }
    /// 是否已因转换需求分配过资源。预览分支上这应当始终为 `false`。
    public var hasAllocatedConversionResources: Bool { lock.sync { converter != nil } }

    /// 本适配器持有的帧池占用。格式本就匹配时恒为零（池是惰性的，直通不分配）。
    public var framePoolFootprint: FramePoolFootprint {
        lock.sync { pool?.footprint ?? .zero }
    }
}
