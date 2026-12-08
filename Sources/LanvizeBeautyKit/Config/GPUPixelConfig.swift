import Foundation

/// gpupixel 美颜 SDK 的鉴权凭证来源。
///
/// 共享包 **不内置** 任何消费者的 License Key / appID —— 凭证必须由宿主在运行时通过
/// `LanvizeBeauty.bootstrap(licenseKey:appID:)` 注入（Lanjing / Demo / 第三方各用自己的）。
/// 此处仅提供一个可选的 `UserDefaults` 覆盖通道（调试 / 运维用），作为 `bootstrap`
/// 缺省参数的兜底；它 **不** 充当「未 bootstrap 时的隐式默认值」。
enum GPUPixelConfig {
    /// UserDefaults 覆盖值键：设备上录入的 License Key 存于此处。
    static let overrideKeyDefaultsKey = "LB_gpupixel_license_key"

    /// UserDefaults 中录入的 License Key；未配置或为空时返回 nil（无硬编码默认）。
    static var overrideKey: String? {
        guard let v = UserDefaults.standard.string(forKey: overrideKeyDefaultsKey),
              !v.isEmpty else { return nil }
        return v
    }

    /// 持久化 License Key 覆盖值，供下一次 bootstrap 缺省兜底使用。
    static func saveLicenseKeyOverride(_ key: String) {
        UserDefaults.standard.set(key, forKey: overrideKeyDefaultsKey)
    }

    /// 本地导入贴纸是否需要走鉴权。
    ///
    /// 默认 `false`（放行）：本地导入贴纸无服务端语义 `key`，若强制鉴权会开箱即不可用。
    /// 置为 `true` 时，本地导入贴纸走与服务端贴纸一致的鉴权路径（本地包通常无 key，
    /// 会被判为未授权）。由接入方通过 `LanvizeBeauty.localStickerImportRequiresAuth` 设置。
    ///
    /// 使用 `nonisolated(unsafe)`：鉴权判定入口 `BeautyAuthorizationService.evaluate` 为
    /// `nonisolated`（可从任意上下文调用），需能在不 hop actor 的前提下读取本标志。
    /// 该标志仅为读多写少的策略开关，语义上容忍无锁访问。
    nonisolated(unsafe) static var localStickerImportRequiresAuth: Bool = false
}
