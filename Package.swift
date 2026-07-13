// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LanvizeBeautyKit",
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(
            name: "LanvizeBeautyKit",
            targets: ["LanvizeBeautyKit"]
        ),
    ],
    dependencies: [
        // 全依赖图中 gpupixel 的唯一声明点（命门）：宿主 App 不得再单独声明另一条路径。
        // 未来发布到 git 时，只改这一行为 .package(url:from:)，两个 App 无感。
        .package(path: "../sdk_gpupixel/gpupixel-iOS"),
        // 仅用到 KFImage 基础 API（7/8 通用）。放宽为 7.0.0..<9.0.0 以同时兼容
        // demo 宿主（Kingfisher 7.x）与 SDK 宿主（8.x），避免版本冲突导致 SPM 解析失败。
        .package(url: "https://github.com/onevcat/Kingfisher.git", "7.0.0"..<"9.0.0"),
        // 接缝③：相册/图片选择器。与 Lanjing 共享同一份本地包（quickvo/sdk/TZImagePickerController）。
        .package(path: "../TZImagePickerController"),
        // 接缝②：进度/Toast。与 Lanjing、与主 App 现有 Pod 同版本 2.3.1，SPM 收口为单份。
        // 主 App 需同步删除 Podfile 的 pod 'SVProgressHUD' 以避免同名 ObjC 类双链接。
        .package(url: "https://github.com/SVProgressHUD/SVProgressHUD.git", exact: "2.3.1"),
    ],
    targets: [
        .target(
            name: "LanvizeBeautyKit",
            dependencies: [
                .product(name: "gpupixel", package: "gpupixel-iOS"),
                "Kingfisher",
                .product(name: "TZImagePickerController", package: "TZImagePickerController"),
                .product(name: "SVProgressHUD", package: "SVProgressHUD"),
            ],
            resources: [
                .process("Resources")
            ]
        ),
    ],
    swiftLanguageVersions: [.v5]
)
