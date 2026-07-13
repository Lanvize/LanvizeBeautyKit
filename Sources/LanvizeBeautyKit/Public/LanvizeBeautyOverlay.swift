import UIKit
import SwiftUI
import Combine

/// UIKit 覆盖层便捷入口：把美颜浮层盖在宿主某个容器视图之上（通话/预览场景）。
///
/// 交互为「选择器优先」两段式：点击美颜先从底部滑入四选一选择器（美颜/美妆/滤镜/贴纸特效），
/// 用户点选某类型后 launcher 隐藏、展开对应面板并抬高浮层；点面板收起或点面板外区域整体收起移除。
/// 通话上下文下 footer 主按钮（拍照/导出）自动隐藏。
@MainActor
public final class LanvizeBeautyOverlay {

    /// 面板控制器（宿主可继续设置 `onMessage` / `onRequestBackgroundImage` 等回调）。
    public let controller: LanvizeBeautyPanelController

    private let hostingController: UIHostingController<LanvizeBeautyPanelView>
    private let backdrop: UIControl
    /// 底部补黑条：仅填掉 `UIHostingController` 让出的底部安全区，使面板黑色铺到物理底边。
    private let bottomFiller: UIView
    private weak var container: UIView?
    private var retainSelf: LanvizeBeautyOverlay?

    /// 面板承载视图高度约束（底部对齐 + 固定高度，随 tab 动态更新）。
    private var panelHeightConstraint: NSLayoutConstraint?
    private var cancellables = Set<AnyCancellable>()

    /// 面板高度：对齐完整编辑器 `LBEditorViewController.estimatedPanelHeight` 语义，
    /// 使浮层面板与编辑器面板同高，避免承载视图撑满整屏导致高度异常。
    private var estimatedPanelHeight: CGFloat {
        let state = controller.state
        if state.activeTab == .filter, state.currentPanelModel.parameterControl.isVisible {
            return LBEditorLayout.bottomPanelAndSliderHeight + 80
        }
        return LBEditorLayout.bottomPanelAndSliderHeight
    }

    /// 选择器态高度：只承载底部 launcher 选择器，取 launcher 栏高度。
    private var selectorHeight: CGFloat { LBEditorLayout.bottomBarHeight }

    /// 浮层目标高度：选择器态（面板未展开）用 launcher 高度，面板态用完整面板高度。
    /// 两态切换由 `observePanelHeight` 订阅 `state` 变更后带动画更新。
    private var targetOverlayHeight: CGFloat {
        controller.state.isBottomPanelPresented ? estimatedPanelHeight : selectorHeight
    }

    private init(context: LanvizeBeautyPanelContext, previewBridge: BeautyPreviewBridge?) {
        self.controller = LanvizeBeautyPanelController(context: context, previewBridge: previewBridge)
        self.hostingController = UIHostingController(rootView: LanvizeBeautyPanelView(controller: controller))
        self.hostingController.view.backgroundColor = .clear
        self.backdrop = UIControl()
        self.backdrop.backgroundColor = .clear
        self.bottomFiller = UIView()
        self.bottomFiller.backgroundColor = .black
    }

    /// 在 `container` 上弹出美颜浮层，默认「选择器优先」：先显示底部四选一选择器
    /// （美颜/美妆/滤镜/贴纸特效），用户点选后再展开对应面板。`tab` 参数保留以兼容
    /// 需直达某类型的调用方（可改用 `overlay.controller.present(tab:)`）。
    @discardableResult
    public static func present(
        in container: UIView,
        context: LanvizeBeautyPanelContext = .call,
        tab: LanvizeBeautyTab = .beauty,
        previewBridge: BeautyPreviewBridge? = nil
    ) -> LanvizeBeautyOverlay {
        LanvizeBeauty.requireReady(source: "LanvizeBeautyOverlay.present")
        let overlay = LanvizeBeautyOverlay(context: context, previewBridge: previewBridge)
        overlay.attach(to: container, tab: tab)
        return overlay
    }

    private func attach(to container: UIView, tab: LanvizeBeautyTab) {
        self.container = container
        self.retainSelf = self

        // backdrop 仍铺满容器，承担「点击面板外区域收起」。
        backdrop.frame = container.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.addTarget(self, action: #selector(handleBackdropTap), for: .touchUpInside)
        container.addSubview(backdrop)

        // 底部补黑条：`UIHostingController` 默认按安全区内缩面板内容，底部会露出约一条
        // home indicator 高度的透明区（AV 场景透出实时视频）。此处用一块黑视图覆盖
        // 「安全区下沿 → 物理底边」，与面板黑色底边严丝合缝拼接，使面板一路黑到屏幕最底。
        // 该补黑条只属于 AV overlay，不改 `LBEditorPresentedPanel`/launcher 等共享视图，
        // 故完整编辑器（美颜模块）不受影响；无 home indicator 设备安全区为 0，天然无副作用。
        bottomFiller.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(bottomFiller)
        NSLayoutConstraint.activate([
            bottomFiller.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bottomFiller.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bottomFiller.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            bottomFiller.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.bottomAnchor),
        ])

        // 面板承载视图：参考 `LBEditorViewController` 对 `bottomOverlayHost.view` 的约束
        // ——底部对齐 + leading/trailing 贴边 + 固定高度 + clipsToBounds。避免像旧实现那样
        // `frame = container.bounds` 撑满整屏，让 SwiftUI 面板被 `maxHeight:.infinity` 撑高。
        let panelView = hostingController.view!
        panelView.translatesAutoresizingMaskIntoConstraints = false
        panelView.clipsToBounds = true
        container.addSubview(panelView)

        // 初始为选择器态，故起始高度取 `targetOverlayHeight`（此刻 = launcher 高度）。
        let heightConstraint = panelView.heightAnchor.constraint(equalToConstant: targetOverlayHeight)
        NSLayoutConstraint.activate([
            panelView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            panelView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            panelView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            heightConstraint,
        ])
        self.panelHeightConstraint = heightConstraint

        // 作为子 VC 挂到容器所属 VC，保证 SwiftUI 生命周期正常。
        if let parentVC = container.owningViewController {
            parentVC.addChild(hostingController)
            hostingController.didMove(toParent: parentVC)
        }

        controller.onDismiss = { [weak self] in
            self?.tearDown()
        }

        observePanelHeight()

        // 选择器优先：初始只呈现底部 launcher 选择器（四选一），不展开任何具体面板。
        // 用户点选类型后由 `togglePrimaryTab` 展开对应面板、launcher 随之隐藏。
        // `tab` 保留在 API 中以兼容需直达某类型的调用方（可改用 `controller.present(tab:)`）。
        _ = tab
        controller.presentSelector()
        controller.restorePersistedState()
    }

    /// 随浮层态（选择器 ↔ 面板）与面板内容（如切到「滤镜」出现滑杆）动态更新承载高度，
    /// 行为对齐编辑器 `updateBottomOverlayHeight`。仅在目标高度变化时触发布局，
    /// 避免滑杆拖动等高频刷新。
    private func observePanelHeight() {
        controller.state.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self, let constraint = self.panelHeightConstraint else { return }
                let target = self.targetOverlayHeight
                guard constraint.constant != target else { return }
                constraint.constant = target
                UIView.animate(withDuration: 0.25) {
                    self.container?.layoutIfNeeded()
                }
            }
            .store(in: &cancellables)
    }

    @objc private func handleBackdropTap() {
        controller.dismiss()
    }

    private func tearDown() {
        cancellables.removeAll()
        panelHeightConstraint = nil
        bottomFiller.removeFromSuperview()
        backdrop.removeFromSuperview()
        hostingController.willMove(toParent: nil)
        hostingController.view.removeFromSuperview()
        hostingController.removeFromParent()
        retainSelf = nil
    }
}

private extension UIView {
    var owningViewController: UIViewController? {
        var responder: UIResponder? = self
        while let next = responder?.next {
            if let vc = next as? UIViewController { return vc }
            responder = next
        }
        return nil
    }
}
