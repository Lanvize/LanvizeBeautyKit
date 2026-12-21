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
        // 纹理原生的视频处理内核。不依赖 gpupixel，也不依赖任何 UI，
        // 因此可单独用于「只处理、不渲染」的宿主，并且能在模拟器与 CI 上构建测试。
        .library(
            name: "LanvizeVideoCore",
            targets: ["LanvizeVideoCore"]
        ),
        // GL 美颜链在内核契约（`FrameProcessor`）下的封装。依赖 gpupixel，因而只能真机构建，
        // 但**不依赖任何 UI**——两个宿主 App 都能只链它，而不必把整个 LanvizeBeautyKit
        // （相册选择器、HUD、编辑器视图）拖进来。
        //
        // 单独成 product 的另一个理由是它持有全局唯一资源：gpupixel 的输出回调槽。
        // 收在一个各方共享的 target 里，才谈得上「进程内只有一份」。
        .library(
            name: "LanvizeGLBeauty",
            targets: ["LanvizeGLBeauty"]
        ),
        // QuickVO 用 dlsym 找的 C 入口。必须是动态库：静态链进主程序后，
        // App Store / development 导出会把主二进制里没人绑定的导出符号从活导出表拿掉。
        // 动态库的导出表不受那一步影响。宿主仍只依赖 LanvizeBeautyKit 或 LanvizeGLBeauty。
        .library(
            name: "LanvizeGLBeautyC",
            type: .dynamic,
            targets: ["LanvizeGLBeautyC"]
        ),
        // 离线验收设施：固定素材回放 + 逐帧 PSNR/SSIM/热力图。
        // 做成 product 而非仅测试内的 helper，是因为它要能在真机宿主里驱动 GL 后端做
        // A/B——第 7 组「改造前后逐像素一致」的验证跑不进单测。
        .library(
            name: "LanvizeVideoHarness",
            targets: ["LanvizeVideoHarness"]
        ),
        // 把上面两者接起来的胶水：在真机上驱动 GL 链跑离线 diff 并落盘报告（任务 1.6）。
        //
        // 单独成 product 而不是让 LanvizeGLBeauty 依赖 Harness，是因为 Harness 里是
        // PSNR/SSIM/PNG 编码这类只在验收时用的东西，而 LanvizeGLBeauty 拆出来的初衷
        // 正是「宿主只链自己要的」。需要跑验收的宿主按需引入本 product。
        .library(
            name: "LanvizeGLBeautyDiagnostics",
            targets: ["LanvizeGLBeautyDiagnostics"]
        ),
    ],
    dependencies: [
        // 全依赖图中 gpupixel 的唯一声明点（命门）：宿主 App 不得再单独声明另一条路径。
        // 钉死 1.2.9。`from:` 会继续升到之后的 1.2.x。1.2.6 的二进制接口相对 1.2.5 已不兼容，
        // 所以不能用 `from:`。1.2.9 在 1.2.8 上只追加带默认值的 API，现有调用点保持源码兼容。
        .package(url: "https://github.com/quickvo/gpupixel-iOS.git", exact: "1.2.9"),
        // 仅用到 KFImage 基础 API（7/8 通用）。放宽为 7.0.0..<9.0.0 以同时兼容
        // demo 宿主（Kingfisher 7.x）与 SDK 宿主（8.x），避免版本冲突导致 SPM 解析失败。
        .package(url: "https://github.com/onevcat/Kingfisher.git", "7.0.0"..<"9.0.0"),
        // 接缝③：相册/图片选择器。远程包身份是仓库名 ImagePicker-IOS，
        // product / 模块名仍是 TZImagePickerController。
        .package(url: "https://github.com/quickvo/ImagePicker-IOS.git", from: "1.0.0"),
        // 接缝②：进度/Toast。与 Lanjing、与主 App 现有 Pod 同版本 2.3.1，SPM 收口为单份。
        // 主 App 需同步删除 Podfile 的 pod 'SVProgressHUD' 以避免同名 ObjC 类双链接。
        .package(url: "https://github.com/SVProgressHUD/SVProgressHUD.git", exact: "2.3.1"),
    ],
    targets: [
        // 刻意没有依赖：gpupixel 的 xcframework 只有 ios-arm64 切片，任何依赖它的 target
        // 都无法为模拟器构建。把内核隔离出来，既让它可测，也让「内核不得反向依赖美颜 SDK」
        // 从约定变成编译期约束。
        .target(
            name: "LanvizeVideoCore"
        ),
        // C ABI that QuickVO resolves with dlsym. A separate target because a
        // Swift target cannot mix C. Built as the dynamic product above so the
        // symbols survive App Store export stripping of the main executable.
        .target(
            name: "LanvizeGLBeautyC"
        ),
        .target(
            name: "LanvizeGLBeauty",
            dependencies: [
                "LanvizeGLBeautyC",
                "LanvizeVideoCore",
                .product(name: "gpupixel", package: "gpupixel-iOS"),
            ]
        ),
        .target(
            name: "LanvizeBeautyKit",
            dependencies: [
                "LanvizeVideoCore",
                "LanvizeGLBeauty",
                .product(name: "gpupixel", package: "gpupixel-iOS"),
                "Kingfisher",
                .product(name: "TZImagePickerController", package: "ImagePicker-IOS"),
                .product(name: "SVProgressHUD", package: "SVProgressHUD"),
            ],
            resources: [
                .process("Resources")
            ]
        ),
        // 同样刻意不依赖 gpupixel：验证设施若只能在真机上构建，就没法在 CI 上守住回归。
        .target(
            name: "LanvizeVideoHarness",
            dependencies: ["LanvizeVideoCore"]
        ),
        // 唯一同时依赖 gpupixel 与 Harness 的 target，故只能真机构建、无法单测覆盖。
        // 刻意做得很薄：可测的逻辑（对比轴、报告排版）全在 Harness 里，
        // 这里只剩「构造两条臂、跑、落盘」这段接线。
        .target(
            name: "LanvizeGLBeautyDiagnostics",
            dependencies: [
                "LanvizeGLBeauty",
                "LanvizeVideoHarness",
                .product(name: "gpupixel", package: "gpupixel-iOS"),
            ]
        ),
        .testTarget(
            name: "LanvizeVideoCoreTests",
            dependencies: ["LanvizeVideoCore"]
        ),
        .testTarget(
            name: "LanvizeVideoHarnessTests",
            dependencies: ["LanvizeVideoHarness"]
        ),
    ],
    swiftLanguageVersions: [.v5]
)
