import Foundation
import UIKit
internal import gpupixel

@MainActor
final class BeautyCoordinator: ObservableObject {
    
    let beautyController: LBBeautyController
    private let preferenceStore: BeautyPreferenceStore
    /// 预览层能力桥（去相机耦合）。通话上下文注入 nil（虚拟背景由 AV 管线自行驱动）；
    /// 美颜预览上下文注入 `LBMediaController`。原直接引用已替换为此协议。
    private weak var mediaController: BeautyPreviewBridge?
    
    init(
        beautyController: LBBeautyController = .shared,
        preferenceStore: BeautyPreferenceStore = .shared,
        mediaController: BeautyPreviewBridge? = nil
    ) {
        self.beautyController = beautyController
        self.preferenceStore = preferenceStore
        self.mediaController = mediaController
    }
    
    // MARK: - Startup Restoration
    
    /// Restores persisted state from UserDefaults to SDK.
    /// Called when camera/setup is initialized.
    func restorePersistedState() {
        // 1. Setup SDK
        beautyController.setup()

        // 2. Restore parameter values / selections only (never touches `enable`).
        preferenceStore.restoreAll()

        // 3. Authoritatively sync every module's enable from its persisted switch.
        //    Runs last so the switch state — not any restore step — is the single
        //    source of truth for whether a module renders.
        syncAllEnabledFromStore()
    }

    /// Categories that own an SDK enable switch (excludes 基础/高级 which share the
    /// unified face switch, handled separately; excludes 贴纸/虚拟背景 which are driven
    /// by item selection rather than a persisted enable flag).
    private static let switchableCategoryIDs = ["风格妆", "单点妆", "滤镜", "画质", "特效"]

    /// Applies the persisted enable switch for every switchable category to the SDK,
    /// defaulting to disabled when a switch has never been toggled. This is the
    /// authoritative enable step for startup restoration.
    func syncAllEnabledFromStore() {
        // Unified face switch drives both "基础" and "高级".
        beautyController.enableFace(preferenceStore.loadFaceEnabled())

        for categoryID in Self.switchableCategoryIDs {
            syncEnabledToSDK(categoryID: categoryID, isOn: preferenceStore.loadEnabled(categoryID: categoryID))
        }
    }
    
    // MARK: - Toggle Category
    
    /// Toggles the enabled/disabled state for a category.
    func toggleCategory(_ categoryID: String, isOn: Bool) {
        // "基础" and "高级" share the same face enabled state
        if categoryID == "基础" || categoryID == "高级" {
            preferenceStore.saveFaceEnabled(isOn)
            print("[GPIPixel] 效果 : \(categoryID)  switch update : \(isOn)")
            syncEnabledToSDK(categoryID: categoryID, isOn: isOn)
        } else {
            preferenceStore.saveEnabled(categoryID: categoryID, isOn: isOn)
            print("[GPIPixel] 效果 : \(categoryID)  switch update : \(isOn)")
            syncEnabledToSDK(categoryID: categoryID, isOn: isOn)
        }
    }
    
    // MARK: - Apply Selection

    /// Applies the selected item to SDK and persists.
    func applySelection(_ source: LBPanelItemSource, state: LBEditorState) {
        // 两级鉴权：未授权项一律短路——不写 SDK、不改选中态、不持久化。
        // 此处静默跳过（覆盖启动恢复 / 子 tab 重应用等非点击路径）；面向用户的
        // 「该功能未授权」toast 由显式点击入口（LBEditorViewController）负责。
        guard BeautyAuthorizationService.shared.isItemAuthorized(source) else { return }

        state.selectContentItem(source)

        switch source {
        case .face(let id):
            applyFaceSelection(id, state: state)
        case .stylePreset(let id):
            applyStylePresetSelection(id, state: state)
        case .makeup(let categoryID, let styleID):
            applyMakeupSelection(categoryID: categoryID, styleID: styleID, state: state)
        case .filter(let id):
            applyFilterSelection(id, state: state)
        case .color(let id):
            applyColorSelection(id, state: state)
        case .effect(let id):
            applyEffectSelection(id, state: state)
        case .virtualBackground(let id):
            applyVirtualBackgroundSelection(id, state: state)
        case .sticker(let id):
            applyStickerSelection(id, state: state)
        case .customAction:
            break
        }
    }

    // MARK: - Apply Slider Change
    
    /// Applies slider value change to SDK and persists.
    func applySliderChange(sliderId: String, value: Float, state: LBEditorState) {
        guard let source = state.selectedContentItemSource else { return }

        // Handle dual sliders for style makeup
        if case .stylePreset(let presetId) = source {
            if sliderId.hasSuffix("-filter") {
                applyStyleMakeupFilterSlider(presetId: presetId, value: value, state: state)
                return
            } else if sliderId.hasSuffix("-beauty") {
                applyStyleMakeupBeautySlider(presetId: presetId, value: value, state: state)
                return
            }
        }

        // The legacy `state.sliderValues` cache is gone — writes go directly to
        // the SDK and persistence, and the UI reflects them via the next render pass.

        switch source {
        case .face(let id):
            applyFaceSliderChange(id, value: value)
        case .stylePreset(let id):
            applyStylePresetSliderChange(id, value: value, state: state)
        case .makeup(let categoryID, let styleID):
            applyMakeupSliderChange(categoryID: categoryID, styleID: styleID, value: value)
        case .filter(let id):
            applyFilterSliderChange(id, value: value)
        case .color(let id):
            applyColorSliderChange(id, value: value)
        case .effect(let id):
            applyEffectSliderChange(id, value: value)
        case .virtualBackground, .sticker, .customAction:
            break
        }
    }
    
    // MARK: - Reset Selection
    
    /// Resets the current selection to default values.
    func resetCurrentSelection(_ source: LBPanelItemSource?, state: LBEditorState) {
        guard let source = source else {
            state.resetCurrentSelection()
            return
        }
        
        switch source {
        case .face(let id):
            resetFaceSelection(id, state: state)
        case .stylePreset(let id):
            resetStylePresetSelection(id, state: state)
        case .makeup(let categoryID, let styleID):
            resetMakeupSelection(categoryID: categoryID, styleID: styleID, state: state)
        case .filter(let id):
            resetFilterSelection(id, state: state)
        case .color(let id):
            resetColorSelection(id, state: state)
        case .effect(let id):
            resetEffectSelection(id, state: state)
        case .virtualBackground, .sticker, .customAction:
            break
        }
        
        state.resetCurrentSelection()
    }
    
    // MARK: - Reset Enabled Effects

    /// Resets only the enabled beauty effect tabs to SDK initial values.
    /// Returns the set of category IDs that were reset.
    /// - Parameter state: Editor state, used to determine if sticker is active.
    func resetEnabledEffects(state: LBEditorState) -> Set<String> {
        let enabled = preferenceStore.loadEnabledCategories().categories
        var resetCategories = Set<String>()

        // Face: "基础" and "高级" share the same face enabled state
      beautyController.resetFace()
      beautyController.enableFace(false)
      preferenceStore.clearFace()
      preferenceStore.clearFaceEnabled()
      resetCategories.insert("基础")
      resetCategories.insert("高级")

        if enabled["风格妆"] ?? false {
            beautyController.resetStyle()
            beautyController.enableStyleBeauty(false)
            preferenceStore.clearStyleBeauty()
            preferenceStore.clearEnabledCategory("风格妆")
            resetCategories.insert("风格妆")
        }

        if enabled["单点妆"] ?? false {
            beautyController.resetMakeup()
            beautyController.enableMakeup(false)
            preferenceStore.clearMakeup()
            preferenceStore.clearEnabledCategory("单点妆")
            resetCategories.insert("单点妆")
        }

        if enabled["滤镜"] ?? false {
            beautyController.resetFilter()
            beautyController.enableFilter(false)
            preferenceStore.clearEnabledCategory("滤镜")
            resetCategories.insert("滤镜")
        }

        if enabled["画质"] ?? false {
            beautyController.resetQuality()
            beautyController.enableQuality(false)
            preferenceStore.clearColor()
            preferenceStore.clearEnabledCategory("画质")
            resetCategories.insert("画质")
        }

        if enabled["特效"] ?? false {
            beautyController.applyEffect(.none)
            beautyController.enableEffect(false)
            preferenceStore.clearEffects()
            preferenceStore.clearEnabledCategory("特效")
            resetCategories.insert("特效")
        }

        if enabled["虚拟背景"] ?? false {
            beautyController.disableVirtualBackground()
            beautyController.enableVirtualBackground(false)
            preferenceStore.clearEnabledCategory("虚拟背景")
            resetCategories.insert("虚拟背景")
        }

        // Sticker: no toggle switch — determine active by whether a valid sticker is selected
        if let activeID = activeStickerID(from: state), activeID != "lb_none" {
            beautyController.disableSticker()
            preferenceStore.clearSelectedSticker()
            resetCategories.insert("贴纸")
        }

        // 引擎已被一键清空：同步失效每 tab 选中记忆，避免切回“复活”不再渲染的选中。
        state.clearAllSelectionMemory()

        return resetCategories
    }

    // MARK: - Reset Current Category

    /// Resets every effect parameter within a single category (the current sub-tab)
    /// back to its default value WITHOUT changing any enable switch state or its
    /// persisted switch flag. This is the "reset current type" behavior: broader than
    /// resetting one selected effect, narrower than the global `resetEnabledEffects`.
    ///
    /// For value-bearing categories (基础/高级, 单点妆, 画质) defaults are written back to
    /// persistence so they survive a relaunch; content-type categories fall back to their
    /// existing "none" reset helpers, which never clear the switch persistence.
    func resetCurrentCategory(categoryID: String, state: LBEditorState) {
        switch categoryID {
        case "基础", "高级":
            // 基础/高级 share one linked face switch, so either tab resets ALL face params.
            for item in FaceParamItem.all {
                beautyController.setFaceParam(item.key, value: item.key.initial)
                preferenceStore.saveFaceParam(key: item.key, value: item.key.initial)
            }

        case "单点妆":
            // Reset every makeup sub-category (口红/眼影/腮红…) to "无" + 0.0 intensity.
            for category in MakeupCategory.all {
                guard let noneStyle = category.styles.first(where: { $0.id == "none" }) else { continue }
                applyMakeupIntensity(category: category, style: noneStyle, intensity: 0.0)
            }

        case "画质":
            // Restore all quality params to default and persist so relaunch stays default.
            for item in ColorParamItem.all {
                applyColorItemRaw(item, sdkValue: item.key.initial)
            }

        case "风格妆":
            beautyController.resetStyle()
            preferenceStore.clearStyleBeauty()

        case "滤镜":
            resetFilter()

        case "特效":
            beautyController.applyEffect(.none)
            preferenceStore.clearEffects()

        case "虚拟背景":
            beautyController.disableVirtualBackground()

        case "贴纸":
            disableSticker()

        default:
            break
        }
    }

    // MARK: - Private: Sticker Active Detection

    /// Returns the active sticker ID if one is currently selected, nil otherwise.
    /// Uses a strict definition: .sticker(id) in UI source, ignoring download status.
    private func activeStickerID(from state: LBEditorState) -> String? {
        // 1) Primary: UI selected state (strict — no download check)
        if case .sticker(let id) = state.selectedContentItemSource {
            return id
        }
        // 2) Fallback: persisted last selection (covers tab-switch scenario)
        return preferenceStore.loadSelectedSticker()
    }
    
    // MARK: - Private: Sync Enabled to SDK

    private func syncEnabledToSDK(categoryID: String, isOn: Bool) {
        switch categoryID {
        case "基础", "高级":
            beautyController.enableFace(isOn)
        case "风格妆":
            beautyController.enableStyleBeauty(isOn)
        case "单点妆":
            beautyController.enableMakeup(isOn)
        case "滤镜":
            beautyController.enableFilter(isOn)
        case "画质":
            beautyController.enableQuality(isOn)
        case "特效":
            beautyController.enableEffect(isOn)
        case "虚拟背景":
            if isOn {
                beautyController.enableVirtualBackground(true)
            } else {
                beautyController.disableVirtualBackground()
            }
        case "贴纸":
            // Sticker is controlled by item selection
            break
        default:
            break
        }
    }
    
    // MARK: - Private: Face
    
    private func applyFaceSelection(_ id: String, state: LBEditorState) {
        guard let item = FaceParamItem.all.first(where: { $0.id == id }) else { return }
        // Rule A: persisted value wins; otherwise fall back to the SDK factory default.
        // `key.initial` is already expressed in the post-`toSDK` coordinate space.
        let sdkValue = BeautyPreferenceStore.shared.loadFaceParam(key: item.key) ?? item.key.initial
        beautyController.setFaceParam(item.key, value: sdkValue)
        preferenceStore.saveFaceParam(key: item.key, value: sdkValue)
    }

    private func applyFaceSliderChange(_ id: String, value: Float) {
        guard let item = FaceParamItem.all.first(where: { $0.id == id }) else { return }
        let sdkValue = item.key.rawValue(fromNormalized: value)
        
        beautyController.setFaceParam(item.key, value: sdkValue)
        preferenceStore.saveFaceParam(key: item.key, value: sdkValue)
    }

    private func resetFaceSelection(_ id: String, state: LBEditorState) {
        guard let item = FaceParamItem.all.first(where: { $0.id == id }) else { return }
        let defaultValue = item.key.initial
        beautyController.setFaceParam(item.key, value: defaultValue)
        preferenceStore.saveFaceParam(key: item.key, value: defaultValue)
    }
    
    // MARK: - Private: Style Preset
    
    private func applyStylePresetSelection(_ id: String, state: LBEditorState) {
        guard let item = StylePresetItem.all.first(where: { $0.id == id }) else { return }
        if item.case == .none {
            beautyController.resetStyle()
            preferenceStore.clearStyleBeauty()
            return
        }
        // Rule A: prefer the persisted intensity, otherwise fall back to the SDK factory
        // initial. The current "filter" intensity is read directly from the SDK to avoid
        // a stale `selectedStyleBeautyFilterValue` cache.
        let value = BeautyPreferenceStore.shared.loadStyleBeauty()?.payload.value
            ?? item.case.getInitial(.value)
        let filterValue = FilterEngine.engine.filter.styleBeauty[item.case, .filter]
        beautyController.applyStylePreset(item.case, intensity: value)
        beautyController.enableMakeup(false)
        beautyController.enableStyleBeauty(true)
    }

    private func applyStyleMakeupFilterSlider(presetId: String, value: Float, state: LBEditorState) {
        if let item = StylePresetItem.all.first(where: { $0.id == presetId }), item.case != .none {
            beautyController.setStyleFilterIntensity(value)
            // Persist alongside the (still-valid) main slider value from the SDK.
            let currentValue = FilterEngine.engine.filter.styleBeauty[item.case, .value]
            preferenceStore.saveStyleBeauty(selectedCase: item.case, value: currentValue, filter: value)
        }
    }

    private func applyStyleMakeupBeautySlider(presetId: String, value: Float, state: LBEditorState) {
        if let item = StylePresetItem.all.first(where: { $0.id == presetId }), item.case != .none {
            beautyController.setStyleIntensity(value)
            let currentFilter = FilterEngine.engine.filter.styleBeauty[item.case, .filter]
            preferenceStore.saveStyleBeauty(selectedCase: item.case, value: value, filter: currentFilter)
        }
    }

    private func applyStylePresetSliderChange(_ id: String, value: Float, state: LBEditorState) {
        guard let item = StylePresetItem.all.first(where: { $0.id == id }), item.case != .none else { return }
        beautyController.setStyleIntensity(value)
        let currentFilter = FilterEngine.engine.filter.styleBeauty[item.case, .filter]
        preferenceStore.saveStyleBeauty(selectedCase: item.case, value: value, filter: currentFilter)
    }
    
    private func resetStylePresetSelection(_ id: String, state: LBEditorState) {
        guard let item = StylePresetItem.all.first(where: { $0.id == id }), item.case != .none else { return }
        // Reset to SDK default: "none" style (disables style beauty effect)
        beautyController.resetStyle()
        preferenceStore.clearStyleBeauty()
    }
    
    // MARK: - Private: Makeup
    
    private func applyMakeupSelection(categoryID: String, styleID: String, state: LBEditorState) {
        guard let category = MakeupCategory.all.first(where: { $0.id == categoryID }),
              let style = category.styles.first(where: { $0.id == styleID }) else { return }
        // Rule A: persisted intensity wins, otherwise use the SDK factory initial (0.5).
        let intensity = BeautyPreferenceStore.shared.loadMakeupEntry(for: category.key)?.intensity ?? 0.5
        applyMakeupStyle(category: category, style: style, intensity: intensity)
        // "无" style only clears its own effect; it must not touch the opposite mutex
        // switch ("neither enabled" is a valid state).
        guard styleID != "none" else { return }
        // Mirror of `applyStylePresetSelection`: disable the opposite effect AND re-enable
        // our own module, so single-point makeup recovers after being disabled by a prior
        // style-preset selection.
        beautyController.enableStyleBeauty(false)
        beautyController.enableMakeup(true)
    }

    private func applyMakeupSliderChange(categoryID: String, styleID: String, value: Float) {
        guard let category = MakeupCategory.all.first(where: { $0.id == categoryID }),
              let style = category.styles.first(where: { $0.id == styleID }) else { return }
        applyMakeupIntensity(category: category, style: style, intensity: value)
    }

    private func resetMakeupSelection(categoryID: String, styleID: String, state: LBEditorState) {
        guard let category = MakeupCategory.all.first(where: { $0.id == categoryID }),
              let noneStyle = category.styles.first(where: { $0.id == "none" }) else { return }
        // Reset to SDK default: "none" style with 0.0 intensity.
        applyMakeupIntensity(category: category, style: noneStyle, intensity: 0.0)
        preferenceStore.saveMakeup(category: category.key, styleID: "none", intensity: 0.0)
    }
    
    // MARK: - Private: Filter (滤镜)

    private func applyFilterSelection(_ id: String, state: LBEditorState) {
        // Handle "无" (none) case
        if id == "lb_none" {
            beautyController.resetFilter()
            return
        }

        // 再次点选（含已下载）统一走「下载(命中缓存)→ 重设 filter.style 路径」，
        // 确保重新点选即重新应用滤镜效果（styleChange() → setLookupPath）。
        Task {
            do {
                try await beautyController.applyStyle(id)
            } catch {
                print("[Filter] Failed to apply filter: \(error)")
            }
        }
    }

    private func applyFilterSliderChange(_ id: String, value: Float) {
        // "无" filter has no intensity
        if id == "lb_none" { return }

        beautyController.setFilterIntensity(value)
    }

    private func resetFilterSelection(_ id: String, state: LBEditorState) {
        if id == "lb_none" { return }
        beautyController.resetFilter()
    }
    
    // MARK: - Private: Color
    
    private func applyColorSelection(_ id: String, state: LBEditorState) {
        guard let item = ColorParamItem.all.first(where: { $0.id == id }) else { return }
        // Rule A: persisted value wins, otherwise use the SDK factory initial.
        // 每个画质项与单个 SDK key 一一对应，`.shadow` 不再走 depth 联动特例。
        let sdkValue: Float = BeautyPreferenceStore.shared.loadColorParam(key: item.key) ?? item.key.initial
        applyColorItemRaw(item, sdkValue: sdkValue)
    }

    private func applyColorSliderChange(_ id: String, value: Float) {
        guard let item = ColorParamItem.all.first(where: { $0.id == id }) else { return }
        applyColorItem(item, normalizedValue: value)
    }

    private func resetColorSelection(_ id: String, state: LBEditorState) {
        guard let item = ColorParamItem.all.first(where: { $0.id == id }) else { return }
        applyColorItemRaw(item, sdkValue: item.key.initial)
    }

    /// Writes an already-SDK-coordinate value (post-`toSDK` or SDK factory initial)
    /// to the color filter. Used by selection paths that bypass the UI 0~1 round-trip.
    private func applyColorItemRaw(_ item: ColorParamItem, sdkValue: Float) {
        beautyController.setQualityParam(item.key, value: sdkValue)
        preferenceStore.saveColorParam(key: item.key, value: sdkValue)
    }
    
    // MARK: - Private: Effect
    
    private func applyEffectSelection(_ id: String, state: LBEditorState) {
        guard let item = EffectItem.all.first(where: { $0.id == id }) else { return }
        // 特效「镜像」(.Flip) 需按当前显示旋转派生翻转轴才能在屏幕空间恒为水平镜像；把当前 θ
        // 传给专用方法(它拥有该职责)。其它特效不变。(见 fix-effect-mirror-rotation-axis)
        if item.case == .Flip {
            beautyController.applyMirrorEffect(for: mediaController?.currentRotation ?? .rotation0)
            return
        }
        beautyController.applyEffect(item.case)
        if item.isParameterized {
            guard let param = item.params?.first else { return }
            // Rule A: persisted param wins, otherwise read SDK default.
            let normalized: Float
            if let persisted = BeautyPreferenceStore.shared.loadEffectParams(for: item.id),
               let sdkValue = persisted[param.key] {
                normalized = (sdkValue - param.min) / (param.max - param.min)
            } else {
                let sdkDefault = RoomEffectParamKey(rawValue: param.key)!.getStoredValue()
                normalized = (sdkDefault - param.min) / (param.max - param.min)
            }
            persistEffectPrimaryValue(for: item, normalizedValue: normalized)
        }
    }

    private func applyEffectSliderChange(_ id: String, value: Float) {
        guard let item = EffectItem.all.first(where: { $0.id == id }), item.isParameterized else { return }
        persistEffectPrimaryValue(for: item, normalizedValue: value)
    }

    private func resetEffectSelection(_ id: String, state: LBEditorState) {
        guard let item = EffectItem.all.first(where: { $0.id == id }), item.isParameterized,
              let param = item.params?.first else { return }
        let sdkDefault = RoomEffectParamKey(rawValue: param.key)!.getStoredValue()
        let normalized = (sdkDefault - param.min) / (param.max - param.min)
        persistEffectPrimaryValue(for: item, normalizedValue: normalized)
    }
    
    // MARK: - Private: Virtual Background
    
    func applyVirtualBackgroundSelection(_ id: String, state: LBEditorState) {
        // 处理自定义图片
        if id == "custom" {
            guard let customImage = state.customVirtualBGImage else { return }
            mediaController?.configureVirtualBackground(mode: .image(customImage))
            beautyController.enableVirtualBackground(true)
            beautyController.setVirtualBackgroundImage(customImage)
            return
        }
        
        guard let item = VirtualBGItem.all.first(where: { $0.id == id }) else { return }
        switch item.type {
        case .none:
            mediaController?.configureVirtualBackground(mode: .none)
            beautyController.disableVirtualBackground()
        case .blur:
            mediaController?.configureVirtualBackground(mode: .blur)
            beautyController.enableVirtualBackground(true)
            beautyController.setVirtualBackgroundBlur()
        case .image(let image):
          mediaController?.configureVirtualBackground(mode: .image(lbImage(image.rawValue)))
            beautyController.enableVirtualBackground(true)
            beautyController.setVirtualBackgroundImage(image)
        }
    }
    
    // MARK: - Private: Sticker (贴纸)

    private func applyStickerSelection(_ id: String, state: LBEditorState) {
        if id == "lb_none" {
            beautyController.disableSticker()
            preferenceStore.clearSelectedSticker()
        } else {
            // 使用新 API 下载并应用贴纸
            Task {
                do {
                    try await beautyController.downloadAndApplySticker(id)
                    preferenceStore.saveSelectedSticker(id)
                } catch {
                    print("[Sticker] Failed to apply sticker: \(error)")
                    // Fallback: 尝试使用本地路径
                    if let localPath = state.getLocalPath(for: id) {
                        beautyController.applySticker(localPath)
                        preferenceStore.saveSelectedSticker(id)
                    }
                }
            }
        }
    }

    /// 下载并应用贴纸（公开方法，供外部调用）
    func downloadAndApplySticker(_ id: String, state: LBEditorState) async throws {
        try await beautyController.downloadAndApplySticker(id)
        preferenceStore.saveSelectedSticker(id)
    }

    /// 下载并应用滤镜（公开方法，供外部调用）
    func downloadAndApplyFilter(_ id: String, state: LBEditorState) async throws {
        try await beautyController.applyStyle(id)
    }
    
    // MARK: - Private: Helpers
    
    private func applyColorItem(_ item: ColorParamItem, normalizedValue: Float) {
        // 每个画质项 ↔ 单个 SDK key 一一映射；`.shadow` 也走统一归一化路径，
        // 不再联动写 `.highlights`（避免与「高光度」项互相覆盖）。
        let sdkValue = item.key.rawValue(fromNormalized: normalizedValue)
        beautyController.setQualityParam(item.key, value: sdkValue)
        preferenceStore.saveColorParam(key: item.key, value: sdkValue)
    }
    
    private func applyMakeupStyle(category: MakeupCategory, style: MakeupStyle, intensity: Float) {
        applyMakeupIntensity(category: category, style: style, intensity: intensity)
        preferenceStore.saveMakeup(category: category.key, styleID: style.id, intensity: intensity)
    }
    
    private func applyMakeupIntensity(category: MakeupCategory, style: MakeupStyle, intensity: Float) {
        switch category.key {
        case .lipstick:
            beautyController.setLipstick(BeautyLipstickStyle(rawValue: style.styleInt) ?? .none)
        case .blush:
            beautyController.setBlush(BeautyBlushStyle(rawValue: style.styleInt) ?? .none)
        case .eyeLines:
            beautyController.setEyeLines(BeautyEyelinesStyle(rawValue: style.styleInt) ?? .none)
        case .eyeShadow:
            beautyController.setEyeShadow(BeautyEyeshadowStyle(rawValue: style.styleInt) ?? .none)
        case .lash:
            beautyController.setLash(BeautyLashStyle(rawValue: style.styleInt) ?? .none)
        case .brow:
            beautyController.setBrow(BeautyBrowStyle(rawValue: style.styleInt) ?? .none)
        }
        beautyController.setMakeupIntensity(category.key, value: intensity)
        preferenceStore.saveMakeup(category: category.key, styleID: style.id, intensity: intensity)
    }
    
    private func persistEffectPrimaryValue(for item: EffectItem, normalizedValue: Float) {
        guard let param = item.params?.first else { return }
        let sdkValue = normalizedValue * (param.max - param.min) + param.min
        preferenceStore.saveEffectParam(itemID: item.id, paramKey: param.key, value: sdkValue)
    }

  func disableSticker() -> Void {
    beautyController.disableSticker()
    preferenceStore.clearSelectedSticker()
  }

  func resetFilter() {
    beautyController.resetFilter()
  }
}
