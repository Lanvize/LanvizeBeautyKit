import Foundation
import gpupixel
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
