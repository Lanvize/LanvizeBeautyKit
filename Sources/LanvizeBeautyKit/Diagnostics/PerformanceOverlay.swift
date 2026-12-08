import LanvizeGLBeauty
import UIKit

/// 屏上性能指标。
///
/// 为什么需要它：两条链路的差别在 720p/30fps 的预览上**肉眼看不出来**。帧率被相机的
/// 30fps 钉住（每帧预算 33ms），而处理只用掉约 12ms，省掉的两趟 CPU 转换落在剩下的
/// 21ms 空闲里。真正会动的是 `cpu` 那一行——此前只能靠 Instruments 取，而 Instruments
/// 取不到「按下开关的同时看两个数怎么变」。
///
/// 内存同理但更麻烦：`mem`（进程 `phys_footprint`）**不能用来对比配置**，它是摊子的
/// 高水位而非当前需求量。可差分的那个数是 `pool` 那一行，见它旁边的说明。
///
/// 挂在 window 上而非某个 `UIViewController`：一个挂点覆盖首页、编辑器与任何后续页面，
/// 且不随页面切换消失。永不接收触摸。
@MainActor
final class PerformanceOverlay {

    static let shared = PerformanceOverlay()

    /// 刷新周期。0.5s 是权衡：再快则 CPU 那个差分区间太短、数字抖得没法读，
    /// 再慢则开关按下后要等太久才看到变化。
    private static let refreshInterval: TimeInterval = 0.5

    /// 与 window 安全区顶部的距离。编辑器顶栏是 `safeAreaTop + 64 + 44`，
    /// 差 8pt 落在它下沿之外，故 HUD 不会压住任何控件。
    private static let topOffset: CGFloat = 116
    private static let leadingInset: CGFloat = 12

    private var hostView: PerformanceOverlayView?
    private var timer: Timer?

    private init() {}

    func setEnabled(_ enabled: Bool) {
        guard enabled else {
            timer?.invalidate()
            timer = nil
            hostView?.removeFromSuperview()
            hostView = nil
            return
        }
        guard timer == nil else { return }

        // 样本清一次：开着 HUD 之前累的耗时属于「没人在看」的时段，
        // 留着会让刚打开的那几秒显示一个陈旧的平均值。
        PerformanceSampler.shared.resetSamples()

        // 挂载放在每个 tick 里做而不是这里一次性做：开关可能在 window 存在之前就被拨过
        // （启动时按持久化值恢复），window 也可能被宿主换掉。让它自愈比判断时机可靠。
        let timer = Timer(timeInterval: Self.refreshInterval, repeats: true) { _ in
            Task { @MainActor in PerformanceOverlay.shared.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    private func tick() {
        guard let view = attachedView() else { return }
        view.update(text: Self.format(PerformanceSampler.shared.read()))
    }

    private func attachedView() -> PerformanceOverlayView? {
        if let hostView, let window = hostView.superview as? UIWindow {
            // 每 tick 提一次最前。宿主以 `fullScreenCover` 呈现编辑器时，呈现容器是
            // window 的**后加**子视图，会盖住先挂上的 HUD。视图自身的 zPosition 压得住
            // 大多数情形，这一步兜住那些自己也调 zPosition 的容器。
            window.bringSubviewToFront(hostView)
            return hostView
        }
        guard let window = Self.activeWindow() else { return nil }

        let view = PerformanceOverlayView()
        window.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: window.safeAreaLayoutGuide.leadingAnchor,
                                          constant: Self.leadingInset),
            view.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor,
                                      constant: Self.topOffset),
        ])
        hostView = view
        return view
    }

    private static func activeWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }

    // MARK: - 排版

    private static func format(_ reading: PerformanceReading) -> String {
        /// 标签一律用 ASCII。等宽字体下中文是双宽字形，而 `padding(toLength:)` 数的是字符数，
        /// 两者混在同一列里对不齐。中文只出现在无需对齐的首行。
        /// `padding(toLength:)` 在字符串更长时会**截断**，故超宽的值改为补两格。
        func column(_ text: String, width: Int) -> String {
            text.count >= width
                ? text + "  "
                : text.padding(toLength: width, withPad: " ", startingAt: 0)
        }
        func row(_ label: String, _ value: String, _ tail: String = "") -> String {
            let head = column(label, width: 9)
            return tail.isEmpty ? head + value : head + column(value, width: 10) + tail
        }

        let chain = reading.mode == .texture ? "纹理链路" : "Buffer 链路"
        var header = chain
        if reading.width > 0 {
            header += "  \(reading.width)×\(reading.height)"
        }
        if reading.virtualBackgroundActive {
            // 标出来是因为开着虚拟背景时两条链的 chain 耗时不同源：buffer 链路的
            // CoreImage 合成在链外异步跑、不计入，纹理链路的 Metal 合成编在链内。
            header += "  [VB 开·耗时不可比]"
        }

        let stalled = (reading.secondsSinceLastFrame ?? .greatestFiniteMagnitude) > 1
        let fps = stalled ? "无帧" : String(format: "%.1f", reading.fps)

        let diagnostics = reading.diagnostics
        var lines = [header, row("fps", fps)]

        if reading.chainSampleCount > 0 {
            lines.append(row("chain",
                             String(format: "%.1fms", reading.chainMeanMs),
                             String(format: "p95 %.1fms", reading.chainP95Ms)))
        } else {
            lines.append(row("chain", "未过链"))
        }

        lines.append(row("cpu",
                         reading.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "—",
                         reading.memoryMB.map { String(format: "mem %.0fMB", $0) } ?? ""))
        // 带上分母 `glBackendFrames`：两个分子为 0 有两种成因——零拷贝生效，或 GL 美颜
        // 压根没跑（美颜总开关关着时 `GLBeautyPipeline` 不构造 `GLBeautyProcessor`，
        // 两个计数恒为 0）。没有分母就分不清这两种 0，而它也无法从别处推断：`chain`
        // 记在 `run` 的 defer 里，中途抛错返回 nil 的帧同样计时。
        //
        // 这两行是**进程累计**值，与上面的窗口值口径不同：同一次运行里拨过开关的话，
        // 它们混着拨动之前的历史。标签上的 `*` 与末行的图例就是这个提示。
        // 要取只属于当前配置的数，先调 `LanvizeBeauty.resetDiagnostics()`（设置页有按钮）。
        let glFrames = diagnostics.glBackendFrames
        lines.append(row("fallback*", "\(diagnostics.glOutputTargetFallbacks)/\(glFrames)",
                         "readback \(diagnostics.glReadbackRoundTrips)/\(glFrames)"))
        lines.append(row("drop*", "\(diagnostics.droppedFrames)"))
        // 跨 API 停顿：Metal 写完归一化产物、GL 要读它，而 iOS 上这两套驱动之间没有
        // 可表达的 GPU 侧依赖，只能 CPU 阻塞。此前这一行没有，不是因为没有停顿，
        // 而是因为活路径绕过了 readiness 体系直接裸等——花掉的时间无处可读。
        //
        // 均值就是 9b.1/9b.2（给 gpupixel 加 NV12 双平面纹理入口，跨界 2 次降到 1 次）
        // 能省下来的上界。它为 0 的合法情形只有一种：入口已是 BGRA，压根不需要归一化，
        // 蓝京就是这样。QuickVO 上读到 0 说明纹理链路没在跑。
        if diagnostics.glReadinessStalls > 0 {
            let meanMs = diagnostics.glReadinessStallSeconds
                / Double(diagnostics.glReadinessStalls) * 1000
            lines.append(row("xapi*",
                             String(format: "%.2fms", meanMs),
                             "\(diagnostics.glReadinessStalls) 次"
                                + String(format: " 累计 %.1fs", diagnostics.glReadinessStallSeconds)))
        }
        // 帧池占用。这一行存在的理由是上面 `mem` 那个数**没法用来对比配置**：
        // `phys_footprint` 是进程摊子的高水位，拨开关不归还、一次性事件留下不回落的台阶，
        // 读到的值取决于此前碰过什么。本行只算本链路自己分配的帧，随 teardown 归零。
        //
        // 三个数各自回答一个问题：
        //   份数   —— 按尺寸缓存了几份池。运动自适应分辨率会让它变成 2，常驻随之翻倍，
        //             那正是「纹理链路更费内存」的主要来源。
        //   在用   —— 在用帧数 / 池深。稳态下应远低于池深。
        //   扩容   —— **大于 0 即某个 Sink 的声明帧数定小了**，此前只能靠 Instruments 猜。
        //
        // buffer 链路不用帧池，这一行会整行消失——与 `face` 同样的设计：行在不在
        // 本身就是「此刻走的是哪条」的判据。
        if reading.framePool.poolCount > 0 {
            let pool = reading.framePool
            lines.append(row("pool",
                             String(format: "%.1fMB", pool.residentMB),
                             "\(pool.poolCount) 份 在用 \(pool.inUseFrames)/\(pool.capacityFrames)"
                                + " 扩容 \(pool.expansionCount)"))
        }
        // 检测异步化之后它的耗时不再落在 `chain` 里——那正是目的，但也意味着这里是
        // 「摘掉的那笔开销有多大」唯一能看见的地方。均值即单次推理耗时。
        //
        // 全部取**窗口值**而非 `diagnostics` 的累计值：累计值跨越了开关的每一次拨动，
        // 关掉异步后这一行仍会挂着拨动前的历史不走，看着像还在检测。窗口空了行就消失，
        // 那才是「此刻没在异步检测」的正确表示。
        //
        // `/s` 是这一行最该盯的数：它是 `detectionsPerSecond` 的实测值。低于配置值说明
        // 节流与帧节拍拍频了，而检测间隔一旦超过外推上限，效果就会周期性地停顿或闪灭。
        if reading.landmarkSampleCount > 0 {
            lines.append(row("face",
                             String(format: "%.1fms", reading.landmarkMeanMs),
                             String(format: "%.1f/s 命中 %.0f%% 外推 %.0f%%",
                                    reading.landmarkDetectionsPerSecond,
                                    reading.landmarkHitRate * 100,
                                    reading.landmarkExtrapolatedRate * 100)))
        }

        lines.append("* 进程累计，其余为窗口值")

        return lines.joined(separator: "\n")
    }
}

private final class PerformanceOverlayView: UIView {

    private let label = UILabel()

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // 不透明底：叠在预览画面上，半透明会让白字在亮部糊掉。
        backgroundColor = UIColor.black.withAlphaComponent(0.78)
        layer.cornerRadius = 6
        layer.masksToBounds = true
        // 压在同级的呈现容器之上，见 `attachedView()`。
        layer.zPosition = 1000
        // HUD 压在预览上，任何触摸都必须穿过去交给下面的控件。
        isUserInteractionEnabled = false

        label.translatesAutoresizingMaskIntoConstraints = false
        label.numberOfLines = 0
        label.textColor = .white
        // 等宽数字：否则每次刷新数字宽度变化会让整块布局左右跳。
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        addSubview(label)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(text: String) {
        label.text = text
    }
}

/// HUD 开关的持久化。与链路开关同构，好让两者在设置页上行为一致。
enum PerformanceOverlaySettings {

    private static let storageKey = "com.lanvize.video.performanceOverlay"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: storageKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: storageKey)
            Task { @MainActor in PerformanceOverlay.shared.setEnabled(newValue) }
        }
    }

    /// 按持久化值恢复。挂载本身会自愈重试，故此时没有 window 也无妨。
    static func restore() {
        let enabled = isEnabled
        Task { @MainActor in PerformanceOverlay.shared.setEnabled(enabled) }
    }
}
