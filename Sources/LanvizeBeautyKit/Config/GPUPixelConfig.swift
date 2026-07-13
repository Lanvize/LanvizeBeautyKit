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
}
