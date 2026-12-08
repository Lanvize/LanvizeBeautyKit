import Foundation
import os

/// 处理链的可观测性出口。
///
/// 迁移期最危险的失败模式是「性能悄悄退化」——某条路径退回 CPU 同步等待，画面正常、
/// 帧率略降，没人察觉。所以每一次降级都必须留下痕迹：signpost 供 Instruments 抓取，
/// 计数器供自动化门禁断言。
public final class PipelineDiagnostics: @unchecked Sendable {
    public static let shared = PipelineDiagnostics()

    private let signposter = OSSignposter(subsystem: "LanvizeBeautyKit",
                                          category: "pipeline")
    private let lock = createLock()
    private var _glReadinessStallCount = 0
    private var _glReadinessStallSeconds: Double = 0
    private var _deferredDeliveryWaitCount = 0
    private var _deferredDeliveryWaitSeconds: Double = 0
    private var _suspectedSharedQueueCount = 0
    private var _framePoolExpansionCount = 0
    private var _sinkDeclarationBreachCount = 0
    private var _droppedFrameCount = 0
    private var _glBackendFrameCount = 0
    private var _glReadbackRoundTripCount = 0
    private var _glOutputTargetFallbackCount = 0
    private var _landmarkDetectionCount = 0
    private var _landmarkDetectionSeconds: Double = 0
    private var _landmarkHitCount = 0
    private var _landmarkExtrapolatedFrameCount = 0
    private var _landmarkMissFrameCount = 0

    private init() {}

    // MARK: - 关键点调度

    /// 记录一次异步关键点检测的完成。
    ///
    /// 检测从处理链上摘下来之后，它的耗时不再体现在链路耗时里——那正是目的，但也意味着
    /// 「检测究竟花了多久、跑了几次」没有别的出口。次数除以场景时长即实际检测频率，
    /// 用来验证降频确实生效（而不是被单帧在途的背压压成了别的值）。
    public func recordLandmarkDetection(seconds: Double, foundFace: Bool) {
        signposter.emitEvent("landmark-detect",
                             "micros=\(Int(seconds * 1_000_000)) hit=\(foundFace ? 1 : 0)")
        lock.sync {
            _landmarkDetectionCount += 1
            _landmarkDetectionSeconds += seconds
            if foundFace { _landmarkHitCount += 1 }
        }
    }

    /// 本帧用的是外推坐标，不是刚检出的坐标。
    public func recordLandmarkExtrapolatedFrame() {
        lock.sync { _landmarkExtrapolatedFrameCount += 1 }
    }

    /// 本帧判定为无人脸，依赖关键点的效果应当停用。
    public func recordLandmarkMissFrame() {
        lock.sync { _landmarkMissFrameCount += 1 }
    }

    public var landmarkDetectionCount: Int {
        lock.sync { _landmarkDetectionCount }
    }

    /// 单次检测的平均耗时，毫秒。0 表示还没检测过。
    public var landmarkDetectionAverageMilliseconds: Double {
        lock.sync {
            guard _landmarkDetectionCount > 0 else { return 0 }
            return _landmarkDetectionSeconds / Double(_landmarkDetectionCount) * 1000
        }
    }

    // MARK: - GL 后端占比

    /// 记录一帧走了 GL 后端。
    ///
    /// 与 `recordGLReadinessStall` 分开：那个记的是「等待的代价」，这个记的是「还有多少帧
    /// 没迁走」。迁移完成的判据是这个计数归零，而不是 stall 时长降到可接受。
    ///
    /// 公开是因为 GL 后端在 `LanvizeBeautyKit` 里——内核不依赖美颜 SDK，所以这条边界
    /// 必须由公开 API 跨过去。
    public func recordGLBackendFrame() {
        signposter.emitEvent("gl-backend-frame")
        lock.sync { _glBackendFrameCount += 1 }
    }

    public var glBackendFrameCount: Int {
        lock.sync { _glBackendFrameCount }
    }

    /// 记录一次 GL 输出的 CPU 回读往返。
    ///
    /// 当前 xcframework 的输出路径是 `ARGBToI420`（lock IOSurface，强制 GPU 同步）
    /// + `I420ToNV12`（libyuv），之后链内还要再转回 BGRA。这个计数与 `glBackendFrameCount`
    /// 的差值，就是零拷贝输出实际生效的帧数。
    public func recordGLReadbackRoundTrip() {
        signposter.emitEvent("gl-readback-roundtrip")
        lock.sync { _glReadbackRoundTripCount += 1 }
    }

    public var glReadbackRoundTripCount: Int {
        lock.sync { _glReadbackRoundTripCount }
    }

    /// 记录一次「GL 没能渲染进调用方给的输出帧」。
    ///
    /// 正常情况下 GL 链直接渲染进调用方的帧，不存在中间产物。SDK 拒收那块缓冲时
    /// （非 IOSurface 背书、尺寸不符、纹理绑定失败）会改渲染进自己的环形池并交回那一块，
    /// 于是又要拷一次。画面照常，代价是每帧一次全帧拷贝，且那块缓冲重新落回
    /// 「持有不得超过 2 帧」的窗口约束——两件事都只能靠这个计数看见。
    public func recordGLOutputTargetFallback() {
        signposter.emitEvent("gl-output-target-fallback")
        lock.sync { _glOutputTargetFallbackCount += 1 }
    }

    public var glOutputTargetFallbackCount: Int {
        lock.sync { _glOutputTargetFallbackCount }
    }

    /// 供模块外的后端记录丢帧。
    ///
    /// 与内部的 `recordDroppedFrame(reason:)` 分开只为跨模块可见性，语义相同。
    public func recordBackendDroppedFrame(reason: StaticString) {
        recordDroppedFrame(reason: reason)
    }

    // MARK: - GL readiness 降级

    /// 记录一次「GL 后端无法向 Metal 表达依赖，只能 CPU 阻塞等待」的降级。
    func recordGLReadinessStall(seconds: Double) {
        signposter.emitEvent("gl-readiness-stall",
                             "micros=\(Int(seconds * 1_000_000))")
        lock.sync {
            _glReadinessStallCount += 1
            _glReadinessStallSeconds += seconds
        }
    }

    public var glReadinessStallCount: Int {
        lock.sync { _glReadinessStallCount }
    }

    public var glReadinessStallTotalSeconds: Double {
        lock.sync { _glReadinessStallSeconds }
    }

    // MARK: - 异步交付的尾部等待

    /// 记录一次「异步交付后，消费者在读像素前等 GPU 写完」的耗时。
    ///
    /// 与 `gl-readiness-stall` 是两笔不同的账，不能合并：那一笔是**跨 API 边界**
    /// 逼出来的等待，消除它要改架构（9b.1/9b.2）；这一笔是 GPU 本身还没算完，
    /// 消除它只能让 GPU 更快或者让消费者晚点要。
    ///
    /// 它存在的直接理由是 `.deferred` 交付会把这段时间从 `chain` 里挪走。不单独记，
    /// `chain` 会凭空变好看，而变好看的部分恰恰是没有消失、只是换了地方的那部分。
    /// 两个数相加才可与 `.blocking` 时的 `chain` 比较；差值才是重叠真正省下的。
    public func recordDeferredDeliveryWait(seconds: Double) {
        signposter.emitEvent("deferred-delivery-wait",
                             "micros=\(Int(seconds * 1_000_000))")
        lock.sync {
            _deferredDeliveryWaitCount += 1
            _deferredDeliveryWaitSeconds += seconds
        }
    }

    // MARK: - 共享 queue 误用

    /// 宿主声明注入的 queue 独占，但观测到命令缓冲在队列里明显等待过。
    func recordSuspectedSharedQueue(queueWaitSeconds: Double) {
        signposter.emitEvent("suspected-shared-queue",
                             "waitMicros=\(Int(queueWaitSeconds * 1_000_000))")
        lock.sync { _suspectedSharedQueueCount += 1 }
    }

    public var suspectedSharedQueueCount: Int {
        lock.sync { _suspectedSharedQueueCount }
    }

    // MARK: - 帧池

    /// 占用超出初始池深、不得不新分配。说明 Sink 的声明值偏小，或下游出现了积压。
    func recordFramePoolExpansion(inUseFrames: Int, initialDepth: Int) {
        signposter.emitEvent("frame-pool-expansion",
                             "inUse=\(inUseFrames) initialDepth=\(initialDepth)")
        lock.sync { _framePoolExpansionCount += 1 }
    }

    public var framePoolExpansionCount: Int {
        lock.sync { _framePoolExpansionCount }
    }

    /// 某个 Sink 的实际积压超过了它声明的持有帧数。声明是提示不是约束，
    /// 但超出必须可见——否则「哪个消费者在吃帧」在线上无从回答。
    func recordSinkDeclarationBreach(sinkName: String, declared: Int, observed: Int) {
        signposter.emitEvent("sink-declaration-breach",
                             "sink=\(sinkName, privacy: .public) declared=\(declared) observed=\(observed)")
        lock.sync { _sinkDeclarationBreachCount += 1 }
    }

    public var sinkDeclarationBreachCount: Int {
        lock.sync { _sinkDeclarationBreachCount }
    }

    // MARK: - 丢帧

    func recordDroppedFrame(reason: StaticString) {
        signposter.emitEvent("frame-dropped", "reason=\(reason)")
        lock.sync { _droppedFrameCount += 1 }
    }

    /// 具体到 Sink 的丢帧。用于回答线上「哪个消费者在吃帧」。
    func recordDroppedFrame(sinkName: String, reason: StaticString) {
        signposter.emitEvent("frame-dropped", "sink=\(sinkName, privacy: .public) reason=\(reason)")
        lock.sync { _droppedFrameCount += 1 }
    }

    public var droppedFrameCount: Int {
        lock.sync { _droppedFrameCount }
    }

    // MARK: - 一次性读出

    /// 某一刻的全部计数。
    ///
    /// 逐个读上面那些公开属性也能拿到同样的数字，但那是九次独立加锁——真机上处理链正在跑，
    /// 九次之间会插进若干帧，读到的是拼自不同时刻的一组数。`outputTargetFallbackRatio`
    /// 这类要两个计数相除才成立的判据因而会失真。本类型一次加锁取全，比值可信。
    public struct Snapshot: Sendable, CustomStringConvertible {
        public let glBackendFrames: Int
        public let glReadbackRoundTrips: Int
        public let glOutputTargetFallbacks: Int
        public let glReadinessStalls: Int
        public let glReadinessStallSeconds: Double
        public let deferredDeliveryWaits: Int
        public let deferredDeliveryWaitSeconds: Double
        public let suspectedSharedQueues: Int
        public let framePoolExpansions: Int
        public let sinkDeclarationBreaches: Int
        public let droppedFrames: Int
        public let landmarkDetections: Int
        public let landmarkDetectionSeconds: Double
        public let landmarkHits: Int
        public let landmarkExtrapolatedFrames: Int
        public let landmarkMissFrames: Int

        /// 单次检测的平均耗时，毫秒。这是从处理链上摘掉的那笔开销的大小。
        public var landmarkDetectionAverageMilliseconds: Double {
            guard landmarkDetections > 0 else { return 0 }
            return landmarkDetectionSeconds / Double(landmarkDetections) * 1000
        }

        /// 走了 GL 美颜的帧里，没能渲染进调用方所给输出帧的比例。
        ///
        /// 零拷贝输出生效时恒为 0。非 0 意味着这些帧各多了一次全帧拷贝，且重新落回
        /// SDK 环形池「持有不得超过 2 帧」的窗口约束——后者才是撕裂的来源。
        public var outputTargetFallbackRatio: Double {
            guard glBackendFrames > 0 else { return 0 }
            return Double(glOutputTargetFallbacks) / Double(glBackendFrames)
        }

        public var description: String {
            func row(_ name: String, _ value: String, _ note: String = "") -> String {
                let padded = name.padding(toLength: 26, withPad: " ", startingAt: 0)
                let number = value.count < 8
                    ? String(repeating: " ", count: 8 - value.count) + value
                    : value
                return note.isEmpty ? "  \(padded)\(number)" : "  \(padded)\(number)   ← \(note)"
            }
            return """
            PipelineDiagnostics（进程启动以来累计；分场景取数前先 resetCounters()）
            \(row("gl-backend-frame", "\(glBackendFrames)"))
            \(row("gl-output-target-fallback", "\(glOutputTargetFallbacks)", "须为 0，否则每帧多一次全帧拷贝"))
            \(row("gl-readback-roundtrip", "\(glReadbackRoundTrips)", "须为 0，否则 GL 输出仍在 CPU 回读"))
            \(row("gl-readiness-stall", "\(glReadinessStalls)", String(format: "累计 %.3f s", glReadinessStallSeconds)))
            \(row("deferred-delivery-wait", "\(deferredDeliveryWaits)", String(format: "累计 %.3f s", deferredDeliveryWaitSeconds)))
            \(row("frame-pool-expansion", "\(framePoolExpansions)"))
            \(row("sink-declaration-breach", "\(sinkDeclarationBreaches)"))
            \(row("frame-dropped", "\(droppedFrames)"))
            \(row("suspected-shared-queue", "\(suspectedSharedQueues)"))
            \(row("fallback-ratio", String(format: "%.2f%%", outputTargetFallbackRatio * 100)))
            \(row("landmark-detect", "\(landmarkDetections)", String(format: "均 %.1f ms／命中 %d", landmarkDetectionAverageMilliseconds, landmarkHits)))
            \(row("landmark-extrapolated", "\(landmarkExtrapolatedFrames)"))
            \(row("landmark-miss", "\(landmarkMissFrames)"))
            """
        }
    }

    /// 取一份一致的快照。
    ///
    /// 真机排查时 `po PipelineDiagnostics.shared.snapshot` 一条命令看全部计数，
    /// 不必逐个 `po`——宿主里没有任何地方读这些计数器，lldb 与 Instruments 的
    /// signpost 是仅有的两个出口。
    public var snapshot: Snapshot {
        lock.sync {
            Snapshot(glBackendFrames: _glBackendFrameCount,
                     glReadbackRoundTrips: _glReadbackRoundTripCount,
                     glOutputTargetFallbacks: _glOutputTargetFallbackCount,
                     glReadinessStalls: _glReadinessStallCount,
                     glReadinessStallSeconds: _glReadinessStallSeconds,
                     deferredDeliveryWaits: _deferredDeliveryWaitCount,
                     deferredDeliveryWaitSeconds: _deferredDeliveryWaitSeconds,
                     suspectedSharedQueues: _suspectedSharedQueueCount,
                     framePoolExpansions: _framePoolExpansionCount,
                     sinkDeclarationBreaches: _sinkDeclarationBreachCount,
                     droppedFrames: _droppedFrameCount,
                     landmarkDetections: _landmarkDetectionCount,
                     landmarkDetectionSeconds: _landmarkDetectionSeconds,
                     landmarkHits: _landmarkHitCount,
                     landmarkExtrapolatedFrames: _landmarkExtrapolatedFrameCount,
                     landmarkMissFrames: _landmarkMissFrameCount)
        }
    }

    // MARK: -

    public func resetCounters() {
        lock.sync {
            _glReadinessStallCount = 0
            _glReadinessStallSeconds = 0
            _deferredDeliveryWaitCount = 0
            _deferredDeliveryWaitSeconds = 0
            _suspectedSharedQueueCount = 0
            _framePoolExpansionCount = 0
            _sinkDeclarationBreachCount = 0
            _droppedFrameCount = 0
            _glBackendFrameCount = 0
            _glReadbackRoundTripCount = 0
            _glOutputTargetFallbackCount = 0
            _landmarkDetectionCount = 0
            _landmarkDetectionSeconds = 0
            _landmarkHitCount = 0
            _landmarkExtrapolatedFrameCount = 0
            _landmarkMissFrameCount = 0
        }
    }
}
