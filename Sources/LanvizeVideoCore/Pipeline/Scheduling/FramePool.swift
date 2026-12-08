import CoreVideo
import Foundation

public enum FramePoolError: Error, CustomStringConvertible {
    case poolCreationFailed(CVReturn)
    case bufferCreationFailed(CVReturn)

    public var description: String {
        switch self {
        case .poolCreationFailed(let status):
            return "帧池创建失败，CVReturn = \(status)。"
        case .bufferCreationFailed(let status):
            return "从帧池取缓冲失败，CVReturn = \(status)。"
        }
    }
}

/// 输出帧的来源。
///
/// 底层用 `CVPixelBufferPool` 而非自建空闲链表：回收本就是它的职责，且
/// `kCVPixelBufferPoolAllocationThresholdKey` 正好提供了「硬上限 + 超限即拒」的语义，
/// 自己实现只会多一份可能与 CoreVideo 不一致的账。
///
/// 池在这之上补三件 CoreVideo 不管的事：ARC 归还时机上的纹理缓存刷新、
/// 占用水位的记录、以及扩张与丢帧的打点。
public final class FramePool {

    public let format: VideoPixelFormat
    public let width: Int
    public let height: Int
    public let budget: FramePoolBudget

    private let context: GPUContext
    private let pixelBufferPool: CVPixelBufferPool
    private let auxiliaryAttributes: CFDictionary

    private let lock = createLock()
    private var inUseFrames = 0
    private var peakInUseFrames = 0
    private var expansionCount = 0
    private var backpressureDropCount = 0
    private var declarationExceededCount = 0

    public init(context: GPUContext,
                format: VideoPixelFormat,
                width: Int,
                height: Int,
                budget: FramePoolBudget) throws {
        let pixelBufferAttributes = PixelBufferPoolAttributes.make(format: format,
                                                                   width: width,
                                                                   height: height)
        try PixelBufferPoolAttributes.validate(pixelBufferAttributes)

        let poolAttributes: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: budget.initialDepth
        ]

        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                             poolAttributes as CFDictionary,
                                             pixelBufferAttributes as CFDictionary,
                                             &pool)
        guard status == kCVReturnSuccess, let pool else {
            throw FramePoolError.poolCreationFailed(status)
        }

        self.context = context
        self.format = format
        self.width = width
        self.height = height
        self.budget = budget
        self.pixelBufferPool = pool
        self.auxiliaryAttributes = [
            kCVPixelBufferPoolAllocationThresholdKey as String: budget.hardLimit
        ] as CFDictionary

        prewarm(pool: pool, depth: budget.initialDepth)
    }

    /// 预先分配到初始池深。
    ///
    /// 必须真的持住再一起释放：逐个取放只会反复复用同一块缓冲，池不会长到目标深度。
    /// 不预热则冷启动的分配抖动会全部叠在第一帧上。
    private func prewarm(pool: CVPixelBufferPool, depth: Int) {
        var warmup: [CVPixelBuffer] = []
        warmup.reserveCapacity(depth)
        for _ in 0..<depth {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,
                                                     pool,
                                                     &buffer) == kCVReturnSuccess,
                  let buffer
            else { break }
            warmup.append(buffer)
        }
    }

    /// 取一帧。
    ///
    /// - Returns: 触达硬上限时返回 `nil`，表示这一帧应被丢弃。返回 `nil` 而非抛错，
    ///   因为背压丢帧是预期内的稳态行为，不是错误。
    public func acquire(metadata: VideoFrameMetadata,
                        readiness: FrameReadiness = .ready) throws -> VideoFrame? {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault,
            pixelBufferPool,
            auxiliaryAttributes,
            &buffer
        )

        if status == kCVReturnWouldExceedAllocationThreshold {
            lock.sync { backpressureDropCount += 1 }
            PipelineDiagnostics.shared.recordDroppedFrame(reason: "frame-pool-hard-limit")
            return nil
        }
        guard status == kCVReturnSuccess, let buffer else {
            throw FramePoolError.bufferCreationFailed(status)
        }

        let occupancy = lock.sync { () -> (inUse: Int, isExpansion: Bool) in
            inUseFrames += 1
            let isExpansion = inUseFrames > budget.initialDepth
            if isExpansion {
                expansionCount += 1
            }
            if inUseFrames > peakInUseFrames {
                peakInUseFrames = inUseFrames
                if inUseFrames > budget.initialDepth {
                    declarationExceededCount += 1
                }
            }
            return (inUseFrames, isExpansion)
        }
        if occupancy.isExpansion {
            PipelineDiagnostics.shared.recordFramePoolExpansion(
                inUseFrames: occupancy.inUse,
                initialDepth: budget.initialDepth
            )
        }

        let lease = FramePoolLease { [weak self] in
            self?.release()
        }
        return try context.makeFrame(pixelBuffer: buffer,
                                     metadata: metadata,
                                     readiness: readiness,
                                     poolLease: lease)
    }

    /// 由 `FramePoolLease.deinit` 调用，可能发生在任意线程——第三方 SDK 的释放不保证
    /// 在处理队列上，所以这里的每一步都必须线程安全。
    private func release() {
        lock.sync { inUseFrames = max(0, inUseFrames - 1) }
        // 归还时刷新纹理缓存：缓存持有的 CVMetalTexture 会一直钉住 IOSurface，
        // 不刷新则池永远认为缓冲在用，只能不断新分配。
        context.flushTextureCache()
    }

    public var statistics: FramePoolStatistics {
        lock.sync {
            FramePoolStatistics(inUseFrames: inUseFrames,
                                peakInUseFrames: peakInUseFrames,
                                expansionCount: expansionCount,
                                backpressureDropCount: backpressureDropCount,
                                declarationExceededCount: declarationExceededCount)
        }
    }

    /// 本池对占用合计的贡献。可跨池相加，见 `FramePoolFootprint`。
    public var footprint: FramePoolFootprint {
        let statistics = self.statistics
        return FramePoolFootprint(poolCount: 1,
                                  residentBytes: budget.initialDepthBytes,
                                  limitBytes: budget.hardLimitBytes,
                                  inUseFrames: statistics.inUseFrames,
                                  capacityFrames: budget.initialDepth,
                                  expansionCount: statistics.expansionCount)
    }

    /// 释放超出初始池深的空闲缓冲。用于内存告警或分辨率切换之后。
    public func flushExcessBuffers() {
        CVPixelBufferPoolFlush(pixelBufferPool, [.excessBuffers])
    }
}

/// 归还凭据。它的 `deinit` 即归还时机。
///
/// 不提供显式 `release()`：交给第三方 SDK 的帧不会被它们主动归还，
/// 双通道（ARC + 显式）只会带来重复归还这一类更难查的问题。
private final class FramePoolLease {
    private let onRelease: () -> Void

    init(onRelease: @escaping () -> Void) {
        self.onRelease = onRelease
    }

    deinit {
        onRelease()
    }
}
