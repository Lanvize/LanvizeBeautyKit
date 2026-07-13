import Foundation

/// 美颜模块与宿主预览层之间的能力协议（去相机耦合的 seam）。
///
/// 虚拟背景双路径设计：
/// - 通话 / AV 上下文：宿主注入 `nil`（或空实现），虚拟背景由音视频管线现有
///   `RoomVirtualBackground` 依 `FilterEngine.engine.filter.virtualBackground` 开关执行。
/// - 美颜模块自带预览上下文：宿主注入使用包内 `VirtualBackgroundFeature` 的实现。
///
/// 两条路径共享同一状态源 `FilterEngine.engine.filter.virtualBackground`，
/// 谁真正抠图取决于宿主注入的实现。
public protocol BeautyPreviewBridge: AnyObject {
    /// 配置美颜模块预览的虚拟背景模式。
    func configureVirtualBackground(mode: VirtualBackgroundMode)
}
