// LanvizeBeautyKit
// 两个 App（WebRTCDemo / LanjingBeautyFliter）共享的美颜模块。
//
// 命门约定：gpupixel 在整个依赖图中只被本包声明一次（见 Package.swift），
// 宿主 App 通过 `import LanvizeBeautyKit` 即可拿到 SDK 符号，无需再单独引用 gpupixel，
// 从而保证 `FilterEngine.engine` 为唯一全局单例。

@_exported import gpupixel
@_exported import SVProgressHUD
