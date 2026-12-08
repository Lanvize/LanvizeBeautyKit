import Foundation

/// Sink 对同时持有帧数的声明。
///
/// **仅作初始池深配置与告警阈值，不作硬约束。** Sink 是外部注入的，第三方 SDK 会把帧送进
/// 自己的编码队列，网络拥塞或热降频时那个队列会积压——声明「最多 2 帧」而实际 5 帧，
/// 且不会通知我们。把声明当硬约束用，等于在最需要稳的时刻丢帧。
public struct SinkFrameDeclaration: Hashable {
    public let name: String
    public let maximumHeldFrames: Int
    /// 输出分支数。贴纸镜像那类双输出会让占用翻倍，须单独计入。
    public let outputBranches: Int

    public init(name: String, maximumHeldFrames: Int, outputBranches: Int = 1) {
        self.name = name
        self.maximumHeldFrames = max(1, maximumHeldFrames)
        self.outputBranches = max(1, outputBranches)
    }

    public var effectiveHeldFrames: Int {
        maximumHeldFrames * outputBranches
    }
}

/// 池深与硬上限的推导结果。
public struct FramePoolBudget: Hashable {
    public let initialDepth: Int
    public let hardLimit: Int
    public let bytesPerFrame: Int
    /// 硬上限是否被内存预算下调过。1080p 双输出时会发生，需要在接入评审里看见。
    public let isClampedByMemoryBudget: Bool

    /// 默认内存预算 100 MB。取自 1080p BGRA（8.3 MB/帧）× 池深 12 的量级——
    /// 那是设计阶段认定的可接受上限。
    public static let defaultMemoryBudgetBytes = 100 * 1024 * 1024

    /// - Parameters:
    ///   - inFlightProcessingFrames: 处理链在途帧数。单级为 1，双后端 A/B 期为 2。
    public init(format: VideoPixelFormat,
                width: Int,
                height: Int,
                sinkDeclarations: [SinkFrameDeclaration],
                inFlightProcessingFrames: Int = 1,
                memoryBudgetBytes: Int = defaultMemoryBudgetBytes) {
        let bytesPerFrame = format.bytesPerFrame(width: width, height: height)
        let largestSinkDemand = sinkDeclarations.map(\.effectiveHeldFrames).max() ?? 0

        // 「+1」是正在被生产的那一帧：消费者持满声明值时，生产者仍需要一个可写的目标。
        let initialDepth = max(1, largestSinkDemand + inFlightProcessingFrames + 1)

        // 硬上限取初始的两倍：声明值是提示而非约束，需要留出被第三方 SDK 违反的余量。
        let desiredHardLimit = initialDepth * 2
        let affordableFrames = max(initialDepth, memoryBudgetBytes / max(1, bytesPerFrame))

        self.bytesPerFrame = bytesPerFrame
        self.initialDepth = initialDepth
        self.hardLimit = min(desiredHardLimit, affordableFrames)
        self.isClampedByMemoryBudget = affordableFrames < desiredHardLimit
    }

    public var initialDepthBytes: Int { initialDepth * bytesPerFrame }
    public var hardLimitBytes: Int { hardLimit * bytesPerFrame }
}

/// 若干帧池的占用合计，可归因到「哪条链、几份池、几块帧」。
///
/// **这与进程的 `phys_footprint` 是两个不同的量，且只有这个能用来对比配置。**
/// `phys_footprint` 是进程摊子的高水位：拨开关不归还已分配的池与模型，贴纸解码、
/// 相册、导出各会留下一级不回落的台阶，读到的数取决于此前碰过什么。本结构只统计
/// **本链路自己分配的帧**，随 `teardown()` 归零，因而可差分。
public struct FramePoolFootprint: Hashable, Sendable {

    public static let zero = FramePoolFootprint()

    /// 池的份数。**大于 1 说明按尺寸缓存了多份**——预览的运动自适应分辨率就会造成这个，
    /// 而那是常驻占用翻倍的直接来源，比总字节数更能说明「钱花在哪」。
    public var poolCount: Int
    /// 常驻字节：各池 `initialDepth × 每帧字节` 之和。
    ///
    /// 用池深而非当前在用帧数：`FramePool` 在构造时 `prewarm` 出整池且不归还，
    /// 所以池深才是常驻量，在用帧数只是其中被借走的那一部分。
    public var residentBytes: Int
    /// 各池硬上限之和。稳态下 `residentBytes` 不该向它靠近。
    public var limitBytes: Int
    public var inUseFrames: Int
    /// 池深之和，即 `residentBytes` 对应的帧数。
    public var capacityFrames: Int
    /// 超出初始池深的分配次数合计。**大于 0 即说明某个 Sink 的声明值定小了**，
    /// 这是此前只能靠 Instruments 猜的一个判据。
    public var expansionCount: Int

    public init(poolCount: Int = 0,
                residentBytes: Int = 0,
                limitBytes: Int = 0,
                inUseFrames: Int = 0,
                capacityFrames: Int = 0,
                expansionCount: Int = 0) {
        self.poolCount = poolCount
        self.residentBytes = residentBytes
        self.limitBytes = limitBytes
        self.inUseFrames = inUseFrames
        self.capacityFrames = capacityFrames
        self.expansionCount = expansionCount
    }

    public var residentMB: Double { Double(residentBytes) / (1024 * 1024) }
    public var limitMB: Double { Double(limitBytes) / (1024 * 1024) }

    public static func + (lhs: Self, rhs: Self) -> Self {
        FramePoolFootprint(poolCount: lhs.poolCount + rhs.poolCount,
                           residentBytes: lhs.residentBytes + rhs.residentBytes,
                           limitBytes: lhs.limitBytes + rhs.limitBytes,
                           inUseFrames: lhs.inUseFrames + rhs.inUseFrames,
                           capacityFrames: lhs.capacityFrames + rhs.capacityFrames,
                           expansionCount: lhs.expansionCount + rhs.expansionCount)
    }
}

/// 池的运行时占用快照。
public struct FramePoolStatistics: Hashable {
    public let inUseFrames: Int
    public let peakInUseFrames: Int
    /// 超出初始池深而新分配的次数。
    public let expansionCount: Int
    /// 触达硬上限而丢弃的帧数。
    public let backpressureDropCount: Int
    /// 峰值占用超过初始池深的次数，用于回答「声明值定小了吗」。
    public let declarationExceededCount: Int
}
