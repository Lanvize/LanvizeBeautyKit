import UIKit

/// 完整美颜编辑器的公开入口。
///
/// 编辑器（相机采集 + Metal 渲染 + 顶栏 / 底部启动器 / 编辑器语义面板）完全自包含于
/// `LanvizeBeautyKit`，不依赖 QuickVO / WebRTC。宿主只需 present 返回的 `UIViewController`。
public enum LanvizeBeautyEditor {

    /// 创建相机模式的完整编辑器控制器，可直接 `present`。
    ///
    /// - Parameter onDismiss: 用户点顶栏返回时的回调（宿主在此 dismiss）。
    @MainActor
    public static func makeCameraEditor(onDismiss: @escaping () -> Void = {}) -> UIViewController {
        LanvizeBeauty.requireReady(source: "LanvizeBeautyEditor.makeCameraEditor")
        return LBEditorViewController(sourceType: .camera, onDismiss: onDismiss)
    }
}
