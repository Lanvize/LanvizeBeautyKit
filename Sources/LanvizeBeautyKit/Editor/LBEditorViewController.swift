import UIKit
import SwiftUI
import Combine
internal import MetalKit
internal import gpupixel
import SVProgressHUD
import UniformTypeIdentifiers

@MainActor
public final class LBEditorViewController: UIViewController {
  
  // MARK: - Launch Config Types

  public enum EditorLaunchBehavior {
    case none           // 不弹面板，不选item，不开开关
    case presentOnly    // 只弹面板，不选item，不开开关
    case presentAndSelect // 弹面板，选item，开开关
  }

  public struct EditorLaunchConfig {
    public var tab: LBEditorState.PrimaryTab
    public var item: ContentItem?
    public var stylePreset: StylePresetItem?
    public var behavior: EditorLaunchBehavior = .none
    public var initialStyleFilterCategorySelected: Bool? = nil  // 画质入口需要设置为 false

    public static let none = EditorLaunchConfig(tab: LBEditorState.PrimaryTab.beauty(.basic), behavior: .none)

    public var id: String {
      "\(tab.displayTitle)-\(behavior)"
    }

    public static func forStyleBeauty(_ preset: StylePresetItem) -> EditorLaunchConfig {
      EditorLaunchConfig(
        tab: LBEditorState.PrimaryTab.makeup(.style),
        stylePreset: preset,
        behavior: .presentAndSelect
      )
    }

    public static func forSticker(_ item: ContentItem) -> EditorLaunchConfig {
      EditorLaunchConfig(
        tab: LBEditorState.PrimaryTab.stickerEffect(.sticker),
        item: item,
        behavior: .presentAndSelect
      )
    }

    public static func forBeauty() -> EditorLaunchConfig {
      EditorLaunchConfig(tab: LBEditorState.PrimaryTab.beauty(.basic), behavior: .presentOnly)
    }

    public static func forMakeup() -> EditorLaunchConfig {
      EditorLaunchConfig(tab: LBEditorState.PrimaryTab.makeup(.style), behavior: .presentOnly)
    }

    public static func forFilter() -> EditorLaunchConfig {
      EditorLaunchConfig(tab: LBEditorState.PrimaryTab.filter, behavior: .presentOnly)
    }

    public static func forStickerEffect(_ subTab: LBEditorState.PrimaryTab.StickerEffectSubTab = .effects) -> EditorLaunchConfig {
      EditorLaunchConfig(tab: LBEditorState.PrimaryTab.stickerEffect(subTab), behavior: .presentOnly)
    }

    public static func forTab(_ tab: LBEditorState.PrimaryTab) -> EditorLaunchConfig {
      EditorLaunchConfig(tab: tab, behavior: .presentOnly)
    }

    public static func forQualityTab() -> EditorLaunchConfig {
      EditorLaunchConfig(
        tab: .filter,
        behavior: .presentOnly,
        initialStyleFilterCategorySelected: false
      )
    }
  }
  
  // MARK: - Properties
  
  private let state: LBEditorState
  private let mediaController = LBMediaController()
  private let beautyCoordinator: BeautyCoordinator
  private var imagePickerDelegate: LBImagePickerDelegate?
  /// 保留本地贴纸文件选择器的 delegate（闭包式），避免 present 后被释放。
  private var stickerDocumentPickerDelegate: StickerDocumentPickerDelegate?
  private let onRequestReselectImage: (() -> Void)?
  private let onDismiss: () -> Void
  private var currentTopSafeAreaInset: CGFloat = 0
  private var bottomPanelHeightConstraint: NSLayoutConstraint?
  private var topBarHeightConstraint: NSLayoutConstraint?
  private let launchConfig: EditorLaunchConfig?
  private var cancellables = Set<AnyCancellable>()

  /// 本次进入编辑器会话最近一次已提示的鉴权原因。`viewDidAppear` 重置为 nil，
  /// 避免弱网下每次触达能力都弹（会话按原因去重）；原因“升级”可再弹一次；重进编辑器可再弹。
  private var lastToastedAuthReasonThisSession: AuthReason?
  
  private let contentHostView = UIView()
  private let topBarView = LBEditorTopBarView()
  private let bottomPanelHost = UIHostingController(rootView: AnyView(EmptyView()))
  private let bottomOverlayHost = UIHostingController(rootView: AnyView(EmptyView()))
  private let contentContainerHost = UIHostingController(rootView: AnyView(EmptyView()))
  private var dimmingTapGesture: UITapGestureRecognizer?
  
  private var estimatedPanelHeight: CGFloat {
    if state.activeTab == .filter, state.currentPanelModel.parameterControl.isVisible {
      return LBEditorLayout.bottomPanelAndSliderHeight + 80
    }
    return LBEditorLayout.bottomPanelAndSliderHeight
  }
  private var topBarHeight: CGFloat {
    currentTopSafeAreaInset + LBEditorLayout.topBarStatusAreaHeight + LBEditorLayout.topBarActionRowHeight
  }
  
  public init(
    sourceType: LBSourceType,
    images: [UIImage] = [],
    videoURL: URL? = nil,
    onDismiss: @escaping () -> Void = {},
    onRequestReselectImage: (() -> Void)? = nil,
    launchConfig: EditorLaunchConfig? = nil
  ) {
    self.state = LBEditorState(sourceType: sourceType, images: images)
    self.state.videoURL = videoURL
    if videoURL != nil {
      self.state.sourceType = .video
    }
    self.onDismiss = onDismiss
    self.onRequestReselectImage = onRequestReselectImage
    self.beautyCoordinator = BeautyCoordinator(mediaController: mediaController)
    self.launchConfig = launchConfig
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  convenience init(videoURL: URL, onDismiss: @escaping () -> Void = {}) {
    self.init(sourceType: .video, videoURL: videoURL, onDismiss: onDismiss)
  }
  
  public override func viewDidLoad() {
    super.viewDidLoad()
    setupViews()
    setupLayout()
    setupHostingControllers()
    topBarView.configure(sourceType: state.sourceType)
    setupStateObserver()
  }
  
  private func setupViews() {
    view.backgroundColor = .black
    navigationController?.setNavigationBarHidden(true, animated: false)
    
    contentHostView.backgroundColor = .black
    [contentContainerHost.view, bottomPanelHost.view, bottomOverlayHost.view].forEach {
      $0?.backgroundColor = .clear
    }

    addChild(contentContainerHost)
    addChild(bottomPanelHost)
    addChild(bottomOverlayHost)

    view.addSubview(contentHostView)
    contentHostView.addSubview(contentContainerHost.view)
    view.addSubview(bottomPanelHost.view)
    view.addSubview(bottomOverlayHost.view)
    view.addSubview(topBarView)

    contentContainerHost.didMove(toParent: self)
    bottomPanelHost.didMove(toParent: self)
    bottomOverlayHost.didMove(toParent: self)

    topBarView.onItemTap = { [weak self] item in
      self?.handleTopBarItem(item)
    }
    
    // 添加手势用于点击遮罩关闭面板
    let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleDimmingAreaTap))
    tapGesture.cancelsTouchesInView = false
    contentHostView.addGestureRecognizer(tapGesture)
    dimmingTapGesture = tapGesture
//    topBarView.configure(sourceType: state.sourceType)
  }
  
  @objc private func handleDimmingAreaTap(_ gesture: UITapGestureRecognizer) {
    // 只有当面板显示时才处理点击
    guard state.isBottomPanelPresented else { return }
    
    let location = gesture.location(in: view)
    
    // 检查点击位置是否在 topBarView 下方且在面板上方（遮罩区域）
    let topBarBottom = topBarView.frame.maxY
    let panelTop = bottomOverlayHost.view.frame.maxY
    
    if location.y > topBarBottom && location.y < panelTop {
      // 点击在遮罩区域，关闭面板
      state.dismissBottomPanel()
    }
  }
  
  public override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    
    bottomOverlayHost.view.isUserInteractionEnabled = false
    
    beautyCoordinator.restorePersistedState()
    setupInitial(config: launchConfig)

    // 进入美颜模块：在线鉴权非健康（含宽限进行中）则弹一次原因提示（本会话按原因去重）。
    lastToastedAuthReasonThisSession = nil
    notifyIfBeautyUnavailable()

    // Load video if this is a video editing session
    if state.sourceType == .video, let videoURL = state.videoURL {
      loadVideoForEditing(videoURL)
    }
  }

  private func loadVideoForEditing(_ url: URL) {
    mediaController.loadVideo(url)
    state.isVideoPlaying = true
  }
  
  public override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    // 兜底：若在「按住对比」过程中退出（松手回调可能不触发），先还原快照的启用态，
    // 再走清理，避免遗留隐藏态。无快照时为 no-op。
    beautyCoordinator.beautyController.endCompareBypass()
    mediaController.cleanup()
  }
  
  private func setupLayout() {
    contentHostView.translatesAutoresizingMaskIntoConstraints = false
    topBarView.translatesAutoresizingMaskIntoConstraints = false
    contentContainerHost.view.translatesAutoresizingMaskIntoConstraints = false
    bottomPanelHost.view.translatesAutoresizingMaskIntoConstraints = false
    bottomOverlayHost.view.translatesAutoresizingMaskIntoConstraints = false

    NSLayoutConstraint.activate([
      contentHostView.topAnchor.constraint(equalTo: view.topAnchor),
      contentHostView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      contentHostView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      contentHostView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

      topBarView.topAnchor.constraint(equalTo: view.topAnchor),
      topBarView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      topBarView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

      // Preview fills the full screen; the top/bottom bars float above it (higher in the
      // z-order) rather than pushing the preview down.
      contentContainerHost.view.topAnchor.constraint(equalTo: contentHostView.topAnchor),
      contentContainerHost.view.leadingAnchor.constraint(equalTo: contentHostView.leadingAnchor),
      contentContainerHost.view.trailingAnchor.constraint(equalTo: contentHostView.trailingAnchor),
      contentContainerHost.view.bottomAnchor.constraint(equalTo: contentHostView.bottomAnchor),

      bottomPanelHost.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      bottomPanelHost.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      bottomPanelHost.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      bottomPanelHost.view.heightAnchor.constraint(equalToConstant: LBEditorLayout.bottomOperationBarHeight),

      bottomOverlayHost.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      bottomOverlayHost.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      bottomOverlayHost.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    let overlayHeight = bottomOverlayHost.view.heightAnchor.constraint(equalToConstant: estimatedPanelHeight)
    overlayHeight.isActive = true
    bottomPanelHeightConstraint = overlayHeight

    bottomPanelHost.view.clipsToBounds = false
    bottomOverlayHost.view.clipsToBounds = true
  }
  
  private func setupHostingControllers() {
    contentContainerHost.rootView = AnyView(
      LBEditorContentContainerView(state: state, mediaController: mediaController)
    )

    bottomPanelHost.rootView = AnyView(
      LBEditorBottomLauncherBar(
        state: state,
        onPrimaryTabTap: { [weak self] tab in
          self?.handlePrimaryTabTap(tab)
        },
        onCaptureTap: { [weak self] in
          self?.handlePrimaryActionTap()
        }
      )
    )

    bottomOverlayHost.rootView = AnyView(
      LBEditorPresentedPanel(
        state: state,
        onSecondaryTabSelect: { [weak self] categoryID in
          self?.state.selectSubTab(categoryID)
          self?.reapplyMakeupMutexAfterTabSwitch()
        },
        onContentItemSelect: { [weak self] source in
          self?.handleContentItemSelection(source)
        },
        onResetTap: { [weak self] in
          self?.resetCurrentSelection()
        },
        onDismissTap: {[weak self] in
          self?.state.dismissBottomPanel()
        },
        onLeadingControlToggle: { [weak self] isOn in
          self?.handleLeadingControlToggle(isOn)
        },
        onSliderChange: { [weak self] sliderId, value in
          self?.applySliderChange(sliderId: sliderId, value: value)
        },
        onHoldBegin: { [weak self] in
          self?.beautyCoordinator.beautyController.beginCompareBypass()
        },
        onHoldEnd: { [weak self] in
            self?.beautyCoordinator.beautyController.endCompareBypass()
        },
        onPrimaryActionTap: { [weak self] in
          self?.handlePrimaryActionTap()
        },
        onContentItemDelete: { [weak self] source in
          self?.handleLocalStickerDelete(source)
        }
      )
    )
  }

  private func setupStateObserver() {
    state.$isBottomPanelPresented
      .receive(on: DispatchQueue.main)
      .sink { [weak self] isPresented in
        self?.bottomOverlayHost.view.isUserInteractionEnabled = isPresented
//        self?.updateBottomOverlayHeight(isPresented: isPresented, animated: true)
      }
      .store(in: &cancellables)

    // 授权状态变化（在线复核 / 撤销）时刷新当前面板，使 item 授权表现即时更新。
    BeautyAuthorizationService.shared.$revision
      .dropFirst()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.state.leadingControlRefreshToken = UUID()
      }
      .store(in: &cancellables)

    // 回前台时催促内核立即在线复核（`recheckNow`）；封装层不自行改 `auth`，
    // 恢复经内核镜像通道 → `revision` → UI 自动解除置灰。
    NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
      .sink { _ in
        FilterEngine.recheckNow()
      }
      .store(in: &cancellables)
  }

  /// 在线鉴权非健康（宽限进行中 / 到期 / 判否）时按原因弹一次提示（本会话按原因去重，
  /// 原因升级可再弹）。返回当前是否处于非健康态（供调用方判定是否还需 item 级提示）。
  @discardableResult
  private func notifyIfBeautyUnavailable() -> Bool {
    guard let toast = BeautyAuthorizationService.shared.currentAuthToast() else {
      return false
    }
    if lastToastedAuthReasonThisSession != toast.reason {
      lastToastedAuthReasonThisSession = toast.reason
      SVProgressHUD.showInfo(withStatus: toast.message)
    }
    return true
  }

  private func updateBottomOverlayHeight(isPresented: Bool, animated: Bool) {
    let targetHeight: CGFloat = isPresented ? estimatedPanelHeight : 0
    bottomPanelHeightConstraint?.constant = targetHeight
    
    if animated {
      UIView.animate(
        withDuration: 0.35,
        delay: 0,
        usingSpringWithDamping: 0.8,
        initialSpringVelocity: 0.2,
        options: .curveEaseInOut
      ) {
        self.view.layoutIfNeeded()
      }
    } else {
      view.layoutIfNeeded()
    }
  }

  private func handleTopBarItem(_ item: LBEditorTopBarView.TopBarItem) {
    switch item {
    case .back:
      onDismiss()
    case .album:
      if let onRequestReselectImage {
        onRequestReselectImage()
      } else {
        presentVideoSourceSelector()
      }
    case .rotate:
      handleTopBarRotate()
    case .flip:
      handleTopBarFlip()
    }
  }

  // MARK: - Video Selection

  private var videoSelectionCoordinator: VideoSelectionCoordinator?

  private func presentVideoSourceSelector() {
    let alert = UIAlertController(title: "选择视频", message: nil, preferredStyle: .actionSheet)

    alert.addAction(UIAlertAction(title: "从相册选择", style: .default) { [weak self] _ in
      self?.presentPHPickerForVideo()
    })

    alert.addAction(UIAlertAction(title: "从文件选择", style: .default) { [weak self] _ in
      self?.presentDocumentPickerForVideo()
    })

    alert.addAction(UIAlertAction(title: "取消", style: .cancel))

    if let popover = alert.popoverPresentationController {
      popover.sourceView = topBarView
      popover.sourceRect = CGRect(x: topBarView.bounds.maxX - 44, y: topBarView.bounds.midY, width: 0, height: 0)
    }

    present(alert, animated: true)
  }

  private func presentPHPickerForVideo() {
    let coordinator = VideoSelectionCoordinator { [weak self] result in
      switch result {
      case .success(let url):
        self?.handleVideoURL(url)
      case .failure(let error):
        SVProgressHUD.showError(withStatus: error.localizedDescription)
      }
    }
    videoSelectionCoordinator = coordinator
    coordinator.presentPHPicker(from: self)
  }

  private func presentDocumentPickerForVideo() {
    let coordinator = VideoSelectionCoordinator { [weak self] result in
      switch result {
      case .success(let url):
        self?.handleVideoURL(url)
      case .failure(let error):
        SVProgressHUD.showError(withStatus: error.localizedDescription)
      }
    }
    videoSelectionCoordinator = coordinator
    coordinator.presentDocumentPicker(from: self)
  }

  private func handleVideoURL(_ url: URL) {
    state.sourceType = .video
    state.videoURL = url
    mediaController.loadVideo(url)
    state.isVideoPlaying = true
    topBarView.configure(sourceType: .video)
  }
  
  // MARK: - TopBar Actions
  
  private func handleTopBarRotate() {
    mediaController.rotatePreview()
  }
  
  private func handleTopBarFlip() {
    switch state.sourceType {
    case .camera:
      // Live camera: flip = switch front/back (physical camera, mirror handled by the
      // switchCamera state machine).
      mediaController.switchCamera()
    case .photo, .video:
      // Imported photo/video: flip = instant geometric horizontal mirror, independent of
      // the effect engine (never clobbers a selected 特效) and with no ~1s switch delay.
      mediaController.toggleFlip()
    }
  }
  
  private func handlePrimaryTabTap(_ tab: LBEditorState.PrimaryTab) {
    state.togglePrimaryTab(tab)
    reapplyMakeupMutexAfterTabSwitch()
  }

  /// Re-applies the restored selection to the SDK when entering a 美妆 sub-tab.
  ///
  /// Switching tabs only updates the UI highlight (`selectedContentItemSource`); it never
  /// calls `applySelection`, which is the only place the mutually-exclusive
  /// styleBeauty/makeup enable switches get flipped. Without this, returning to a sub-tab
  /// (without re-tapping an item) leaves the SDK switches stale — e.g. 单点妆 stays disabled
  /// after having been turned off by a prior 风格妆 selection.
  private func reapplyMakeupMutexAfterTabSwitch() {
    guard state.isBottomPanelPresented,
          case .makeup = state.activeTab,
          let source = state.selectedContentItemSource else { return }
    // Scope strictly to the mutex-sensitive sources; other tabs keep their behavior.
    switch source {
    case .stylePreset, .makeup:
      beautyCoordinator.applySelection(source, state: state)
    default:
      break
    }
  }

  private func handlePrimaryActionTap() {
    state.dismissBottomPanel()

    // Video: export directly at the native-resolution default (WYSIWYG). No quality selector.
    if state.sourceType == .video, let videoURL = state.videoURL {
      startVideoExport(videoURL: videoURL, quality: ExportResolutionConfig.defaultVideoQuality)
      return
    }

    // Photo & live camera: WYSIWYG — save the on-screen preview frame directly. No resolution
    // selector; `capturePhoto()` always grabs the current-resolution processed frame.
    NotificationCenter.default.post(name: .lbEditorCaptureRequested, object: nil)
  }

  // MARK: - Video Export

  private var videoExportManager: VideoExportManager?

  private func startVideoExport(videoURL: URL, quality: VideoExportQuality) {
    let manager = VideoExportManager()
    self.videoExportManager = manager

    // Disable interaction during export
    state.isExporting = true
    view.isUserInteractionEnabled = false

    // Pause the live preview so the export owns the filter engine exclusively.
    mediaController.pauseForExport()

    // Store task reference for cancellation support
    let task: Task<URL, Error> = Task {
      do {
        let result = try await manager.export(
          sourceURL: videoURL,
          config: VideoExportConfig(quality: quality, preserveAudio: true),
          rotation: self.mediaController.currentRotation,
          flipped: self.mediaController.isFlipped
        ) { progress in
          // Progress is handled by VideoExportManager via SVProgressHUD
        }
        await MainActor.run {
          self.state.isExporting = false
          self.view.isUserInteractionEnabled = true
          self.mediaController.resumeAfterExport()
        }
        return result
      } catch {
        // Error is already handled by VideoExportManager
        if case VideoExportError.cancelled = error {
          // User cancelled, no need to show error
        } else {
          SVProgressHUD.showError(withStatus: "导出失败: \(error.localizedDescription)")
        }
        await MainActor.run {
          self.state.isExporting = false
          self.view.isUserInteractionEnabled = true
          self.mediaController.resumeAfterExport()
        }
        throw error
      }
    }

    // Assign the task to manager for cancellation support
    manager.exportTask = task
  }
  
  // MARK: - Leading Control (Switch) Handling

  private func handleLeadingControlToggle(_ isOn: Bool) {
    let categoryID = currentCategoryID()

    // 鉴权门控：打开开关时若当前分类没有任何可用功能，则拦截并提示，保持 OFF。
    if isOn && !state.currentPanelModel.leadingControl.categoryHasUsableFunction {
      SVProgressHUD.showInfo(withStatus: "该功能未授权")
      // 触发刷新，让开关 UI 回弹到 OFF（未调用 toggleCategory，持久开关态不变）。
      state.leadingControlRefreshToken = UUID()
      return
    }

    // Trigger SwiftUI refresh
    state.leadingControlRefreshToken = UUID()

    // Rule 3: Manual toggle should clear selection (not restore persisted)
    if isOn {
      // OFF→ON: Select "无" option for this category
      state.selectedContentItemSource = noneSource(for: categoryID)
    } else {
      // ON→OFF: Clear selection
      state.selectedContentItemSource = nil
      // 关分类开关＝引擎清空该分类渲染：同步失效该 tab 记忆，切回显示“无”。
      state.clearSelectionMemory(forCategoryID: categoryID)
    }

    // Delegate to BeautyCoordinator
    beautyCoordinator.toggleCategory(categoryID, isOn: isOn)
  }

  /// Returns the "无" source for the given category
  private func noneSource(for categoryID: String) -> LBPanelItemSource? {
    switch categoryID {
    case "基础", "高级":
      // Face items don't have a "none" option - each param is independent
      return nil
    case "风格妆":
      return .stylePreset("none")
    case "单点妆":
      // Uses current makeup category, default to first category's none
      let currentCategory = state.currentMakeupCategory ?? MakeupCategory.all.first
      if let category = currentCategory {
        return .makeup(categoryID: category.id, styleID: "none")
      }
      return nil
    case "滤镜":
      return .filter("none")
    case "画质":
      // Color items don't have a "none" option - each param is independent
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
  
  private func handleContentItemSelection(_ source: LBPanelItemSource) {
    // 调用美颜能力：先按当前鉴权原因弹一次全局提示（含宽限进行中——能力仍可用，
    // 弹软提示后继续应用，不阻断）。
    let nonHealthy = notifyIfBeautyUnavailable()
    // 两级鉴权：用户显式点击未授权项 → 不应用、不改选中、不下载。
    if !BeautyAuthorizationService.shared.isItemAuthorized(source) {
      // 优先级：非健康态已弹全局提示，不再叠加 item 级；仅健康态单项未授权弹 item 级。
      if !nonHealthy {
        SVProgressHUD.showInfo(withStatus: "该功能未授权")
      }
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

  private func handleStickerSelection(_ id: String) {
    // Special case: "无" sticker - 也要设置选中态，让 UI 显示选中框
    if id == "lb_none" {
      state.selectContentItem(.sticker(id))
      beautyCoordinator.disableSticker()
      return
    }

    // 本地导入贴纸：无需下载，直接按沙盒本地路径应用（文件/目录均可，桥接层会处理目录压包）。
    if LocalStickerRepository.isLocalStickerId(id) {
      state.selectContentItem(.sticker(id))
      guard let path = LocalStickerRepository.shared.packagePath(for: id) else {
        SVProgressHUD.showError(withStatus: "本地贴纸已失效")
        return
      }
      beautyCoordinator.beautyController.applySticker(path)
      return
    }

    // 立即设置选中态，确保 UI 选中指示器及时更新
    state.selectContentItem(.sticker(id))

    let stickerState = state.getStickerDownloadState(for: id)
    print("[DLDBG][Sticker] tap id=\(id) stateOnTap=\(stickerState)")

    // Check download state from persisted cache
    switch stickerState {
    case .downloaded:
      // Already downloaded, apply directly
      beautyCoordinator.applySelection(.sticker(id), state: state)
    case .notDownloaded, .failed:
      // Not downloaded or failed, trigger download
      print("[DLDBG][Sticker] -> ENTER download branch id=\(id)")
      // 强制刷新 panel model 缓存，确保 badge 从 .failed 更新
      state.leadingControlRefreshToken = UUID()
      Task {
        do {
          try await beautyCoordinator.downloadAndApplySticker(id, state: state)
          print("[DLDBG][Sticker] download SUCCESS id=\(id) stateAfter=\(state.getStickerDownloadState(for: id))")
          // 下载完成后刷新，确保最终状态正确
          state.leadingControlRefreshToken = UUID()
        } catch {
          print("[DLDBG][Sticker] download THREW id=\(id) error=\(error) errorType=\(type(of: error)) nsErr=\((error as NSError).domain)#\((error as NSError).code) stateAfter=\(state.getStickerDownloadState(for: id))")
          print("[Sticker] Download failed: \(error.localizedDescription)")
          // 下载失败后刷新，确保 .failed badge 正确显示
          state.leadingControlRefreshToken = UUID()
        }
      }
    case .downloading:
      // Already downloading, do nothing
      print("[DLDBG][Sticker] -> HIT .downloading guard, SKIPPED re-download id=\(id)")
      break
    }
  }

  private func handleFilterSelection(_ id: String) {
    // Special case: "无" filter - 也要设置选中态，让 UI 显示选中框
    if id == "lb_none" {
      state.selectContentItem(.filter(id))
      beautyCoordinator.resetFilter()
      return
    }

    // 立即设置选中态，确保 UI 选中指示器及时更新
    state.selectContentItem(.filter(id))

    let filterState = state.getStyleDownloadState(for: id)
    print("[DLDBG][Filter] tap id=\(id) stateOnTap=\(filterState)")

    // Check download state from persisted cache
    switch filterState {
    case .downloaded:
      // Already downloaded, apply directly through applySelection to keep state in sync
      beautyCoordinator.applySelection(.filter(id), state: state)
    case .notDownloaded, .failed:
      // Not downloaded or failed, trigger download
      print("[DLDBG][Filter] -> ENTER download branch id=\(id)")
      // 强制刷新 panel model 缓存，确保 badge 从 .failed 更新
      state.leadingControlRefreshToken = UUID()
      Task {
        do {
          try await beautyCoordinator.downloadAndApplyFilter(id, state: state)
          print("[DLDBG][Filter] download SUCCESS id=\(id) stateAfter=\(state.getStyleDownloadState(for: id))")
          // 下载完成后刷新，确保最终状态正确
          state.leadingControlRefreshToken = UUID()
        } catch {
          print("[DLDBG][Filter] download THREW id=\(id) error=\(error) errorType=\(type(of: error)) nsErr=\((error as NSError).domain)#\((error as NSError).code) stateAfter=\(state.getStyleDownloadState(for: id))")
          print("[Filter] Download failed: \(error.localizedDescription)")
          // 下载失败后刷新，确保 .failed badge 正确显示
          state.leadingControlRefreshToken = UUID()
        }
      }
    case .downloading:
      // Already downloading, do nothing
      print("[DLDBG][Filter] -> HIT .downloading guard, SKIPPED re-download id=\(id)")
      break
    }
  }
  
  private func applySliderChange(sliderId: String, value: Float) {
    beautyCoordinator.applySliderChange(sliderId: sliderId, value: value, state: state)
  }
  
  private func resetCurrentSelection() {
    // 只重置当前类型（子 Tab）下的全部效果参数，保留开关状态；不再做全局重置。
    let categoryID = currentCategoryID()
    beautyCoordinator.resetCurrentCategory(categoryID: categoryID, state: state)

    // 清虚拟背景自定义图片（内存缓存）
    if categoryID == "虚拟背景" {
      state.customVirtualBGImage = nil
    }

    state.resetCurrentSelection()
  }

  private func categoryID(for sliderKey: String) -> String {
    if sliderKey.hasPrefix("face:") || sliderKey.hasPrefix("style:") || sliderKey.hasPrefix("filter:") || sliderKey.hasPrefix("color:") || sliderKey.hasPrefix("effect:") {
      let components = sliderKey.split(separator: ":")
      return String(components.first ?? "")
    }
    if sliderKey.hasPrefix("makeup:") {
      return "单点妆"
    }
    if sliderKey.hasPrefix("vbg:") {
      return "虚拟背景"
    }
    return ""
  }
  
  private func handleCustomPanelAction(_ actionID: String) {
    switch actionID {
    case "virtual_bg_add", "virtual_bg_edit":
      presentImagePickerForVirtualBackground()
    case "sticker_import":
      presentDocumentPickerForSticker()
    default:
      break
    }
  }

  // MARK: - 本地导入贴纸

  /// 弹出系统文件选择器，放开为可选中一切（文件 / 文件夹 / 包）。
  ///
  /// `.gpres` 无系统内建 UTI，且本 SDK 为 SPM 库、无法在宿主 `Info.plist` 注册自定义导出类型，
  /// 因此不做单独类型适配；改用 UTI 树总根 `public.item` 让所有条目都显示并可选，
  /// 合法性交由导入后的 `LocalStickerRepository.validate(url:kind:)`（魔数 / 配置校验）兜底。
  private func presentDocumentPickerForSticker() {
    let types: [UTType] = [.item]

    let delegate = StickerDocumentPickerDelegate { [weak self] url in
      self?.importLocalSticker(from: url)
    } onCancel: { }
    stickerDocumentPickerDelegate = delegate

    let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
    picker.delegate = delegate
    picker.allowsMultipleSelection = false
    present(picker, animated: true)
  }

  /// 处理选中的本地贴纸 URL：security-scoped 访问 → 拷贝入沙盒仓库 → 校验 → 应用。
  private func importLocalSticker(from url: URL) {
    let accessing = url.startAccessingSecurityScopedResource()
    defer { if accessing { url.stopAccessingSecurityScopedResource() } }

    do {
      let item = try LocalStickerRepository.shared.importPackage(from: url)
      state.selectContentItem(.sticker(item.id))
      if let path = LocalStickerRepository.shared.packagePath(for: item.id) {
        beautyCoordinator.beautyController.applySticker(path)
      }
      // 触发面板刷新（仓库变更已发布，此处兜底失效缓存）。
      state.leadingControlRefreshToken = UUID()
    } catch {
      SVProgressHUD.showError(withStatus: (error as? LocalStickerRepository.ImportError)?.errorDescription ?? "导入失败")
    }
  }

  /// 删除本地导入贴纸：若正被应用则先清除，再从仓库删除并刷新面板。
  private func handleLocalStickerDelete(_ source: LBPanelItemSource) {
    guard case .sticker(let id) = source, LocalStickerRepository.isLocalStickerId(id) else { return }
    if state.selectedContentItemSource == .sticker(id) {
      state.selectContentItem(.sticker("lb_none"))
      beautyCoordinator.disableSticker()
    }
    LocalStickerRepository.shared.delete(id: id)
    state.leadingControlRefreshToken = UUID()
  }

    private func presentImagePickerForVirtualBackground() {
    let delegate = LBImagePickerDelegate()
    delegate.onPhotosSelected = { [weak self] photos, _ in
      guard let self, let image = photos.first else { return }
      self.state.setCustomVirtualBGImage(image)
      self.beautyCoordinator.applyVirtualBackgroundSelection("custom", state: self.state)
      self.state.selectContentItem(.virtualBackground("custom"))
    }
    imagePickerDelegate = delegate
    showSingleImagePicker(allowCrop: false, delegate: delegate, from: self, allowPickingVideo: false)
  }
  
  private func handleTrailingPanelAction() {
    if case .stickerEffect(.virtualBackground) = state.activeTab {
      handleCustomPanelAction("virtual_bg_edit")
    }
  }
  
  private func presentPhotoPicker() {
    let delegate = LBImagePickerDelegate()
    delegate.onPhotosSelected = { [weak self] photos, _ in
      guard let self, !photos.isEmpty else { return }
      self.state.sourceType = .photo
      self.state.images = photos
      self.mediaController.loadPhoto(photos.first!)
      Task { @MainActor in
      }
    }
    imagePickerDelegate = delegate
    showSingleImagePicker(allowCrop: true, delegate: delegate, from: self, allowPickingVideo: true)
  }

  // MARK: - Initial Setup (Unified)

  private func setupInitial(config: EditorLaunchConfig?) {
    guard let config = config, config.behavior != .none else { return }

    // 画质入口需要特殊处理：确保 header 选中"画质"而非"滤镜"
    if let styleFilterCategorySelected = config.initialStyleFilterCategorySelected {
      state.styleFilterCategorySelected = styleFilterCategorySelected
    }

    state.selectTab(config.tab)
    state.isBottomPanelPresented = true

    switch config.behavior {
    case .none:
      break

    case .presentOnly:
      break

    case .presentAndSelect:
      if let item = config.item {
        selectAndApplyItem(item)
      } else if let stylePreset = config.stylePreset {
        selectAndApplyStylePreset(stylePreset)
      }
    }
  }

  private func selectAndApplyItem(_ item: ContentItem) {
    switch state.activeTab {
    case .beauty:
      state.selectContentItem(.face(item.id))
      beautyCoordinator.applySelection(.face(item.id), state: state)

    case .stickerEffect(.sticker):
      applyInitialSticker(item)

    case .makeup:
      beautyCoordinator.toggleCategory("风格妆", isOn: true)
      state.selectContentItem(.stylePreset(item.id))
      beautyCoordinator.applySelection(.stylePreset(item.id), state: state)

    case .filter:
      state.selectContentItem(.filter(item.id))
      beautyCoordinator.applySelection(.filter(item.id), state: state)

    case .stickerEffect(.effects):
      state.selectContentItem(.effect(item.id))
      beautyCoordinator.applySelection(.effect(item.id), state: state)

    case .stickerEffect(.virtualBackground):
      state.selectContentItem(.virtualBackground(item.id))
      beautyCoordinator.applySelection(.virtualBackground(item.id), state: state)

    case .makeup(.style), .makeup(.single):
      state.selectContentItem(.stylePreset(item.id))
      beautyCoordinator.applySelection(.stylePreset(item.id), state: state)
    }
  }

  private func selectAndApplyStylePreset(_ preset: StylePresetItem) {
    beautyCoordinator.toggleCategory("风格妆", isOn: true)
    state.selectContentItem(.stylePreset(preset.id))
    beautyCoordinator.applySelection(.stylePreset(preset.id), state: state)
  }

  private func applyInitialSticker(_ item: ContentItem) {
    if let localPath = state.getLocalPath(for: item.id), !localPath.isEmpty {
      beautyCoordinator.applySelection(.sticker(item.id), state: state)
      state.selectContentItem(.sticker(item.id))
    } else {
      // 强制刷新 panel model 缓存，确保 badge 从 .failed 更新
      state.leadingControlRefreshToken = UUID()
      Task {
        do {
          try await beautyCoordinator.downloadAndApplySticker(item.id, state: state)
          state.selectContentItem(.sticker(item.id))
          // 下载完成后刷新，确保最终状态正确
          state.leadingControlRefreshToken = UUID()
        } catch {
          print("[Sticker] Initial download failed: \(error.localizedDescription)")
          // 下载失败后刷新，确保 .failed badge 正确显示
          state.leadingControlRefreshToken = UUID()
        }
      }
    }
  }

  func updateImages(_ images: [UIImage]) {
    guard state.images != images else { return }
    state.images = images

    if state.sourceType == .photo, let firstImage = images.first {
      mediaController.loadPhoto(firstImage)
    }

      Task { @MainActor in
      }
  }

  func updateVideo(_ url: URL?) {
    guard url != state.videoURL else { return }
    state.videoURL = url
    if let url {
      mediaController.loadVideo(url)
      state.isVideoPlaying = true
    }
      Task { @MainActor in
      }
  }

  func updateSourceType(_ type: LBSourceType) {
    state.sourceType = type
    topBarView.configure(sourceType: type)
      Task { @MainActor in
      }
  }

  var currentVideoURL: URL? {
    state.videoURL
  }

  var currentSourceType: LBSourceType {
    state.sourceType
  }

  func applyLaunchConfig(_ config: EditorLaunchConfig?) {
    guard let config = config else { return }
    setupInitial(config: config)
  }
}

public struct EditorScreen: UIViewControllerRepresentable {
  public let sourceType: LBSourceType
  public let images: [UIImage]
  public var videoURL: URL? = nil
  public var onDismiss: () -> Void
  public var onRequestReselectImage: (() -> Void)? = nil
  public var launchConfig: LBEditorViewController.EditorLaunchConfig? = nil

  public init(
    sourceType: LBSourceType,
    images: [UIImage] = [],
    videoURL: URL? = nil,
    onDismiss: @escaping () -> Void,
    onRequestReselectImage: (() -> Void)? = nil,
    launchConfig: LBEditorViewController.EditorLaunchConfig? = nil
  ) {
    self.sourceType = sourceType
    self.images = images
    self.videoURL = videoURL
    self.onDismiss = onDismiss
    self.onRequestReselectImage = onRequestReselectImage
    self.launchConfig = launchConfig
  }

  public func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  public func makeUIViewController(context: Context) -> LBEditorViewController {
    LBEditorViewController(
      sourceType: sourceType,
      images: images,
      videoURL: videoURL,
      onDismiss: onDismiss,
      onRequestReselectImage: onRequestReselectImage,
      launchConfig: launchConfig ?? LBEditorViewController.EditorLaunchConfig.none
    )
  }
  
  public func updateUIViewController(_ uiViewController: LBEditorViewController, context: Context) {
    uiViewController.updateImages(images)

    if videoURL != uiViewController.currentVideoURL {
      uiViewController.updateVideo(videoURL)
    }

    if sourceType != uiViewController.currentSourceType {
      uiViewController.updateSourceType(sourceType)
    }

    if let config = launchConfig, config.behavior != .none {
      let configID = config.id
      if context.coordinator.lastAppliedConfigID != configID {
        context.coordinator.lastAppliedConfigID = configID
        uiViewController.applyLaunchConfig(config)
      }
    } else {
      context.coordinator.lastAppliedConfigID = nil
    }
  }
  
  public class Coordinator {
    public var lastAppliedConfigID: String?
    public init() {}
  }
}

extension Notification.Name {
  static let lbEditorCaptureRequested = Notification.Name("lbEditorCaptureRequested")
  static let lbEditorFlipCamera = Notification.Name("lbEditorFlipCamera")
}

// MARK: - 本地贴纸文件选择器 Delegate（闭包式）

/// `UIDocumentPickerViewController` 的闭包式 delegate，供本地导入贴纸使用。
/// 由 `LBEditorViewController` 强引用保留，回调后自然释放。
final class StickerDocumentPickerDelegate: NSObject, UIDocumentPickerDelegate {
  private let onPick: (URL) -> Void
  private let onCancel: () -> Void

  init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
    self.onPick = onPick
    self.onCancel = onCancel
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let url = urls.first else { onCancel(); return }
    onPick(url)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    onCancel()
  }
}
