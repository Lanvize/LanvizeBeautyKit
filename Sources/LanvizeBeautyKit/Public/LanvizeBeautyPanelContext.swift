import Foundation

/// 面板呈现上下文。决定 footer 主按钮（拍照/下载/导出）是否显示。
///
/// - `editor`: Lanjing 图片/视频编辑器语义，显示拍照/下载/导出主按钮。
/// - `call`: 音视频通话/直播语义，隐藏主按钮，仅保留重置与收起。
public enum LanvizeBeautyPanelContext: Equatable {
    case editor
    case call

    /// 是否显示 footer 主按钮（拍照/下载/导出）。
    public var showsPrimaryAction: Bool {
        switch self {
        case .editor: return true
        case .call:   return false
        }
    }
}
