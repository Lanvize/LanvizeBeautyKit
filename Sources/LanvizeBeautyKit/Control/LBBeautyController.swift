import Foundation
import UIKit
internal import gpupixel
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
        Self.stkdiagAfterDownload(kind: "filter", id: styleId, path: path)
        let style = FilterEngine.engine.filter.style
        style.selectedId = styleId
        Self.stkdiag(phase: "app.apply.set", "kind=filter id=\(styleId) enableWas=\(style.enable)")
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

    /// Apply the 特效「镜像」(SDK `.Flip`) effect for the current display rotation.
    ///
    /// The `.Flip` case only mirrors when its axis flags are set. Because the mirror runs in
    /// content (buffer) space *before* the host's geometric rotation, the axis that reads as
    /// a horizontal mirror on screen depends on the display rotation θ: X for 0°/180°, Y for
    /// 90°/270° (see `FilterVideoRotation.mirrorEffectAxisFlags`). Passing the current θ keeps
    /// the mirror horizontal on screen at every rotation — preview and export alike (WYSIWYG).
    ///
    /// Only sets `effect.value`/axis flags; never touches the app-layer geometric `isFlipped`
    /// (顶栏「翻转」). The two mirrors stay independent layers.
    func applyMirrorEffect(for rotation: FilterVideoRotation) {
        FilterEngine.engine.filter.effect.value = .Flip
        let axis = rotation.mirrorEffectAxisFlags
        FilterEngine.engine.filter.effect.setParam(key: .flipFlag, value: axis.flipX)
        FilterEngine.engine.filter.effect.setParam(key: .flipYFlag, value: axis.flipY)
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
        Self.stkdiagAfterDownload(kind: "sticker", id: stickerId, path: path)
        let stiker = FilterEngine.engine.filter.stiker
        Self.stkdiag(phase: "app.apply.set(A)", "kind=sticker id=\(stickerId) enableWas=\(stiker.enable)")
//        stiker.value = .path(path: path)
//        stiker.enable = true
        // 诊断 A/B：+300ms 后重设同 path。首次不显示、此次显示 ⇒ 首次 apply 就绪竞态。
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            Self.stkdiag(phase: "app.reapply(B,+300ms)", "kind=sticker id=\(stickerId)")
            FilterEngine.engine.filter.stiker.apply(path: path)
        }
    }

    // MARK: - 🔶STKDIAG 统一诊断日志（临时探针，定位"下载完成后首次不自动应用"竞态）
    //
    // 统一前缀 `🔶STKDIAG`，全链路（App / gpupixel Swift / ObjC / C++）可用 `grep 🔶STKDIAG` 串起。
    // A = 首次 apply（下载完成瞬间），B = +300ms 重设。对比 A/B 两次在 C++ 侧的
    // framebuffer 尺寸 / 人脸关键点 / 几何是否建成，即可判定首次 apply 的就绪竞态。
    // 定位后整体移除本探针与两处 +300ms 重设。
    nonisolated static func stkdiag(phase: String, _ msg: String) {
        print("🔶STKDIAG phase=\(phase) \(msg) thread=\(Thread.isMainThread ? "main" : "bg")")
    }

    nonisolated static func stkdiagAfterDownload(kind: String, id: String, path: String) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: path, isDirectory: &isDir)
        let attrs = try? fm.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
        stkdiag(phase: "app.download.ret",
                "kind=\(kind) id=\(id) exists=\(exists) isDir=\(isDir.boolValue) size=\(size) path=\(path)")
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

    // MARK: - Compare Hold Bypass (按住对比)

    /// Snapshot of every render module's `enable` flag, captured when the "hold to
    /// compare" gesture begins so it can be faithfully restored on release. Covers the
    /// exact set of modules `RoomVideoFilterConfig.clear()` touches.
    private struct CompareBypassSnapshot {
        let face: Bool
        let style: Bool
        let virtualBackground: Bool
        let effect: Bool
        let quality: Bool
        let stiker: Bool
        let beauty: Bool
        let styleBeauty: Bool
        let styleEffect: Bool
    }

    private var compareBypassSnapshot: CompareBypassSnapshot?

    /// Begins "hold to compare": snapshots the current per-module `enable` flags, then
    /// temporarily disables them so the preview shows the untouched original. Values,
    /// selections and persistence are left untouched — this is a pure visual bypass, not
    /// a destroy/rebuild. Idempotent: a second begin without an intervening end keeps the
    /// original snapshot (never overwrites it with the already-disabled state).
    func beginCompareBypass() {
        guard compareBypassSnapshot == nil else { return }
        let filter = FilterEngine.engine.filter
        compareBypassSnapshot = CompareBypassSnapshot(
            face: filter.face.enable,
            style: filter.style.enable,
            virtualBackground: filter.virtualBackground.enable,
            effect: filter.effect.enable,
            quality: filter.quality.enable,
            stiker: filter.stiker.enable,
            beauty: filter.beauty.enable,
            styleBeauty: filter.styleBeauty.enable,
            styleEffect: filter.styleEffect.enable
        )
        filter.face.enable = false
        filter.style.enable = false
        filter.virtualBackground.enable = false
        filter.effect.enable = false
        filter.quality.enable = false
        filter.stiker.enable = false
        filter.beauty.enable = false
        filter.styleBeauty.enable = false
        filter.styleEffect.enable = false
    }

    /// Ends "hold to compare": restores every module's `enable` flag exactly as captured
    /// at `beginCompareBypass`. No-op when there is no active snapshot (unbalanced end).
    func endCompareBypass() {
        guard let snapshot = compareBypassSnapshot else { return }
        let filter = FilterEngine.engine.filter
        filter.face.enable = snapshot.face
        filter.style.enable = snapshot.style
        filter.virtualBackground.enable = snapshot.virtualBackground
        filter.effect.enable = snapshot.effect
        filter.quality.enable = snapshot.quality
        filter.stiker.enable = snapshot.stiker
        filter.beauty.enable = snapshot.beauty
        filter.styleBeauty.enable = snapshot.styleBeauty
        filter.styleEffect.enable = snapshot.styleEffect
        compareBypassSnapshot = nil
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
