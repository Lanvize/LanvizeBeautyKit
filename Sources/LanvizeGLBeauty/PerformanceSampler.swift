import Darwin
import Foundation
import LanvizeVideoCore
import QuartzCore

/// 一次取齐的性能读数。
public struct PerformanceReading: Sendable {
    /// 这些数字属于哪条链路。切链路时样本会清空，故读数与链路恒一致。
    public let mode: VideoPipelineMode
    /// 上屏帧率。
    public let fps: Double
    /// 处理链自身耗时（不含上屏），毫秒。
    public let chainMeanMs: Double
    public let chainP95Ms: Double
    public let chainSampleCount: Int
    /// 进程 CPU 占用，`100` = 一个核跑满。取不到时为 `nil`。
    public let cpuPercent: Double?
    /// 物理内存占用（`phys_footprint`），MB。
    public let memoryMB: Double?
    public let width: Int
    public let height: Int
    /// 本帧是否开着虚拟背景。**读数能否跨链路对比全看它**——buffer 链路的 CoreImage
    /// 合成在链外异步跑、不计入 `chainMeanMs`，而纹理链路的 Metal 合成编在链内。
    /// 开着虚拟背景时两条链的耗时不同源，比较无意义。
    public let virtualBackgroundActive: Bool
    /// 距最近一帧上屏的秒数。用来区分「稳定 0 fps」与「压根没在出画」。
    public let secondsSinceLastFrame: Double?
    /// 窗口内的关键点检测次数。为 0 即「此刻没有在异步检测」——
    /// 开关关掉、切到 buffer 链路、或美颜没开，三种情况都会归零。
    public let landmarkSampleCount: Int
    /// 窗口内的检测频率，次/秒。这是 `detectionsPerSecond` 配置的实测值。
    public let landmarkDetectionsPerSecond: Double
    /// 窗口内单次推理的平均耗时，毫秒。
    public let landmarkMeanMs: Double
    /// 窗口内检出人脸的比例。
    public let landmarkHitRate: Double
    /// 窗口内取到外推坐标的帧占比。
    ///
    /// **高才是健康的**：外推本就该覆盖两次检测之间的全部帧。超出外推上限的帧走的是
    /// 「停在原地」而**不计入**这个比例，所以偏低恰恰说明有帧越界冻住了——
    /// 通常与检测频率低于配置值同源。
    public let landmarkExtrapolatedRate: Double
    /// **进程累计**计数。与上面那些窗口值口径不同：它跨越了开关的每一次拨动，
    /// 只适合看 fallback / readback 这类「一次都不该发生」的硬判据。
    public let diagnostics: PipelineDiagnostics.Snapshot
    /// 纹理链路当前持有的帧池占用。切到 buffer 链路后为零——那条链不用帧池。
    ///
    /// 与 `memoryMB` 的关系是「可归因的那一部分 vs 进程总量」，见 `FramePoolFootprint`。
    /// 这个数才是能用来对比配置的：它随 `teardown()` 归零，而 `memoryMB` 不会。
    public let framePool: FramePoolFootprint
}

/// 逐帧性能采样。
///
/// 存在的理由是那两条链路的差别**在屏幕上看不出来**：720p/30fps 下每帧预算 33ms，
/// 处理只用掉约 12ms，省掉的两趟 CPU 转换落在剩下的 21ms 空闲里——帧率与体感都不会变，
/// 因为帧率被相机的 30fps 钉住，而不是被处理耗时钉住。
///
/// 真正会动的是 **CPU 占用**（每帧 2–3ms 的 libyuv 折合持续吃掉一个核的 6–9%）与随之而来的
/// 功耗，而这两个数此前只能靠 Instruments 取。本类是它们在 App 内的出口。
///
/// 线程：`record*` 由处理队列与主线程调用，全部加锁；`read()` 由 HUD 在主线程调用。
public final class PerformanceSampler: @unchecked Sendable {

    public static let shared = PerformanceSampler()

    /// 帧率窗口。按秒而非按帧数：帧数窗口在低帧率下会拉得很长，而那时最需要的恰恰是
    /// 「现在多少帧」，不是「过去 60 帧平均多少帧」。代价是启动后头 2 秒偏低。
    private static let frameWindowSeconds: CFTimeInterval = 2
    /// 耗时样本上限。30fps 下约合 4 秒：够 p95 有意义，又不至于让切链路前的旧样本
    /// 长期拖着新数字（切链路本身也会清空，这里是二重保险）。
    private static let durationCapacity = 120
    /// 关键点读数的窗口。必须按秒——这一组要读的核心指标是**频率**，
    /// 按样本数取窗口会让频率的分母恒等于窗口本身，永远算不出实际频率。
    /// 取 4 秒：15/s 下约 60 个样本，够稳，又能在拨开关后一两秒内跟上。
    private static let landmarkWindowSeconds: CFTimeInterval = 4
    /// HUD 关掉时 `read()` 不会被调用，窗口也就没人裁剪。这个上限保证数组不会无界增长。
    private static let landmarkCapacity = 512

    private struct LandmarkDetection {
        let at: CFTimeInterval
        let milliseconds: Double
        let hit: Bool
    }

    private let lock = NSLock()
    private var frameTimestamps: [CFTimeInterval] = []
    private var chainDurationsMs: [Double] = []
    private var landmarkDetections: [LandmarkDetection] = []
    private var landmarkFrameTimestamps: [CFTimeInterval] = []
    private var landmarkExtrapolatedTimestamps: [CFTimeInterval] = []
    private var lastWidth = 0
    private var lastHeight = 0
    private var lastFrameTimestamp: CFTimeInterval?
    private var virtualBackgroundActive = false
    private var framePool = FramePoolFootprint.zero

    private var lastCPUSeconds: Double?
    private var lastCPUWallClock: CFTimeInterval?
    private var lastCPUPercent: Double?

    private var sampledMode = VideoPipeline.mode

    private init() {}

    // MARK: - 采样

    /// 记一次处理链耗时。由两条链路各自的入口调用，因此**恒等于该链路自身的成本**，
    /// 不含上屏、不含调用方的降采样。
    public func recordChainDuration(milliseconds: Double) {
        lock.lock()
        chainDurationsMs.append(milliseconds)
        if chainDurationsMs.count > Self.durationCapacity {
            chainDurationsMs.removeFirst(chainDurationsMs.count - Self.durationCapacity)
        }
        lock.unlock()
    }

    /// 记一帧上屏。帧率与分辨率取自这里而非处理链：无效果快路径不过链，但照样出画，
    /// 从链上取会把「关掉美颜」误报成 0 fps。
    public func recordDisplayedFrame(width: Int, height: Int, virtualBackground: Bool) {
        let now = CACurrentMediaTime()
        lock.lock()
        frameTimestamps.append(now)
        lastFrameTimestamp = now
        lastWidth = width
        lastHeight = height
        virtualBackgroundActive = virtualBackground
        lock.unlock()
    }

    /// 记一次关键点推理。检测改由 SDK 在处理帧时同步完成，这条窗口不再有写入方。
    ///
    /// 与 `PipelineDiagnostics` 那份累计计数并存而非取代：累计值供 signpost 与 lldb，
    /// 这份窗口值供 HUD。同一进程里来回拨开关时，只有窗口值能反映当前配置。
    public func recordLandmarkDetection(milliseconds: Double, foundFace: Bool) {
        let now = CACurrentMediaTime()
        lock.lock()
        landmarkDetections.append(
            LandmarkDetection(at: now, milliseconds: milliseconds, hit: foundFace))
        Self.cap(&landmarkDetections)
        lock.unlock()
    }

    /// 记一帧「向检测服务取过点」。`extrapolated` 表示这一帧拿到的是外推坐标。
    public func recordLandmarkFrame(extrapolated: Bool) {
        let now = CACurrentMediaTime()
        lock.lock()
        landmarkFrameTimestamps.append(now)
        Self.cap(&landmarkFrameTimestamps)
        if extrapolated {
            landmarkExtrapolatedTimestamps.append(now)
            Self.cap(&landmarkExtrapolatedTimestamps)
        }
        lock.unlock()
    }

    /// 记一次帧池占用。由 `GLBeautyPipeline` 约每秒推一次，而不是由 HUD 反向去取——
    /// 取那个数要拿处理链的锁，HUD 在主线程上，等一次 `run` 就是一次可见的卡顿。
    public func recordFramePoolFootprint(_ footprint: FramePoolFootprint) {
        lock.lock()
        framePool = footprint
        lock.unlock()
    }

    private static func cap<T>(_ array: inout [T]) {
        if array.count > landmarkCapacity {
            array.removeFirst(array.count - landmarkCapacity)
        }
    }

    // MARK: - 读取

    public func read() -> PerformanceReading {
        let now = CACurrentMediaTime()
        let mode = VideoPipeline.mode
        let cpu = Self.processCPUSeconds()

        lock.lock()
        if mode != sampledMode {
            // 切了链路：旧样本不属于新链路，留着只会让两条链的数字混在一起。
            sampledMode = mode
            frameTimestamps.removeAll(keepingCapacity: true)
            chainDurationsMs.removeAll(keepingCapacity: true)
            landmarkDetections.removeAll(keepingCapacity: true)
            landmarkFrameTimestamps.removeAll(keepingCapacity: true)
            landmarkExtrapolatedTimestamps.removeAll(keepingCapacity: true)
            // `teardown()` 已经会归零，这里是二重保险：切到 buffer 后若没有新帧到来
            // （场景暂停、相机停了），`reconcileIfNeeded` 不会跑，teardown 也就不会发生，
            // 于是旧占用会一直挂着。
            framePool = .zero
        }
        Self.prune(&frameTimestamps, before: now - Self.frameWindowSeconds, at: { $0 })
        let landmarkWindowStart = now - Self.landmarkWindowSeconds
        Self.prune(&landmarkDetections, before: landmarkWindowStart, at: { $0.at })
        Self.prune(&landmarkFrameTimestamps, before: landmarkWindowStart, at: { $0 })
        Self.prune(&landmarkExtrapolatedTimestamps, before: landmarkWindowStart, at: { $0 })

        if let cpu {
            if let lastSeconds = lastCPUSeconds, let lastWall = lastCPUWallClock, now > lastWall {
                lastCPUPercent = (cpu - lastSeconds) / (now - lastWall) * 100
            }
            lastCPUSeconds = cpu
            lastCPUWallClock = now
        }

        let frameCount = frameTimestamps.count
        let durations = chainDurationsMs
        let detections = landmarkDetections
        let landmarkFrames = landmarkFrameTimestamps.count
        let extrapolatedFrames = landmarkExtrapolatedTimestamps.count
        let width = lastWidth
        let height = lastHeight
        let lastFrame = lastFrameTimestamp
        let vbActive = virtualBackgroundActive
        let cpuPercent = lastCPUPercent
        let poolFootprint = framePool
        lock.unlock()

        let sorted = durations.sorted()
        // 频率的分母用**实际跨度**而不是窗口长度：刚拨开开关时样本只铺满窗口的一小段，
        // 除以整个窗口会把频率报得偏低，恰好与这一组要排查的症状同形，容易误判。
        let landmarkSpan = detections.count >= 2
            ? max(detections[detections.count - 1].at - detections[0].at, .leastNonzeroMagnitude)
            : Self.landmarkWindowSeconds
        return PerformanceReading(
            mode: mode,
            fps: Double(frameCount) / Self.frameWindowSeconds,
            chainMeanMs: durations.isEmpty ? 0 : durations.reduce(0, +) / Double(durations.count),
            chainP95Ms: Self.percentile(0.95, of: sorted),
            chainSampleCount: durations.count,
            cpuPercent: cpuPercent,
            memoryMB: Self.physicalFootprintMB(),
            width: width,
            height: height,
            virtualBackgroundActive: vbActive,
            secondsSinceLastFrame: lastFrame.map { now - $0 },
            landmarkSampleCount: detections.count,
            // n 个样本之间只有 n−1 个间隔。用 n 会把频率系统性地高估，
            // 而这一行存在的意义就是判定「实测频率是否等于配置值」。
            landmarkDetectionsPerSecond: detections.count >= 2
                ? Double(detections.count - 1) / landmarkSpan
                : 0,
            landmarkMeanMs: detections.isEmpty
                ? 0
                : detections.reduce(0) { $0 + $1.milliseconds } / Double(detections.count),
            landmarkHitRate: detections.isEmpty
                ? 0
                : Double(detections.filter(\.hit).count) / Double(detections.count),
            landmarkExtrapolatedRate: landmarkFrames == 0
                ? 0
                : Double(extrapolatedFrames) / Double(landmarkFrames),
            diagnostics: PipelineDiagnostics.shared.snapshot,
            framePool: poolFootprint
        )
    }

    /// 清空全部窗口样本。累计计数不动——它们归 `PipelineDiagnostics` 管，
    /// 由 `LanvizeBeauty.resetDiagnostics()` 一并清。
    public func resetSamples() {
        lock.lock()
        frameTimestamps.removeAll(keepingCapacity: true)
        chainDurationsMs.removeAll(keepingCapacity: true)
        landmarkDetections.removeAll(keepingCapacity: true)
        landmarkFrameTimestamps.removeAll(keepingCapacity: true)
        landmarkExtrapolatedTimestamps.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    // MARK: - 统计

    /// 丢弃窗口起点之前的样本。数组按时间递增，故首个落在窗口内的下标即分界点。
    private static func prune<T>(_ array: inout [T],
                                 before windowStart: CFTimeInterval,
                                 at timestamp: (T) -> CFTimeInterval) {
        if let firstKept = array.firstIndex(where: { timestamp($0) >= windowStart }) {
            if firstKept > 0 { array.removeFirst(firstKept) }
        } else {
            array.removeAll(keepingCapacity: true)
        }
    }

    /// 最近秩法，不插值。与 `ReplayMetrics.Distribution.percentile` 同口径，
    /// 好让 HUD 上看到的 p95 与离线回放报告里的可直接对照。
    private static func percentile(_ fraction: Double, of sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((fraction * Double(sorted.count)).rounded(.up)) - 1
        return sorted[min(max(rank, 0), sorted.count - 1)]
    }

    // MARK: - 进程指标

    /// 进程累计 CPU 时间，秒。
    ///
    /// 两个 flavor 都要取：`MACH_TASK_BASIC_INFO` 只含**已退出线程**的累计，
    /// 在途线程的时间在 `TASK_THREAD_TIMES_INFO` 里。只取一个会漏掉一大半——
    /// 而处理链正好跑在长命线程上。
    private static func processCPUSeconds() -> Double? {
        func seconds(_ value: time_value_t) -> Double {
            Double(value.seconds) + Double(value.microseconds) / 1_000_000
        }

        var basic = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
        )
        let basicResult = withUnsafeMutablePointer(to: &basic) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &basicCount)
            }
        }
        guard basicResult == KERN_SUCCESS else { return nil }

        var times = task_thread_times_info()
        var timesCount = mach_msg_type_number_t(
            MemoryLayout<task_thread_times_info>.size / MemoryLayout<natural_t>.size
        )
        let timesResult = withUnsafeMutablePointer(to: &times) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(timesCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), $0, &timesCount)
            }
        }
        guard timesResult == KERN_SUCCESS else { return nil }

        return seconds(basic.user_time) + seconds(basic.system_time)
            + seconds(times.user_time) + seconds(times.system_time)
    }

    /// 取 `phys_footprint` 而非 `resident_size`：前者是 Xcode 内存表与 Jetsam
    /// 判定用的那个数，后者会把已回收但未归还的页算进来，看着虚高。
    private static func physicalFootprintMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / (1024 * 1024)
    }
}
