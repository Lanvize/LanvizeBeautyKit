import Foundation
import SwiftUI
import UIKit
import Combine
internal import gpupixel

public enum LBSourceType: String, CaseIterable, Identifiable, Hashable, Codable {
    case camera
    case photo
    case video

    public var id: String { rawValue }
}

enum LBEditorEntry: Hashable, Codable, Identifiable {
    case camera
    case photo(imagesData: [Data])
    case video(url: URL)

    var id: String {
        switch self {
        case .camera:
            return "camera"
        case .photo(let dataArray):
            return "photo-\(dataArray.hashValue)"
        case .video(let url):
            return "video-\(url.absoluteString.hashValue)"
        }
    }

    var sourceType: LBSourceType {
        switch self {
        case .camera: return .camera
        case .photo: return .photo
        case .video: return .video
        }
    }

    var images: [UIImage] {
        switch self {
        case .camera: return []
        case .photo(let dataArray):
            return dataArray.compactMap { UIImage(data: $0) }
        case .video: return []
        }
    }

    var videoURL: URL? {
        switch self {
        case .video(let url): return url
        default: return nil
        }
    }

    init(photo images: [UIImage]) {
        self = .photo(imagesData: images.compactMap { $0.jpegData(compressionQuality: 1.0) })
    }

    init(video url: URL) {
        self = .video(url: url)
    }
}

@MainActor
public final class LBEditorState: ObservableObject {

    private var cancellables = Set<AnyCancellable>()

    // MARK: - PrimaryTab (统一一级 + 二级)

    public enum PrimaryTab: Equatable {
        case beauty(BeautySubTab)
        case makeup(MakeupSubTab)
        case filter
        case stickerEffect(StickerEffectSubTab)

        var displayTitle: String {
            switch self {
            case .beauty: return "美颜"
            case .makeup: return "美妆"
            case .filter: return "滤镜"
            case .stickerEffect: return "贴纸特效"
            }
        }

        var id: String { displayTitle }

        var iconName: String {
            switch self {
            case .beauty: return "lb_bottom_panel_beauty"
            case .makeup: return "lb_bottom_panel_makeup"
            case .filter: return "lb_bottom_panel_filter"
            case .stickerEffect: return "lb_bottom_panel_sticker"
            }
        }

        var hasSubTabs: Bool {
            switch self {
            case .filter: return false
            default: return true
            }
        }

        // MARK: - 子项枚举

        public enum BeautySubTab: String, CaseIterable {
            case basic = "基础"
            case advanced = "高级"
        }

        public enum MakeupSubTab: String, CaseIterable {
            case style = "风格妆"
            case single = "单点妆"
        }

        public enum StickerEffectSubTab: String, CaseIterable {
            case sticker = "贴纸"
            case effects = "特效"
            case virtualBackground = "虚拟背景"
        }

    }

    static let defaultBottomBarTabs: [PrimaryTab] = [
        .beauty(.basic),
        .makeup(.style),
        .filter,
        .stickerEffect(.sticker)
    ]

    // MARK: - 属性

    @Published var sourceType: LBSourceType
    @Published var activeTab: PrimaryTab
    @Published var showsIntensitySlider: Bool
    @Published var images: [UIImage]
    @Published var isCaptureInProgress: Bool
    @Published var selectedContentItemSource: LBPanelItemSource?
    @Published var styleFilterCategorySelected: Bool
    @Published var isBottomPanelPresented: Bool
    @Published var isExporting: Bool = false
    @Published var leadingControlRefreshToken: UUID = UUID()
    @Published var videoURL: URL?
    @Published var isVideoPlaying: Bool = false
    @Published var customVirtualBGImage: UIImage?
    @Published var selectedMakeupCategoryID: String?

    /// 面板呈现上下文（editor / call）。决定 footer 主按钮与 launcher 拍照键是否显示。
    @Published var panelContext: LanvizeBeautyPanelContext = .editor

    private(set) var panelMapper = LBBottomPanelMapper()

    /// 每个（子）tab 在本会话内「最后一次选中项」的内存记忆：切走记录、切回优先恢复，
    /// 使贴纸/特效/虚拟背景等共用同一选中槽的独立特征在切 tab 往返后不丢选中。
    /// 非持久化（内存级，随本 `LBEditorState` 实例生命周期）。必须在「引擎被清空」的动作
    /// （一键重置 / 关分类开关 / 当前类重置）时同步失效，否则会“复活”引擎已不再渲染的选中。
    private var rememberedSelection: [String: LBPanelItemSource] = [:]

    var defaultBottomBarTabs: [PrimaryTab] {
        Self.defaultBottomBarTabs
    }

    var launcherSelectedTab: PrimaryTab? {
        isBottomPanelPresented ? activeTab : nil
    }

    // MARK: - 便捷访问

    var beautySubTab: PrimaryTab.BeautySubTab? {
        if case .beauty(let sub) = activeTab { return sub } else { return nil }
    }

    var makeupSubTab: PrimaryTab.MakeupSubTab? {
        if case .makeup(let sub) = activeTab { return sub } else { return nil }
    }

    var stickerEffectSubTab: PrimaryTab.StickerEffectSubTab? {
        if case .stickerEffect(let sub) = activeTab { return sub } else { return nil }
    }

    // MARK: - 虚拟背景模糊图片

    func setCustomVirtualBGImage(_ image: UIImage?) {
        customVirtualBGImage = image
    }

    // 兼容旧代码
    var selectedPrimaryTab: PrimaryTab {
        activeTab
    }

    var activePanelTab: PrimaryTab {
        get { activeTab }
        set { activeTab = newValue }
    }

    // MARK: - 初始化

    init(
        sourceType: LBSourceType,
        activeTab: PrimaryTab = .beauty(.basic),
        showsIntensitySlider: Bool = false,
        images: [UIImage] = [],
        isCaptureInProgress: Bool = false,
        selectedContentItemSource: LBPanelItemSource? = nil,
        styleFilterCategorySelected: Bool = true,
        isBottomPanelPresented: Bool = false,
        panelContext: LanvizeBeautyPanelContext = .editor
    ) {
        self.sourceType = sourceType
        self.activeTab = activeTab
        self.showsIntensitySlider = showsIntensitySlider
        self.images = images
        self.isCaptureInProgress = isCaptureInProgress
        self.selectedContentItemSource = selectedContentItemSource
        self.styleFilterCategorySelected = styleFilterCategorySelected
        self.isBottomPanelPresented = isBottomPanelPresented
        self.panelContext = panelContext
        self.selectedMakeupCategoryID = MakeupCategory.all.first?.id
        setupProxyObservation()
    }

    private func setupProxyObservation() {
        // 监听资源目录变化（滤镜/贴纸各自独立的 repo，经 MaterialCatalog 合并转发）
        MaterialCatalog.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // 资源列表/下载态变化后失效面板缓存并触发刷新
                self?._cachedPanelModel = nil
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        // 监听本地导入贴纸仓库变化（导入/删除后失效面板缓存并刷新）
        LocalStickerRepository.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?._cachedPanelModel = nil
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        // 冷启动并行预取两个类别，最小化首次切 Tab 的空窗
        Task {
            await MaterialCatalog.shared.preloadAll()
            _cachedPanelModel = nil
        }
    }

    /// 刷新贴纸和滤镜列表（各刷各的类别，互不覆盖）
    func refreshMaterials() async {
      switch activeTab {
      case .filter:
        await MaterialCatalog.shared.refreshFilters()
      case .stickerEffect(_):
        await MaterialCatalog.shared.refreshStickers()
      default: break
      }
      // 刷新完成后清除面板模型缓存，触发 bodyRegion 刷新
      _cachedPanelModel = nil
    }


    /// 获取贴纸列表
    var stickerMaterials: [CachedBeautyMaterial] {
      MaterialCatalog.shared.stickerMaterials
    }

    /// 兼容旧代码 - materials
    var materials: [CachedBeautyMaterial] {
        stickerMaterials
    }

    /// 本地导入贴纸列表（持久化，来自 `LocalStickerRepository`）。
    var localStickerItems: [LocalStickerRepository.LocalStickerItem] {
        LocalStickerRepository.shared.items
    }

    func getStickerDownloadState(for id: String) -> StickerDownloadState {
        MaterialCatalog.shared.stickerState(for: id).toStickerDownloadState()
    }

    func getLocalPath(for id: String) -> String? {
        MaterialCatalog.shared.stickerLocalPath(for: id)
    }

    /// 下载并应用贴纸
    func downloadAndApplySticker(id: String) async throws {
        let path = try await MaterialCatalog.shared.downloadSticker(id: id)
        FilterEngine.engine.filter.stiker.apply(path: path)
    }

    // MARK: - Style Filter (滤镜) - 新 API

    /// 获取可用滤镜列表
    var availableStyles: [CachedBeautyMaterial] {
        MaterialCatalog.shared.filterMaterials
    }

    /// 查询滤镜下载状态
    func getStyleDownloadState(for id: String) -> StickerDownloadState {
        MaterialCatalog.shared.filterState(for: id).toStickerDownloadState()
    }

    /// 获取滤镜本地路径
    func getLocalPathForStyle(for id: String) -> String? {
        MaterialCatalog.shared.filterLocalPath(for: id)
    }

    /// 下载并应用滤镜（统一走 filter.style，唯一带真实强度入口的抽象）
    func downloadAndApplyStyle(id: String) async throws {
        let path = try await MaterialCatalog.shared.downloadFilter(id: id)
        let style = FilterEngine.engine.filter.style
        style.selectedId = id
        style.value = .path(path: path)
        style.enable = true
    }

    var floatingPrimaryActionTitle: String {
        switch sourceType {
        case .camera:
            return "拍照"
        case .photo:
            return "下载"
        case .video:
            return "导出"
        }
    }

    private var _cachedPanelModel: LBBottomPanelScreenModel?
    private var _panelModelCacheKey: String = ""

    var currentPanelModel: LBBottomPanelScreenModel {
        let key = panelModelCacheKey()
        if _cachedPanelModel == nil || _panelModelCacheKey != key {
            _panelModelCacheKey = key
            _cachedPanelModel = panelMapper.makeScreenModel(from: self)
        }
        return _cachedPanelModel!
    }

    private func panelModelCacheKey() -> String {
        "\(activeTab)-\(selectedContentItemSource?.domainKey ?? "")-\(styleFilterCategorySelected)-\(leadingControlRefreshToken)-\(selectedMakeupCategoryID ?? "")-local\(LocalStickerRepository.shared.items.count)"
    }

    /// Resolves the slider UI position for a panel item source.
    ///
    /// Delegates to `LBBeautyController.sliderUIValue(for:state:)`, which reads directly from SDK subscripts.
    func sliderValue(for source: LBPanelItemSource) -> Float? {
        LBBeautyController.shared.sliderUIValue(for: source, state: self)
    }

    func faceKey(key: RoomFaceFilter.Key) -> String {
    String(describing: key)
    }
  
  func beautyKey(key: RoomBeautyFilter.Key) -> String {
    String(describing: key)
  }
  
  func qualityKey(key: RoomQulityFilter.Key) -> String {
    String(describing: key)
  }
  
  func styleKey(key: RoomStyleBeautyCase) -> String {
    String(describing: key)
  }

  func filterKey(key: RoomStyleFilterCase) -> String {
    String(describing: key)
  }

    /// Historically populated `sliderValues` from persistence. Now a no-op:
    /// `BeautyPreferenceStore.restoreAll()` already writes persisted values into
    /// the SDK at startup, and `sliderUIValue(for:state:)` reads them directly.
    func loadPersistedBeautyPreferences() {}

    // MARK: - Tab 操作方法

    func togglePrimaryTab(_ tab: PrimaryTab) {
        if isBottomPanelPresented && activeTab == tab {
            isBottomPanelPresented = false
            return
        }
      
      Task {
        switch tab {
        case .filter:
          await refreshMaterials()
          break
        case .stickerEffect:
          await refreshMaterials()
          break
        default:
          break
        }
      }
      
        activeTab = tab
        selectedContentItemSource = resolveSelection(for: tab)
        isBottomPanelPresented = true
    }

    func selectTab(_ tab: PrimaryTab) {
        activeTab = tab
        selectedContentItemSource = resolveSelection(for: tab)
        // 如果没有选中任何项目，确保 slider 不显示
        if selectedContentItemSource == nil {
            showsIntensitySlider = false
        }
    }

    func selectSubTab(_ subTab: String) {
        switch (activeTab, subTab) {
        case (.beauty, _):
            if let sub = PrimaryTab.BeautySubTab(rawValue: subTab) {
                activeTab = .beauty(sub)
                selectedContentItemSource = resolveSelection(for: activeTab)
            }
        case (.makeup, _):
            if let sub = PrimaryTab.MakeupSubTab(rawValue: subTab) {
                activeTab = .makeup(sub)
                // 进入单点妆时，设置默认选中的类别
                if sub == .single {
                    selectedMakeupCategoryID = MakeupCategory.all.first?.id
                }
                selectedContentItemSource = resolveSelection(for: activeTab)
            } else if let category = MakeupCategory.all.first(where: { $0.id == subTab || $0.name == subTab }) {
                activeTab = .makeup(.single)
                selectedMakeupCategoryID = category.id
                selectedContentItemSource = resolveSelection(for: activeTab)
            }
        case (.stickerEffect, _):
            if let sub = PrimaryTab.StickerEffectSubTab(rawValue: subTab) {
                activeTab = .stickerEffect(sub)
                selectedContentItemSource = resolveSelection(for: activeTab)
            }
        case (.filter, _):
            if subTab == FilterTab.filter.title {
                styleFilterCategorySelected = true
            } else if subTab == FilterTab.color.title {
                styleFilterCategorySelected = false
            }
        }
    }

    func selectPrimaryTab(_ tab: PrimaryTab) {
        activeTab = tab
        selectedContentItemSource = resolveSelection(for: tab)
    }

    func dismissBottomPanel() {
        isBottomPanelPresented = false
    }

    func selectContentItem(_ source: LBPanelItemSource) {
        selectedContentItemSource = source
        // 记下当前 tab 的选中（含显式“无”），供切走再切回时恢复。
        if let key = selectionMemoryKey(for: activeTab) {
            rememberedSelection[key] = source
        }
        let panel = currentPanelModel
        if let selectedItem = panel.contentItems.first(where: { $0.source == source }) {
            showsIntensitySlider = selectedItem.sliderValue != nil
        } else {
            showsIntensitySlider = false
        }
    }

    func resetCurrentSelection() {
        // 当前类重置：先失效本 tab 记忆，再回落默认，避免切回又“复活”旧选中。
        if let key = selectionMemoryKey(for: activeTab) {
            rememberedSelection.removeValue(forKey: key)
        }
        selectedContentItemSource = defaultSelectionSource(for: activeTab)
    }

    // MARK: - 每 tab 选中记忆（内存级）

    /// 记忆键。`beauty` 返回 nil（无“无”项、不参与记忆）；单点妆按分类细分，跨分类互不串。
    /// 用 `selectedMakeupCategoryID` 而非 `currentMakeupCategory`，避免依赖 `activeTab` 时序。
    private func selectionMemoryKey(for tab: PrimaryTab) -> String? {
        switch tab {
        case .beauty:
            return nil
        case .makeup(let sub):
            switch sub {
            case .style:
                return "makeup.style"
            case .single:
                let cat = selectedMakeupCategoryID ?? MakeupCategory.all.first?.id ?? "none"
                return "makeup.single.\(cat)"
            }
        case .filter:
            return "filter"
        case .stickerEffect(let sub):
            switch sub {
            case .sticker: return "se.sticker"
            case .effects: return "se.effects"
            case .virtualBackground: return "se.vbg"
            }
        }
    }

    /// 切 tab 时的选中解析：先取本会话记忆，未命中再回落既有默认
    /// （美妆/风格妆仍从 `BeautyPreferenceStore` 恢复，行为不回归）。
    private func resolveSelection(for tab: PrimaryTab) -> LBPanelItemSource? {
        if let key = selectionMemoryKey(for: tab), let remembered = rememberedSelection[key] {
            return remembered
        }
        return defaultSelectionSource(for: tab)
    }

    /// 清空全部会话记忆。一键重置引擎后调用，确保随后切 tab 全部回落“无”。
    func clearAllSelectionMemory() {
        rememberedSelection.removeAll()
    }

    /// 关闭某分类开关（引擎已清空该分类渲染）后清除其记忆，使切回显示“无”，与引擎一致。
    func clearSelectionMemory(forCategoryID categoryID: String) {
        switch categoryID {
        case "虚拟背景": rememberedSelection.removeValue(forKey: "se.vbg")
        case "特效": rememberedSelection.removeValue(forKey: "se.effects")
        case "贴纸": rememberedSelection.removeValue(forKey: "se.sticker")
        default: break
        }
    }

    private func defaultSelectionSource(for tab: PrimaryTab) -> LBPanelItemSource? {
        switch tab {
        case .beauty:
            // FaceParamItem 没有"无"选项，不自动选中任何项目
            return nil
        case .makeup(let sub):
            if sub == .style {
                // 从持久化数据恢复风格妆选中状态
                if let entry = BeautyPreferenceStore.shared.loadStyleBeauty(),
                   entry.selectedCase != "none" {
                    return .stylePreset(entry.selectedCase)
                }
                // StylePresetItem.all.first 就是"无"
                return .stylePreset("none")
            } else {
              guard let category = currentMakeupCategory else {
                return nil
              }
                // 从持久化数据恢复单点妆选中状态
                if let entry = BeautyPreferenceStore.shared.loadMakeup(),
                   let categoryEntry = entry.categories[BeautyPreferenceStore.shared.beautyKey(key: category.key)],
                   categoryEntry.styleID != "none" {
                    return .makeup(categoryID: category.id, styleID: categoryEntry.styleID)
                }
                // 单点妆的首个样式也是"无"
                if let firstStyle = category.styles.first, firstStyle.id == "none" {
                    return .makeup(categoryID: category.id, styleID: "none")
                }
                return nil
            }
        case .filter:
            // FilterPresetItem.all.first 就是"无"
            return .filter("lb_none")
        case .stickerEffect(let sub):
            switch sub {
            case .sticker:
                return .sticker("lb_none")
            case .effects:
                // EffectItem.all.first 就是"无"
                return .effect("none")
            case .virtualBackground:
                // VirtualBGItem.all.first 就是"无"
                return .virtualBackground("none")
            }
        }
    }

    var currentMakeupCategory: MakeupCategory? {
        guard makeupSubTab == .single else { return nil }
        if let categoryID = selectedMakeupCategoryID {
            return MakeupCategory.all.first(where: { $0.id == categoryID }) ?? MakeupCategory.all.first
        }
        return MakeupCategory.all.first
    }
}

// MARK: - UnifiedStickerState 扩展

extension UnifiedStickerState {
    func toStickerDownloadState() -> StickerDownloadState {
        switch self {
        case .notDownloaded:
            return .notDownloaded
        case .downloading(let progress):
            return .downloading(progress: Float(progress))
        case .downloaded:
            return .downloaded
        case .failed:
            return .failed
        @unknown default:
          return .notDownloaded
        }
    }
}
