import Foundation
import LanvizeGLBeauty
import LanvizeVideoCore
internal import gpupixel
import os.log

/// 共享美颜模块的公开入口（命名空间）。
public enum LanvizeBeauty {

    /// 鉴权就绪状态。
    public enum Readiness: Equatable, Sendable {
        case idle
        case authenticating
        case ready
        case failed(String)
    }

    private static let log = Logger(subsystem: "LanvizeBeautyKit", category: "bootstrap")
    private static let gate = BootstrapGate()
    private static let readyLock = NSLock()
    private static var _isReadySync = false

    /// 当前鉴权就绪状态（只读）。
    public static var readiness: Readiness {
        get async { await gate.snapshot() }
    }

    /// 是否已完成 bootstrap 且鉴权成功（同步快照，供入口契约检查）。
    public static var isReady: Bool {
        readyLock.lock()
        defer { readyLock.unlock() }
        return _isReadySync
    }

    /// 等待 bootstrap 完成并就绪。未 bootstrap 或鉴权失败时抛出错误。
    public static func awaitReady() async throws {
        try await gate.awaitReady()
    }

    /// 初始化 / 鉴权 gpupixel SDK 并预热渲染管线。
    ///
    /// 全依赖图中 gpupixel 只被本包声明一次，故此处的 `FilterEngine.engine` 与
    /// 宿主 AV 管线使用的是同一全局单例。
    ///
    /// - Parameters:
    ///   - licenseKey: 授权 Key。传 nil 时仅回退 `UserDefaults` 覆盖值（调试/运维用），
    ///     无覆盖值则鉴权失败。
    ///   - appID: 新版 SDK `create(key:appID:)` 所需 appID，必须由宿主传入。
    /// - Returns: 鉴权是否成功。
    @discardableResult
    public static func bootstrap(licenseKey: String? = nil, appID: String? = nil) async -> Bool {
        // 放在鉴权之前：HUD 与鉴权无关，而鉴权失败恰恰是想看它的时候。重复调用无副作用。
        PerformanceOverlaySettings.restore()

        if isReady {
            return FilterEngine.auth
        }

        let state = await gate.snapshot()
        if case .authenticating = state {
            do {
                try await gate.awaitReady()
                return FilterEngine.auth
            } catch {
                return false
            }
        }

        guard let key = licenseKey ?? GPUPixelConfig.overrideKey, !key.isEmpty else {
            await gate.markFailed("missing license key — call LanvizeBeauty.bootstrap(licenseKey:appID:)")
            readyLock.lock()
            _isReadySync = false
            readyLock.unlock()
            log.error("bootstrap failed: missing license key")
            return false
        }
        guard let id = appID, !id.isEmpty else {
            await gate.markFailed("missing appID — call LanvizeBeauty.bootstrap(licenseKey:appID:)")
            readyLock.lock()
            _isReadySync = false
            readyLock.unlock()
            log.error("bootstrap failed: missing appID")
            return false
        }

        await gate.markAuthenticating()
        readyLock.lock()
        _isReadySync = false
        readyLock.unlock()

        // Pulls this `.o` into the process. Static archives otherwise drop it.
        // QuickVO then finds `qv_beauty_v1_process` with `dlsym`; that C symbol
        // stays in the export trie because it is `public` and `@used`.
        QVBeauty.bindQuickVO()

        let ok = await FilterEngine.create(key: key, appID: id)

        #if DEBUG
        FilterEngine.setAuthDebugLog(true)
        FilterEngine.networkLoggingEnabled = true
        FilterEngine.logEnabled = true
        print("[LanvizeBeauty] bootstrap auth: \(ok)")
        #endif

        if ok {
            FilterEngine.engine.filterHandle.warmup()
            await gate.markReady()
            readyLock.lock()
            _isReadySync = true
            readyLock.unlock()
        } else {
            await gate.markFailed("FilterEngine.create returned false")
            readyLock.lock()
            _isReadySync = false
            readyLock.unlock()
            log.error("bootstrap failed: FilterEngine.create returned false")
        }
        return ok
    }

    /// 释放滤镜链上的 GPU 资源，保留鉴权。用于退出会话这类「短期内不会再处理帧」的时刻。
    ///
    /// 存在的理由是替掉宿主里那句 `FilterEngine.engine.filter.clear()`：为了那一句，
    /// Kit 曾把整个 gpupixel 模块 `@_exported` 出去，于是宿主也顺带拿到了
    /// `FilterEngine.engine` 的全部可变入口——包括足以让 Kit 自身状态与引擎脱节的那些。
    /// 一个具名函数换掉一整个模块的可见性，是这笔交换划算的地方。
    ///
    /// 不清鉴权：`FilterEngine.create` 走网络，退房重进房要为此再等一次握手，
    /// 而鉴权并不占 GPU 内存，没有清它的收益。
    public static func releaseResources() {
        FilterEngine.engine.filter.clear()
        LanvizeBeautyHost.forgetAppliedBackground()
    }

    /// 重置就绪状态（测试或切换凭证时使用）。不会清除已鉴权的 FilterEngine 单例。
    public static func reset() async {
        await gate.reset()
        readyLock.lock()
        _isReadySync = false
        readyLock.unlock()
    }

    /// 编辑器 / 材质等入口在 bootstrap 前被调用时的契约检查。
    @MainActor
    internal static func requireReady(source: String) {
        guard isReady else {
            #if DEBUG
            fatalError("call LanvizeBeauty.bootstrap first (\(source))")
            #else
            log.error("used before bootstrap (\(source))")
            return
            #endif
        }
    }

    /// 持久化 License Key 覆盖值（调试/运维），供下次 `bootstrap` 缺省兜底。
    public static func saveLicenseKeyOverride(_ key: String) {
        GPUPixelConfig.saveLicenseKeyOverride(key)
    }

    /// 逐帧处理是否走纹理链路。关闭即回到改造前的 buffer 链路（CPU 回读 + CoreImage 合成）。
    ///
    /// 提供它只为在同一台设备上取到可对比的性能与像素数据。**关闭状态不是可交付的配置**：
    /// buffer 链路带着改造前的已知缺陷（抠图忙碌时重发上一帧，表现为画面定格），
    /// 那是它本来的样子。取完数请拨回。
    ///
    /// 值持久化在 `UserDefaults`，跨启动保留。写入只改状态、不碰 GPU，可在主线程随手调用；
    /// 摘绑定与资源重建推迟到下一帧在处理队列上做，因而切换后的第一帧会偏慢。
    public static var isTexturePipelineEnabled: Bool {
        get { VideoPipeline.mode == .texture }
        set { VideoPipeline.setMode(newValue ? .texture : .buffer) }
    }

    /// 是否在屏上叠加性能指标（帧率、链路耗时、进程 CPU 与内存、零拷贝硬判据计数）。
    ///
    /// 配合 `isTexturePipelineEnabled` 使用。两条链路的差别在 720p/30fps 上**看不出来**：
    /// 帧率被相机钉在 30，而每帧 33ms 的预算只用掉约 12ms，省下的 CPU 转换落进空闲里。
    /// 会变的是 `cpu` 那一行——所以拨链路开关时该盯的是它，不是 fps。
    ///
    /// 值持久化在 `UserDefaults`，跨启动保留。叠加层挂在 window 上，不拦截触摸。
    public static var isPerformanceOverlayEnabled: Bool {
        get { PerformanceOverlaySettings.isEnabled }
        set { PerformanceOverlaySettings.isEnabled = newValue }
    }

    /// 把 HUD 上的累计计数与窗口样本一起清零。
    ///
    /// `fallback` / `readback` / `drop` 三行是**自进程启动**累加的，同一次运行里来回拨
    /// 链路时，它们混着拨动之前的历史，无法据此判断当前配置。取 A/B 数据前
    /// 调一次，读到的就只属于这一段。
    ///
    /// 窗口指标（`fps` / `chain` / `face`）本来就会在几秒内自行收敛，一并清只是让
    /// 拨动后的第一眼读数就是干净的。
    public static func resetDiagnostics() {
        PipelineDiagnostics.shared.resetCounters()
        PerformanceSampler.shared.resetSamples()
    }

    /// 本地导入贴纸是否需要走鉴权。默认 `false`（放行）。
    ///
    /// - `false`：本地导入贴纸可直接使用，不受服务端 `key` 鉴权限制。
    /// - `true`：本地导入贴纸走与服务端贴纸一致的鉴权路径（本地包通常无 `key`，会被判未授权）。
    public static var localStickerImportRequiresAuth: Bool {
        get { GPUPixelConfig.localStickerImportRequiresAuth }
        set { GPUPixelConfig.localStickerImportRequiresAuth = newValue }
    }

    /// 运行时开关鉴权调试日志（同时驱动 SDK 内核与 App 侧）。
    @MainActor
    public static func setAuthDebugLog(_ enabled: Bool) {
        BeautyAuthorizationService.shared.setDebugLog(enabled)
    }
}

// MARK: - Bootstrap gate

private actor BootstrapGate {
    private var readiness: LanvizeBeauty.Readiness = .idle
    private var waiters: [CheckedContinuation<Void, Error>] = []

    func snapshot() -> LanvizeBeauty.Readiness { readiness }

    func markAuthenticating() {
        readiness = .authenticating
    }

    func markReady() {
        readiness = .ready
        resumeWaiters()
    }

    func markFailed(_ message: String) {
        readiness = .failed(message)
        failWaiters(message)
    }

    func reset() {
        readiness = .idle
        failWaiters("reset")
    }

    func awaitReady() async throws {
        switch readiness {
        case .ready:
            return
        case .failed(let message):
            throw BootstrapError.notReady(message)
        case .idle:
            throw BootstrapError.notReady("call LanvizeBeauty.bootstrap first")
        case .authenticating:
            try await withCheckedThrowingContinuation { continuation in
                switch readiness {
                case .ready:
                    continuation.resume()
                case .failed(let message):
                    continuation.resume(throwing: BootstrapError.notReady(message))
                default:
                    waiters.append(continuation)
                }
            }
        }
    }

    private func resumeWaiters() {
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    private func failWaiters(_ message: String) {
        let pending = waiters
        waiters.removeAll()
        let error = BootstrapError.notReady(message)
        for continuation in pending {
            continuation.resume(throwing: error)
        }
    }
}

enum BootstrapError: LocalizedError {
    case notReady(String)

    var errorDescription: String? {
        switch self {
        case .notReady(let message):
            return message
        }
    }
}
