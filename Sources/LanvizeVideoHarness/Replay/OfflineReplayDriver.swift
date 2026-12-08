import CoreMedia
import CoreVideo
import Foundation
import LanvizeVideoCore
import Metal
import QuartzCore

public enum ReplayError: Error, CustomStringConvertible {
    case pixelBufferPoolCreationFailed(CVReturn)
    case pixelBufferAllocationFailed(CVReturn)
    case noVideoTrack(URL)
    case readerConfigurationFailed(URL)
    case readerStartFailed(Error?)
    case readerFailed(Error?)
    case outputFrameUnavailable(frameIndex: Int)
    case commandBufferFailed(frameIndex: Int, status: MTLCommandBufferStatus, error: Error?)
    case armFrameCountMismatch(baseline: (name: String, count: Int),
                               candidate: (name: String, count: Int))

    public var description: String {
        switch self {
        case .pixelBufferPoolCreationFailed(let status):
            return "CVPixelBufferPoolCreate 失败，status=\(status)。"
        case .pixelBufferAllocationFailed(let status):
            return "从池中取缓冲失败，status=\(status)。"
        case .noVideoTrack(let url):
            return "素材无视频轨：\(url.path)。"
        case .readerConfigurationFailed(let url):
            return "AVAssetReader 拒绝该输出配置：\(url.path)。"
        case .readerStartFailed(let error):
            return "AVAssetReader.startReading 失败：\(error.map(String.init(describing:)) ?? "无错误信息")。"
        case .readerFailed(let error):
            return "AVAssetReader 解码中失败：\(error.map(String.init(describing:)) ?? "无错误信息")。"
        case .outputFrameUnavailable(let index):
            return """
            第 \(index) 帧无法从池中取到输出帧。离线回放不应触发背压丢帧——\
            池深不足或上一帧未释放。
            """
        case .commandBufferFailed(let index, let status, let error):
            return """
            第 \(index) 帧命令缓冲未成功完成：status=\(status.rawValue)\
            \(error.map { "，error=\($0)" } ?? "")。
            """
        case .armFrameCountMismatch(let baseline, let candidate):
            return """
            两条臂帧数不等：\(baseline.name) \(baseline.count) 帧，\
            \(candidate.name) \(candidate.count) 帧。逐帧配对会把之后的帧全部错位对齐，\
            比出来的差异遍布全序列、看起来像算法变了——故此处拒绝比较。\
            先查少产帧的那条臂：处理器中途抛错、或源提前返回 nil。
            """
        }
    }
}

/// 一次回放的产物。
public struct ReplayRun {
    /// 输出帧，按回放顺序。保留 `VideoFrame` 而非裸缓冲，以便与池的租约生命周期一致。
    public let frames: [VideoFrame]
    public let metrics: ReplayMetrics
}

/// 离线回放驱动：以固定素材驱动一个 `FrameProcessor`，产出可比对的输出帧序列。
///
/// 驱动的是 L2 契约而非某个具体后端，因此同一份素材、同一个驱动可以分别跑 Metal 后端与
/// GL 后端，输出两个序列交给 `FrameComparator` 对比。这是「处理器不持有帧状态」这条设计
/// 换来的直接好处。
///
/// 驱动承担的是**调度层**职责，这决定了几件事的归属：
/// - `input.readiness.encodeWait(into:)` 由这里调用一次，而非各处理器自行等待。
/// - 输出帧由这里从池中取，处理器只负责写。
/// - `commit()` 与等待完成由这里做——处理器契约明确禁止它们碰这两件事。
public final class OfflineReplayDriver {

    private let context: GPUContext
    private let pool: FramePool

    public init(context: GPUContext,
                width: Int,
                height: Int,
                format: VideoPixelFormat = .bgra,
                budget: FramePoolBudget? = nil) throws {
        self.context = context
        self.pool = try FramePool(
            context: context,
            format: format,
            width: width,
            height: height,
            budget: budget ?? Self.defaultBudget(format: format,
                                                 width: width,
                                                 height: height)
        )
    }

    /// 离线回放的池预算与实时链路不同：`run(retainsOutputFrames:)` 默认扣住整段序列的
    /// 每一帧供比对，所以声明的「同时持有帧数」要按序列长度而非渲染分支数来给。
    /// 这里给一个宽松值；真要跑很长的序列，请显式传入按帧数算好的预算。
    private static func defaultBudget(format: VideoPixelFormat,
                                      width: Int,
                                      height: Int) -> FramePoolBudget {
        FramePoolBudget(
            format: format,
            width: width,
            height: height,
            sinkDeclarations: [
                SinkFrameDeclaration(name: "offline-replay", maximumHeldFrames: 64)
            ]
        )
    }

    /// 跑完整段序列。
    ///
    /// - Parameter retainsOutputFrames: 是否保留全部输出帧。默认保留——逐像素比对需要它们。
    ///   长序列上这会按帧数线性占用显存（1080p BGRA 约 8MB/帧），只测吞吐时应置 `false`。
    /// - Parameter processor: 被测处理内核。传 nil 表示只测量取帧/提交的固定开销，用于给
    ///   处理器耗时扣掉基底。
    public func run(source: FrameSequenceSource,
                    processor: FrameProcessor?,
                    colorSpace: VideoColorSpace = .init(matrix: .bt601),
                    retainsOutputFrames: Bool = true) throws -> ReplayRun {
        var frames: [VideoFrame] = []
        var samples: [ReplayMetrics.Sample] = []
        var index = 0

        while let (pixelBuffer, timestamp) = try source.nextFrame() {
            let wallStart = CACurrentMediaTime()

            let input = try context.makeFrame(
                pixelBuffer: pixelBuffer,
                metadata: VideoFrameMetadata(timestamp: timestamp, colorSpace: colorSpace)
            )
            guard let output = try pool.acquire(
                metadata: VideoFrameMetadata(timestamp: timestamp, colorSpace: colorSpace)
            ) else {
                throw ReplayError.outputFrameUnavailable(frameIndex: index)
            }

            let commandBuffer = try context.makeCommandBuffer()
            // 调度层的职责，且只做一次：若每个处理器各自等待，串在同一命令缓冲里的
            // N 个阶段会重复登记同一个依赖。
            input.readiness.encodeWait(into: commandBuffer)
            try processor?.encode(into: commandBuffer, input: input, output: output)

            let encodeEnd = CACurrentMediaTime()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            let wallEnd = CACurrentMediaTime()

            guard commandBuffer.status == .completed else {
                throw ReplayError.commandBufferFailed(frameIndex: index,
                                                      status: commandBuffer.status,
                                                      error: commandBuffer.error)
            }

            samples.append(ReplayMetrics.Sample(
                frameIndex: index,
                encodeSeconds: encodeEnd - wallStart,
                wallSeconds: wallEnd - wallStart,
                gpuSeconds: commandBuffer.gpuEndTime - commandBuffer.gpuStartTime
            ))

            if retainsOutputFrames {
                frames.append(output)
            }
            index += 1
        }

        return ReplayRun(frames: frames, metrics: ReplayMetrics(samples: samples))
    }

    /// 跑两条臂并逐帧比对。
    ///
    /// 每条臂跑之前都 `reset()` 自己的源，所以同一条源被两条臂共用是安全的
    /// （`compareBackends` 就是那个特例）。
    ///
    /// **两条臂的输入序列必须等价，这一点由调用方保证，本方法只校验帧数。**
    /// 「等价」的强度取决于臂怎么搭：共用一条源是恒等，用
    /// `TransformingFrameSource` 包同一条上游是「同一素材经不同格式转换」。
    /// 后者是 9b.5 需要的形态，见 `ComparisonArm` 的文档。
    public func compare(baseline: ComparisonArm,
                        candidate: ComparisonArm,
                        comparator: FrameComparator = FrameComparator()) throws
        -> ArmComparison {
        try baseline.source.reset()
        let baselineRun = try run(source: baseline.source,
                                  processor: baseline.processor,
                                  colorSpace: baseline.colorSpace)
        try candidate.source.reset()
        let candidateRun = try run(source: candidate.source,
                                   processor: candidate.processor,
                                   colorSpace: candidate.colorSpace)

        // 帧数不等意味着某条臂中途少产了帧，而逐帧配对会把之后的帧全部错位对齐——
        // 那样比出来的差异遍布全序列，看起来像「算法变了」，指向完全错误的方向。
        guard baselineRun.frames.count == candidateRun.frames.count else {
            throw ReplayError.armFrameCountMismatch(
                baseline: (baseline.name, baselineRun.frames.count),
                candidate: (candidate.name, candidateRun.frames.count)
            )
        }

        var comparisons: [FrameComparison] = []
        comparisons.reserveCapacity(baselineRun.frames.count)
        for i in baselineRun.frames.indices {
            comparisons.append(
                try comparator.compare(baselineRun.frames[i], candidateRun.frames[i])
            )
        }

        return ArmComparison(baselineName: baseline.name,
                             candidateName: candidate.name,
                             baseline: baselineRun,
                             candidate: candidateRun,
                             perFrame: comparisons)
    }

    /// 同一素材跑两个处理器并逐帧比对。`compare` 的特例。
    ///
    /// 适用于差异**确实**在处理器上的场合。7.6 现在不是这种形状（同一处理器换入口绑定），
    /// 走 `compare` 配两个 `DeterministicGLBeautyProcessor` 包装。本方法留给「两个不同
    /// 的 `FrameProcessor` 对象」那种情形。
    public func compareBackends(source: FrameSequenceSource,
                                baseline: FrameProcessor?,
                                candidate: FrameProcessor?,
                                comparator: FrameComparator = FrameComparator(),
                                colorSpace: VideoColorSpace = .init(matrix: .bt601))
        throws -> ArmComparison {
        try compare(
            baseline: ComparisonArm(name: "baseline",
                                    source: source,
                                    processor: baseline,
                                    colorSpace: colorSpace),
            candidate: ComparisonArm(name: "candidate",
                                     source: source,
                                     processor: candidate,
                                     colorSpace: colorSpace),
            comparator: comparator
        )
    }
}

/// 对比的一条臂：从素材到被测输出的完整通路。
///
/// ## 为什么变量是「臂」而不是「后端」
///
/// 本类型接替的是 `compareBackends(baseline:candidate:)` 那对 `FrameProcessor` 参数。
/// 那个形状假设两条路的差异在**处理器**上，因为它是为「GL 后端 vs Metal 后端」设计的。
/// Metal 后端已不会落地（design.md D14），而剩下两个消费方谁都不换处理器：
///
/// ```
///   7.6   改造前 vs 改造后          同一处理器，换入口绑定（上传 vs 零拷贝）
///   9b.5  NV12 直入 vs BGRA 归一化   同一处理器，换**入口格式**
/// ```
///
/// 后者用旧形状表达不了：`compareBackends` 内部两次 `reset()` 重放的是同一条源、
/// 同一种格式。把源也纳入臂之后两者都能表达，且 7.6 那种情形退化成「两条臂共用一条源」。
public struct ComparisonArm {

    /// 出现在报告里的臂名。取有意义的名字——报告是给几周后的人看的，
    /// `baseline` / `candidate` 到那时说明不了任何事。
    public let name: String

    /// 本臂的素材源。
    ///
    /// 两条臂可以共用同一个实例（跑之前各自 `reset()`），也可以是同一条上游套不同的
    /// `TransformingFrameSource`。**不要**给两条臂各建一个独立的源实例然后指望它们等价——
    /// 那要求两个实例逐帧可复现且实现一致，比共用一个实例多了一条无谓的假设。
    public let source: FrameSequenceSource

    /// 被测处理器。`nil` 表示只跑取帧与提交，用于给耗时扣掉固定基底。
    public let processor: FrameProcessor?

    public let colorSpace: VideoColorSpace

    public init(name: String,
                source: FrameSequenceSource,
                processor: FrameProcessor?,
                colorSpace: VideoColorSpace = .init(matrix: .bt601)) {
        self.name = name
        self.source = source
        self.processor = processor
        self.colorSpace = colorSpace
    }
}

public struct ArmComparison {
    public let baselineName: String
    public let candidateName: String
    public let baseline: ReplayRun
    public let candidate: ReplayRun
    public let perFrame: [FrameComparison]

    /// 全序列逐像素一致。7.6 与 9b.5 的验收判据。
    ///
    /// 空序列返回 `false`：「一帧都没跑」不该报告为通过。素材路径写错、
    /// `AVAssetReader` 拒了输出配置都会得到零帧，而那时最需要的是判定失败。
    public var isPixelIdentical: Bool {
        !perFrame.isEmpty && perFrame.allSatisfy(\.isPixelIdentical)
    }

    /// 最差的一帧。回归排查从它开始，而非从平均值。
    public var worstFrame: (index: Int, comparison: FrameComparison)? {
        guard let index = perFrame.indices.min(by: { lhs, rhs in
            comparableScore(perFrame[lhs]) < comparableScore(perFrame[rhs])
        }) else { return nil }
        return (index, perFrame[index])
    }

    /// 存在差异的帧的下标。热力图只为这些帧生成。
    public var differingFrameIndices: [Int] {
        perFrame.indices.filter { !perFrame[$0].isPixelIdentical }
    }

    /// PSNR 为 `.infinity` 时无法参与比较，折成一个有序但有限的分数。
    private func comparableScore(_ comparison: FrameComparison) -> Double {
        comparison.psnr.isInfinite ? .greatestFiniteMagnitude : comparison.psnr
    }
}
