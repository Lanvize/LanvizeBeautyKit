import SwiftUI
import UIKit
import Combine
import gpupixel

// MARK: - Public Entry Tab

/// 面板一级入口 tab（公开，避免泄露内部 `LBEditorState.PrimaryTab`）。
public enum LanvizeBeautyTab {
    case beauty
    case makeup
    case filter
    case stickerEffect

    var primaryTab: LBEditorState.PrimaryTab {
        switch self {
        case .beauty:        return .beauty(.basic)
        case .makeup:        return .makeup(.style)
        case .filter:        return .filter
        case .stickerEffect: return .stickerEffect(.sticker)
        }
    }
}

// MARK: - Controller (glue)

/// 面板控制器：持有 `LBEditorState` + `BeautyCoordinator` 并把面板回调接到协调器。
///
/// 移植自 Lanjing `LBEditorViewController` 的面板↔协调器接线部分，剔除编辑器专属
/// 逻辑（顶栏、拍照/视频导出、相册重选、`LBMediaController` 预览）。虚拟背景通过
/// `BeautyPreviewBridge` 注入：通话上下文传 nil，美颜预览上下文传包内实现。
@MainActor
public final class LanvizeBeautyPanelController: ObservableObject {

    let state: LBEditorState
    private let beautyCoordinator: BeautyCoordinator
    private var cancellables = Set<AnyCancellable>()

    /// 未授权 / 提示信息回调（宿主可接自己的 toast）。
    public var onMessage: ((String) -> Void)?
    /// 请求宿主弹出图片选择器以设置自定义虚拟背景；宿主选好后调用 `applyPickedBackgroundImage`。
    public var onRequestBackgroundImage: (() -> Void)?
    /// call 上下文下拍照/导出按钮被隐藏，此回调一般不会触发；保留以兼容 editor 语义宿主。
    public var onPrimaryAction: (() -> Void)?
    /// 面板收起时回调（宿主可据此移除覆盖层）。
    public var onDismiss: (() -> Void)?

    public init(
        context: LanvizeBeautyPanelContext,
        previewBridge: BeautyPreviewBridge? = nil
    ) {
        self.state = LBEditorState(sourceType: .camera, panelContext: context)
        self.beautyCoordinator = BeautyCoordinator(mediaController: previewBridge)
        observeAuthRevision()
    }

    /// 从持久化恢复美颜状态到 SDK（进入预览/相机后调用一次）。
    public func restorePersistedState() {
        beautyCoordinator.restorePersistedState()
    }

    /// 打开面板（宿主美颜入口按钮可调用），可指定初始一级 tab。
    public func present(tab: LanvizeBeautyTab = .beauty) {
        state.selectTab(tab.primaryTab)
        state.isBottomPanelPresented = true
    }

    /// 选择器优先：仅呈现底部 launcher 选择器（美颜/美妆/滤镜/贴纸特效），不展开任何具体面板。
    /// 用户在选择器中点选类型后，由 `handlePrimaryTabTap` 展开对应面板。
    public func presentSelector() {
        state.isBottomPanelPresented = false
    }

    /// 收起面板。
    public func dismiss() {
        state.dismissBottomPanel()
        onDismiss?()
    }

    /// 宿主选好自定义虚拟背景图片后回填。
    public func applyPickedBackgroundImage(_ image: UIImage?) {
        guard let image else { return }
        state.setCustomVirtualBGImage(image)
        beautyCoordinator.applyVirtualBackgroundSelection("custom", state: state)
        state.selectContentItem(.virtualBackground("custom"))
    }

    private func observeAuthRevision() {
        BeautyAuthorizationService.shared.$revision
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.state.leadingControlRefreshToken = UUID()
            }
            .store(in: &cancellables)
    }

    // MARK: - Panel Callbacks

    func handlePrimaryTabTap(_ tab: LBEditorState.PrimaryTab) {
        state.togglePrimaryTab(tab)
        reapplyMakeupMutexAfterTabSwitch()
    }

    func handleSecondaryTabSelect(_ categoryID: String) {
        state.selectSubTab(categoryID)
        reapplyMakeupMutexAfterTabSwitch()
    }

    func handleContentItemSelection(_ source: LBPanelItemSource) {
        guard BeautyAuthorizationService.shared.isItemAuthorized(source) else {
            onMessage?("该功能未授权")
            return
        }
        switch source {
        case .sticker(let id):
            handleStickerSelection(id)
        case .filter(let id):
            handleFilterSelection(id)
        case .customAction(let actionID):
            handleCustomPanelAction(actionID)
        default:
            beautyCoordinator.applySelection(source, state: state)
        }
    }

    func handleLeadingControlToggle(_ isOn: Bool) {
        let categoryID = currentCategoryID()

        if isOn && !state.currentPanelModel.leadingControl.categoryHasUsableFunction {
            onMessage?("该功能未授权")
            state.leadingControlRefreshToken = UUID()
            return
        }

        state.leadingControlRefreshToken = UUID()

        if isOn {
            state.selectedContentItemSource = noneSource(for: categoryID)
        } else {
            state.selectedContentItemSource = nil
        }

        beautyCoordinator.toggleCategory(categoryID, isOn: isOn)
    }

    func applySliderChange(sliderId: String, value: Float) {
        beautyCoordinator.applySliderChange(sliderId: sliderId, value: value, state: state)
    }

    func resetCurrentSelection() {
        let categoryID = currentCategoryID()
        beautyCoordinator.resetCurrentCategory(categoryID: categoryID, state: state)
        if categoryID == "虚拟背景" {
            state.customVirtualBGImage = nil
        }
        state.resetCurrentSelection()
    }

    func onHoldBegin() {
        beautyCoordinator.beautyController.clear()
    }

    func onHoldEnd() {
        beautyCoordinator.restorePersistedState()
    }

    func handlePrimaryActionTap() {
        onPrimaryAction?()
    }

    // MARK: - Private helpers (ported from LBEditorViewController)

    private func reapplyMakeupMutexAfterTabSwitch() {
        guard state.isBottomPanelPresented,
              case .makeup = state.activeTab,
              let source = state.selectedContentItemSource else { return }
        switch source {
        case .stylePreset, .makeup:
            beautyCoordinator.applySelection(source, state: state)
        default:
            break
        }
    }

    private func handleStickerSelection(_ id: String) {
        if id == "lb_none" {
            state.selectContentItem(.sticker(id))
            beautyCoordinator.disableSticker()
            return
        }
        state.selectContentItem(.sticker(id))
        let stickerState = state.getStickerDownloadState(for: id)
        switch stickerState {
        case .downloaded:
            beautyCoordinator.applySelection(.sticker(id), state: state)
        case .notDownloaded, .failed:
            state.leadingControlRefreshToken = UUID()
            Task {
                do {
                    try await beautyCoordinator.downloadAndApplySticker(id, state: state)
                    state.leadingControlRefreshToken = UUID()
                } catch {
                    state.leadingControlRefreshToken = UUID()
                }
            }
        case .downloading:
            break
        }
    }

    private func handleFilterSelection(_ id: String) {
        if id == "lb_none" {
            state.selectContentItem(.filter(id))
            beautyCoordinator.resetFilter()
            return
        }
        state.selectContentItem(.filter(id))
        let filterState = state.getStyleDownloadState(for: id)
        switch filterState {
        case .downloaded:
            beautyCoordinator.applySelection(.filter(id), state: state)
        case .notDownloaded, .failed:
            state.leadingControlRefreshToken = UUID()
            Task {
                do {
                    try await beautyCoordinator.downloadAndApplyFilter(id, state: state)
                    state.leadingControlRefreshToken = UUID()
                } catch {
                    state.leadingControlRefreshToken = UUID()
                }
            }
        case .downloading:
            break
        }
    }

    private func handleCustomPanelAction(_ actionID: String) {
        switch actionID {
        case "virtual_bg_add", "virtual_bg_edit":
            onRequestBackgroundImage?()
        default:
            break
        }
    }

    private func noneSource(for categoryID: String) -> LBPanelItemSource? {
        switch categoryID {
        case "基础", "高级":
            return nil
        case "风格妆":
            return .stylePreset("none")
        case "单点妆":
            let currentCategory = state.currentMakeupCategory ?? MakeupCategory.all.first
            if let category = currentCategory {
                return .makeup(categoryID: category.id, styleID: "none")
            }
            return nil
        case "滤镜":
            return .filter("none")
        case "画质":
            return nil
        case "贴纸":
            return .sticker("lb_none")
        case "特效":
            return .effect("none")
        case "虚拟背景":
            return .virtualBackground("none")
        default:
            return nil
        }
    }

    private func currentCategoryID() -> String {
        switch state.selectedPrimaryTab {
        case .beauty(let sub):
            return sub.rawValue
        case .makeup(let sub):
            return sub.rawValue
        case .filter:
            return state.styleFilterCategorySelected ? "滤镜" : "画质"
        case .stickerEffect(let sub):
            return sub.rawValue
        }
    }
}

// MARK: - SwiftUI Composite View

/// 可嵌入宿主预览之上的美颜面板（launcher 一级 tab + 弹出面板）。
public struct LanvizeBeautyPanelView: View {
    @ObservedObject private var controller: LanvizeBeautyPanelController
    // 直接观察 state，使 `isBottomPanelPresented` 变化能驱动 launcher 显隐重渲染
    // （controller 不转发 state 的变更）。
    @ObservedObject private var state: LBEditorState

    public init(controller: LanvizeBeautyPanelController) {
        self.controller = controller
        self.state = controller.state
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            // 选择器态（面板未展开）显示 launcher 作为四选一选择器；
            // 面板态（已展开）隐藏 launcher，界面只剩具体面板。
            if !state.isBottomPanelPresented {
                LBEditorBottomLauncherBar(
                    state: controller.state,
                    onPrimaryTabTap: { controller.handlePrimaryTabTap($0) },
                    onCaptureTap: { controller.handlePrimaryActionTap() }
                )
            }

            LBEditorPresentedPanel(
                state: controller.state,
                onSecondaryTabSelect: { controller.handleSecondaryTabSelect($0) },
                onContentItemSelect: { controller.handleContentItemSelection($0) },
                onResetTap: { controller.resetCurrentSelection() },
                onDismissTap: { controller.dismiss() },
                onLeadingControlToggle: { controller.handleLeadingControlToggle($0) },
                onSliderChange: { controller.applySliderChange(sliderId: $0, value: $1) },
                onHoldBegin: { controller.onHoldBegin() },
                onHoldEnd: { controller.onHoldEnd() },
                onPrimaryActionTap: { controller.handlePrimaryActionTap() }
            )
        }
    }
}

// MARK: - UIKit Hosting Controller

/// UIKit 宿主便捷承载：把 `LanvizeBeautyPanelView` 包进透明背景的 `UIHostingController`。
@MainActor
public final class LanvizeBeautyPanelViewController: UIHostingController<LanvizeBeautyPanelView> {

    public let controller: LanvizeBeautyPanelController

    public init(
        context: LanvizeBeautyPanelContext = .call,
        previewBridge: BeautyPreviewBridge? = nil
    ) {
        let controller = LanvizeBeautyPanelController(context: context, previewBridge: previewBridge)
        self.controller = controller
        super.init(rootView: LanvizeBeautyPanelView(controller: controller))
        view.backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        controller.restorePersistedState()
    }
}
