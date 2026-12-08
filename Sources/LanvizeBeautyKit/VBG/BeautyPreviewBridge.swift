import Foundation
internal import gpupixel

/// 美颜模块与自带预览层之间的能力协议（去相机耦合的 seam）。
///
/// 虚拟背景双路径设计：
/// - 通话 / AV 上下文：无桥，由音视频管线自己按
///   `FilterEngine.engine.filter.virtualBackground` 的开关驱动。
/// - 美颜模块自带预览上下文：由 `LBEditorViewController` 注入 `LBMediaController`。
///
/// 两条路径共享同一状态源 `FilterEngine.engine.filter.virtualBackground`，
/// 且最终都落到同一个 `GLBeautyPipeline`——抠图实现只有一份，路径分歧只在
/// 「谁负责把状态同步过去」。
///
/// ## 为什么是 internal
///
/// 曾是 `public`，好让宿主自带预览时能注入自己的桥。但唯一的 `currentRotation`
/// 要求用的是 gpupixel 的 `FilterVideoRotation`，于是这个「宿主可实现」的协议
/// 反过来要求 gpupixel 也公开——那正是 Kit 公开面上 gpupixel 泄漏的最后一处。
///
/// 而两个宿主从未注入过：三个公开入口上的 `previewBridge:` 参数在全工程范围内
/// **一次都没有被传过非 nil 值**，唯一的实现方 `LBMediaController` 和唯一的注入点
/// `LBEditorViewController` 都在包内。用一个从未被行使的扩展点换一整个模块的公开可见性，
/// 不是划算的交换，故连参数一起收回包内。
///
/// 若将来真需要宿主注入，届时要做的也不是把这个协议改回 public——
/// 而是先把 `currentRotation` 换成 Kit 自己的 `VideoRotation`。
protocol BeautyPreviewBridge: AnyObject {
    /// 配置美颜模块预览的虚拟背景模式。
    func configureVirtualBackground(mode: VirtualBackgroundMode)

    /// 当前显示旋转 θ(单一真相源)。特效「镜像」据此派生翻转轴,使镜像在屏幕空间恒为水平
    /// (见 fix-effect-mirror-rotation-axis)。
    var currentRotation: FilterVideoRotation { get }
}
