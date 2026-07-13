import Foundation
import UIKit
import gpupixel
import Combine

@MainActor
final class LBBeautyController: ObservableObject {
    
    // MARK: - Singleton
    
    static let shared = LBBeautyController()
    
    // MARK: - Published Properties
    
    @Published var isFaceEnabled: Bool = false
    @Published var isBeautyEnabled: Bool = false
    @Published var isStyleEnabled: Bool = false
    @Published var isEffectEnabled: Bool = false
    
    @Published var currentFilterPreset: RoomStyleFilterCase = .none
    @Published var currentStylePreset: RoomStyleBeautyCase = .none
    
    // MARK: - Private Properties
    
    private var isInitialized: Bool = false
    
    // MARK: - Initialization
    
    private init() {}
    
    // MARK: - Setup

    func setup() {
        guard !isInitialized else { return }
        isInitialized = true
    }
    
    // MARK: - Face Beautification
    
    func setFaceParam(_ key: RoomFaceFilter.Key, value: Float) {
        FilterEngine.engine.filter.face[key] = value
    }
    
    func enableFace(_ enabled: Bool) {
        FilterEngine.engine.filter.face.enable = enabled
        isFaceEnabled = enabled
    }

    func resetFace() {
        FilterEngine.engine.filter.face.reset()
        isFaceEnabled = false
    }
    
    // MARK: - Style Beauty Presets
    
    func applyStylePreset(_ preset: RoomStyleBeautyCase, intensity: Float = 0.5) {
        FilterEngine.engine.filter.styleBeauty.value = preset
        FilterEngine.engine.filter.styleBeauty[preset, .value] = intensity
        currentStylePreset = preset
        isStyleEnabled = true
    }
    
    func setStyleIntensity(_ intensity: Float) {
        guard currentStylePreset != .none else { return }
        FilterEngine.engine.filter.styleBeauty[FilterEngine.engine.filter.styleBeauty.value, .value] = intensity
    }
    
    func setStyleFilterIntensity(_ intensity: Float) {
        guard currentStylePreset != .none else { return }
        FilterEngine.engine.filter.styleBeauty[FilterEngine.engine.filter.styleBeauty.value, .filter] = intensity
    }
    
    func resetStyle() {
        FilterEngine.engine.filter.styleBeauty.value = .none
        currentStylePreset = .none
        isStyleEnabled = false
    }
    
    func enableStyleBeauty(_ enabled: Bool) {
        FilterEngine.engine.filter.styleBeauty.enable = enabled
        isStyleEnabled = enabled
    }
    
    // MARK: - Style (滤镜) - 新 API

    /// 获取可用滤镜列表
    var availableStyles: [CachedBeautyMaterial] {
        MaterialCatalog.shared.filterMaterials
    }

    /// 应用滤镜（下载并按本地路径应用；统一走 filter.style，唯一带真实强度入口的抽象）
    func applyStyle(_ styleId: String) async throws {
        let path = try await MaterialCatalog.shared.downloadFilter(id: styleId)
        let style = FilterEngine.engine.filter.style
        style.selectedId = styleId
        style.value = .path(path: path)
        style.enable = true
        currentFilterPreset = .none
        isStyleEnabled = true
    }

    /// 查询滤镜下载状态
    func styleState(for id: String) -> UnifiedStickerState {
        MaterialCatalog.shared.filterState(for: id)
    }

    /// 设置独立滤镜强度：写 filter.style（styleChange() 会用真实 level 调 setLookupPath）。
    /// 不带风格妆的 currentStylePreset guard —— 与风格妆的 setStyleIntensity 是不同概念。
    func setFilterIntensity(_ intensity: Float) {
        let style = FilterEngine.engine.filter.style
        style[style.value] = intensity
    }

    func resetFilter() {
        FilterEngine.engine.filter.style.value = .none
        FilterEngine.engine.filter.style.enable = false
        currentFilterPreset = .none
        isStyleEnabled = false
    }

    func enableFilter(_ enabled: Bool) {
        FilterEngine.engine.filter.style.enable = enabled
        isStyleEnabled = enabled
    }

    func enableQuality(_ enabled: Bool) {
        FilterEngine.engine.filter.quality.enable = enabled
    }
    
    // MARK: - Makeup Effects
    
    func setLipstick(_ style: BeautyLipstickStyle) {
        FilterEngine.engine.filter.beauty.lipstickStyle = style
        isBeautyEnabled = true
    }
    
    func setBlush(_ style: BeautyBlushStyle) {
        FilterEngine.engine.filter.beauty.blushStyle = style
        isBeautyEnabled = true
    }
    
    func setEyeShadow(_ style: BeautyEyeshadowStyle) {
        FilterEngine.engine.filter.beauty.eyeShadowStyle = style
        isBeautyEnabled = true
    }
    
    func setEyeLines(_ style: BeautyEyelinesStyle) {
        FilterEngine.engine.filter.beauty.eyeLinesStyle = style
        isBeautyEnabled = true
    }
    
    func setLash(_ style: BeautyLashStyle) {
        FilterEngine.engine.filter.beauty.lashStyle = style
        isBeautyEnabled = true
    }
    
    func setBrow(_ style: BeautyBrowStyle) {
        FilterEngine.engine.filter.beauty.browStyle = style
        isBeautyEnabled = true
    }

    func setMakeupIntensity(_ key: RoomBeautyFilter.Key, value: Float) {
        FilterEngine.engine.filter.beauty[key] = value
        isBeautyEnabled = true
    }
    
    func resetMakeup() {
        FilterEngine.engine.filter.beauty.lipstickStyle = .none
        FilterEngine.engine.filter.beauty.blushStyle = .none
        FilterEngine.engine.filter.beauty.eyeShadowStyle = .none
        FilterEngine.engine.filter.beauty.eyeLinesStyle = .none
        FilterEngine.engine.filter.beauty.lashStyle = .none
        FilterEngine.engine.filter.beauty.browStyle = .none
        FilterEngine.engine.filter.beauty.enable = false
        isBeautyEnabled = false
    }
    
    func enableMakeup(_ enabled: Bool) {
        FilterEngine.engine.filter.beauty.enable = enabled
        isBeautyEnabled = enabled
    }
    
    // MARK: - Visual Effects
    
    func applyEffect(_ effect: RoomEffectFilterCase) {
        FilterEngine.engine.filter.effect.value = effect
        isEffectEnabled = effect != .none
    }

    /// Apply the 特效「镜像」(SDK `.Flip`) effect. The `.Flip` case only mirrors the image
    /// when its `flipFlag` param is set to 1.0 — without it the effect renders nothing. This
    /// is the single place that owns that requirement (the previously-orphaned
    /// `toggleFlipCamera` is gone). Independent of 顶栏「翻转」(geometric), so both can stack.
    func applyMirrorEffect() {
        FilterEngine.engine.filter.effect.value = .Flip
        FilterEngine.engine.filter.effect.setParam(key: .flipFlag, value: 1.0)
        isEffectEnabled = true
    }
    
    func enableEffect(_ enabled: Bool) {
        FilterEngine.engine.filter.effect.enable = enabled
        isEffectEnabled = enabled
    }
    
    func enableVirtualBackground(_ enabled: Bool) {
        FilterEngine.engine.filter.virtualBackground.enable = enabled
    }
    
    // MARK: - Virtual Background
    
    func setVirtualBackgroundBlur() {
        FilterEngine.engine.filter.virtualBackground.value = .blur
    }
    
    func setVirtualBackgroundImage(_ image: VirtualBGImage) {
      FilterEngine.engine.filter.virtualBackground.value = .img(lbImage(image.rawValue))
    }
    
    func setVirtualBackgroundImage(_ image: UIImage) {
        FilterEngine.engine.filter.virtualBackground.value = .img(image)
    }
    
    func disableVirtualBackground() {
        FilterEngine.engine.filter.virtualBackground.value = .none
        FilterEngine.engine.filter.virtualBackground.enable = false
    }
    
    // MARK: - Sticker (贴纸) - 新 API

    /// 获取可用贴纸列表
    var availableStickers: [CachedBeautyMaterial]? {
        MaterialCatalog.shared.stickerMaterials
    }

    /// 下载并应用贴纸
    func downloadAndApplySticker(_ stickerId: String) async throws {
        let path = try await MaterialCatalog.shared.downloadSticker(id: stickerId)
        FilterEngine.engine.filter.stiker.value = .path(path: path)
        FilterEngine.engine.filter.stiker.enable = true
    }

    /// 应用本地路径贴纸
    func applySticker(_ path: String) {
        FilterEngine.engine.filter.stiker.value = .path(path: path)
        FilterEngine.engine.filter.stiker.enable = true
    }

    /// 禁用贴纸
    func disableSticker() {
        FilterEngine.engine.filter.stiker.value = .none
        FilterEngine.engine.filter.stiker.enable = false
    }
    
    // MARK: - Quality Adjustment
    
    func setQualityParam(_ key: RoomQulityFilter.Key, value: Float) {
        FilterEngine.engine.filter.quality[key] = value
    }
    
    func setTemperature(_ value: Float) {
        FilterEngine.engine.filter.quality[.temperature] = value
    }
    
    func setBrightness(_ value: Float) {
        FilterEngine.engine.filter.quality[.brightness] = value
    }
    
    func setContrast(_ value: Float) {
        FilterEngine.engine.filter.quality[.contrast] = value
    }
    
    func setSaturation(_ value: Float) {
        FilterEngine.engine.filter.quality[.saturation] = value
    }
    
    func setExposure(_ value: Float) {
        FilterEngine.engine.filter.quality[.exposure] = value
    }
    
    func setVignette(_ value: Float) {
        FilterEngine.engine.filter.quality[.vignette] = value
    }
    
    func resetQuality() {
        FilterEngine.engine.filter.quality.reset()
    }
    
    // MARK: - Global Reset & Clear

    func resetAll() {
        resetFace()
        resetStyle()
        resetFilter()
        resetMakeup()
        applyEffect(.none)
        disableVirtualBackground()
        resetQuality()
    }

    func clear() {
        FilterEngine.engine.filter.clear()
    }

    // MARK: - UI Slider Value Resolution

    /// Resolves the slider UI position for a given panel item source.
    ///
    /// SDK is the single source of truth — all mapping logic lives in SDK subscripts.
    /// Project side no longer wraps OFF/ON branching or hardcoded defaults.
    ///
    /// Sources without a strength parameter (sticker / virtualBackground / none) return nil.
    func sliderUIValue(for source: LBPanelItemSource, state: LBEditorState) -> Float? {
        switch source {
        case .face(let id):
            guard let item = FaceParamItem.all.first(where: { $0.id == id }) else { return nil }
            return item.key.normalizedValue(from: FilterEngine.engine.filter.face[item.key])

        case .stylePreset(let id):
            guard let item = StylePresetItem.all.first(where: { $0.id == id }),
                  item.case != .none else { return nil }
            return FilterEngine.engine.filter.styleBeauty[item.case, .value]

        case .makeup(let categoryID, _):
            guard let category = MakeupCategory.all.first(where: { $0.id == categoryID }) else { return nil }
            return FilterEngine.engine.filter.beauty[category.key]

        case .filter:
            let style = FilterEngine.engine.filter.style
            return style[style.value]

        case .color(let id):
            guard let item = ColorParamItem.all.first(where: { $0.id == id }) else { return nil }
            return item.key.normalizedValue(from: FilterEngine.engine.filter.quality[item.key])

        case .effect(let id):
            guard let item = EffectItem.all.first(where: { $0.id == id }),
                  item.isParameterized,
                  let param = item.params?.first else { return nil }
            let sdkValue = FilterEngine.engine.filter.effect.getParam(
                key: RoomEffectParamKey(rawValue: param.key)!
            )
            return (sdkValue - param.min) / (param.max - param.min)

        case .virtualBackground, .sticker, .customAction:
            return nil
        }
    }

}

extension LBEditorState {
    /// Returns true if the leading switch for the given category is currently ON.
    ///
    /// Mirrors the precedence used by `LBBottomPanelMapper.leadingControlState`:
    /// - "基础" and "高级" share a single `faceEnabled` flag.
    /// - Other categories read their own entry from `enabledCategories`.
    /// - First-time access (no persisted state) defaults to OFF.
    func isLeadingControlOn(for categoryID: String) -> Bool {
        let store = BeautyPreferenceStore.shared
        guard store.hasPersistedSwitchState(for: categoryID) else { return false }
        if categoryID == "基础" || categoryID == "高级" {
            return store.loadFaceEnabled()
        }
        return store.loadEnabled(categoryID: categoryID)
    }
}
