import Foundation
internal import gpupixel

// MARK: - Beauty Preference Store
/// Manages persistence and retrieval of parameterized beauty features.
/// Keyed by feature host identity, not UI hierarchy.
final class BeautyPreferenceStore {

    static let shared = BeautyPreferenceStore()

    private let userDefaults = UserDefaults.standard
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private enum Keys {
        static let face = "BP_face"
        static let color = "BP_color"
        static let styleBeauty = "BP_styleBeauty"
        static let makeup = "BP_makeup"
        static let effects = "BP_effects"
        static let enabledCategories = "BP_enabled_categories"
        static let faceEnabled = "BP_face_enabled" // 统一的 face 开关状态
        static let selectedSticker = "BP_selected_sticker"
    }

    private init() {}
  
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
  
    // MARK: - Face Parameters

    /// Returns all persisted face parameter values keyed by RoomFaceFilter.Key rawValue.
    func loadFaceParams() -> [String: Float] {
        userDefaults.dictionary(forKey: Keys.face) as? [String: Float] ?? [:]
    }

    func saveFaceParam(key: RoomFaceFilter.Key, value: Float) {
        var params = loadFaceParams()
        params[faceKey(key: key)] = value
        userDefaults.set(params, forKey: Keys.face)
    }

    func loadFaceParam(key: RoomFaceFilter.Key) -> Float? {
        loadFaceParams()[faceKey(key: key)]
    }

    // MARK: - Face Enabled State

    /// Saves unified face enabled state (used by both "基础" and "高级" switches).
    func saveFaceEnabled(_ isOn: Bool) {
        userDefaults.set(isOn, forKey: Keys.faceEnabled)
    }

    /// Loads unified face enabled state.
    func loadFaceEnabled() -> Bool {
        // If never saved, default to true (enabled)
        if userDefaults.object(forKey: Keys.faceEnabled) == nil {
            return false
        }
        return userDefaults.bool(forKey: Keys.faceEnabled)
    }

    // MARK: - Color Parameters

    /// Returns all persisted color parameter values keyed by RoomQulityFilter.Key rawValue.
    func loadColorParams() -> [String: Float] {
        userDefaults.dictionary(forKey: Keys.color) as? [String: Float] ?? [:]
    }

    func saveColorParam(key: RoomQulityFilter.Key, value: Float) {
        var params = loadColorParams()
        params[qualityKey(key: key)] = value
        userDefaults.set(params, forKey: Keys.color)
    }

    func loadColorParam(key: RoomQulityFilter.Key) -> Float? {
        loadColorParams()[qualityKey(key: key)]
    }

    // MARK: - Style Beauty (Dual Parameters)

    struct StyleBeautyPayload: Codable {
        var value: Float
        var filter: Float
    }

    struct StyleBeautyEntry: Codable {
        var selectedCase: String
        var payload: StyleBeautyPayload
    }

    /// Persists style beauty state: selected case + dual intensity values.
    func saveStyleBeauty(selectedCase: RoomStyleBeautyCase, value: Float, filter: Float) {
        let entry = StyleBeautyEntry(
            selectedCase: styleKey(key: selectedCase),
            payload: StyleBeautyPayload(value: value, filter: filter)
        )
        if let data = try? encoder.encode(entry) {
            userDefaults.set(data, forKey: Keys.styleBeauty)
        }
    }

    func loadStyleBeauty() -> StyleBeautyEntry? {
        guard let data = userDefaults.data(forKey: Keys.styleBeauty) else { return nil }
        return try? decoder.decode(StyleBeautyEntry.self, from: data)
    }

    // MARK: - Makeup (Per-Category)

    struct MakeupCategoryEntry: Codable {
        var styleID: String
        var intensity: Float
    }

    struct MakeupEntry: Codable {
        var categories: [String: MakeupCategoryEntry]
    }

    /// Persists makeup state per category: selected style + intensity.
    func saveMakeup(category: RoomBeautyFilter.Key, styleID: String, intensity: Float) {
        var entry = loadMakeup() ?? MakeupEntry(categories: [:])
        entry.categories[beautyKey(key: category)] = MakeupCategoryEntry(styleID: styleID, intensity: intensity)
        if let data = try? encoder.encode(entry) {
            userDefaults.set(data, forKey: Keys.makeup)
        }
    }

    func loadMakeup() -> MakeupEntry? {
        guard let data = userDefaults.data(forKey: Keys.makeup) else { return nil }
        return try? decoder.decode(MakeupEntry.self, from: data)
    }

    func loadMakeupEntry(for category: RoomBeautyFilter.Key) -> MakeupCategoryEntry? {
        loadMakeup()?.categories[beautyKey(key: category)]
    }

    // MARK: - Parameterized Effects

    /// Persists parameterized effect values keyed by EffectItem.id.
    /// Only effects with params != nil are stored.
    func saveEffectParams(itemID: String, params: [String: Float]) {
        var allEffects = loadAllEffectParams()
        allEffects[itemID] = params
        if let data = try? encoder.encode(allEffects) {
            userDefaults.set(data, forKey: Keys.effects)
        }
    }

    func loadAllEffectParams() -> [String: [String: Float]] {
        guard let data = userDefaults.data(forKey: Keys.effects) else { return [:] }
        return (try? decoder.decode([String: [String: Float]].self, from: data)) ?? [:]
    }

    func loadEffectParams(for itemID: String) -> [String: Float]? {
        loadAllEffectParams()[itemID]
    }

    func saveEffectParam(itemID: String, paramKey: String, value: Float) {
        var all = loadAllEffectParams()
        var params = all[itemID] ?? [:]
        params[paramKey] = value
        all[itemID] = params
        if let data = try? encoder.encode(all) {
            userDefaults.set(data, forKey: Keys.effects)
        }
    }

    // MARK: - Enabled Categories (Switch State)

    struct EnabledCategories: Codable {
        var categories: [String: Bool]
    }

    /// Saves the enabled/disabled state for a category switch.
    func saveEnabled(categoryID: String, isOn: Bool) {
        var entry = loadEnabledCategories()
        entry.categories[categoryID] = isOn
        if let data = try? encoder.encode(entry) {
            userDefaults.set(data, forKey: Keys.enabledCategories)
        }
    }

    /// Loads the enabled/disabled state for a category switch.
    /// Returns false (disabled) if no state has been saved.
    func loadEnabled(categoryID: String) -> Bool {
        loadEnabledCategories().categories[categoryID] ?? false
    }

    /// Loads all enabled category states.
    func loadEnabledCategories() -> EnabledCategories {
        guard let data = userDefaults.data(forKey: Keys.enabledCategories),
              let entry = try? decoder.decode(EnabledCategories.self, from: data) else {
            return EnabledCategories(categories: [:])
        }
        return entry
    }

    func clearEnabledCategories() {
        userDefaults.removeObject(forKey: Keys.enabledCategories)
    }

    // MARK: - Switch State Persistence Check

    /// Checks if the switch state for a category has been explicitly persisted.
    /// Returns true if the switch has been toggled at least once (either ON or OFF).
    /// Returns false for first-time access (no data saved yet).
    func hasPersistedSwitchState(for categoryID: String) -> Bool {
        if categoryID == "基础" || categoryID == "高级" {
            return userDefaults.object(forKey: Keys.faceEnabled) != nil
        }
        return userDefaults.object(forKey: Keys.enabledCategories) != nil
    }

    // MARK: - Clear

    func clearAll() {
        [Keys.face, Keys.color, Keys.styleBeauty, Keys.makeup, Keys.effects, Keys.enabledCategories, Keys.faceEnabled, Keys.selectedSticker].forEach {
            userDefaults.removeObject(forKey: $0)
        }
    }

    func clearFace() { userDefaults.removeObject(forKey: Keys.face) }
    func clearColor() { userDefaults.removeObject(forKey: Keys.color) }
    func clearStyleBeauty() { userDefaults.removeObject(forKey: Keys.styleBeauty) }
    func clearMakeup() { userDefaults.removeObject(forKey: Keys.makeup) }
    func clearEffects() { userDefaults.removeObject(forKey: Keys.effects) }

    /// Clears the unified face enabled switch (used by "基础" and "高级").
    func clearFaceEnabled() { userDefaults.removeObject(forKey: Keys.faceEnabled) }

    /// Removes a single category from the enabled-categories dictionary.
    /// If the dictionary becomes empty, also removes the backing key so
    /// `hasPersistedSwitchState` returns false for any future query.
    func clearEnabledCategory(_ categoryID: String) {
        var entry = loadEnabledCategories()
        entry.categories.removeValue(forKey: categoryID)
        if entry.categories.isEmpty {
            userDefaults.removeObject(forKey: Keys.enabledCategories)
        } else if let data = try? encoder.encode(entry) {
            userDefaults.set(data, forKey: Keys.enabledCategories)
        }
    }

    // MARK: - Selected Sticker

    /// Saves the selected sticker ID.
    func saveSelectedSticker(_ stickerID: String) {
        userDefaults.set(stickerID, forKey: Keys.selectedSticker)
    }

    /// Loads the selected sticker ID. Returns nil if no sticker is selected (means "无").
    func loadSelectedSticker() -> String? {
        return userDefaults.string(forKey: Keys.selectedSticker)
    }

    /// Clears the selected sticker.
    func clearSelectedSticker() {
        userDefaults.removeObject(forKey: Keys.selectedSticker)
    }
}
extension RoomFaceFilter.Key {
  static func from(_ string: String) -> Self? {
          allCases.first {
              String(describing: $0) == string
          }
      }
}

extension RoomQulityFilter.Key {
  static func from(_ string: String) -> Self? {
          allCases.first {
              String(describing: $0) == string
          }
      }
}

extension RoomStyleBeautyCase {
  static func from(_ string: String) -> Self? {
          allCases.first {
              String(describing: $0) == string
          }
      }
}

extension RoomBeautyFilter.Key {
  static func from(_ string: String) -> Self? {
          allCases.first {
              String(describing: $0) == string
          }
      }
}

// MARK: - Filter Engine Extensions

extension BeautyPreferenceStore {

    /// Restores all persisted beauty parameters into the filter engine.
    /// Called after initializing filter state with SDK defaults.
    func restoreAll() {
        restoreFace()
        restoreColor()
        restoreStyleBeauty()
        restoreMakeup()
        restoreEffectParams()
    }

    private func restoreFace() {
        let params = loadFaceParams()
        for (rawKey, value) in params {
          guard let key = RoomFaceFilter.Key.from(rawKey) else { continue }
            FilterEngine.engine.filter.face[key] = value
        }
    }

    private func restoreColor() {
        let params = loadColorParams()
        for (rawKey, value) in params {
            // 画质各项与单个 SDK key 一一对应。旧版「层次」联动写入的 "depth" 键已废弃，
            // 不再还原为 shadow+highlights 双写；未匹配到 SDK key 的旧键（含 "depth"）直接跳过。
            guard let key = RoomQulityFilter.Key.from(rawKey) else { continue }
            FilterEngine.engine.filter.quality[key] = value
        }
    }

    private func restoreStyleBeauty() {
        guard let entry = loadStyleBeauty(),
              let styleCase = RoomStyleBeautyCase.from(entry.selectedCase) else { return }
        // 两级鉴权：未授权的风格妆不作为生效项恢复（避免下发被撤销后旧选择仍生效）。
        if let presetId = StylePresetItem.all.first(where: { $0.case == styleCase })?.id,
           !BeautyAuthMap.isClearItem(presetId),
           let styleType = BeautyAuthMap.style[presetId],
           !FilterEngine.isStyleTypeAuthorized(styleType) {
            return
        }
        // Restore selection/values only; `enable` is owned by the authoritative
        // switch-state sync (see BeautyCoordinator.syncAllEnabledFromStore).
        FilterEngine.engine.filter.styleBeauty.value = styleCase
        FilterEngine.engine.filter.styleBeauty[styleCase, .value] = entry.payload.value
        FilterEngine.engine.filter.styleBeauty[styleCase, .filter] = entry.payload.filter
    }

    private func restoreMakeup() {
        guard let entry = loadMakeup() else { return }
        // Restore per-category styles only; `enable` is owned by the authoritative
        // switch-state sync (see BeautyCoordinator.syncAllEnabledFromStore).
        for (categoryRaw, catEntry) in entry.categories {
          guard let category = RoomBeautyFilter.Key.from(categoryRaw) else { continue }
            // 两级鉴权：未授权的单点妆样式不作为生效项恢复。
            if let categoryID = MakeupCategory.all.first(where: { $0.key == category })?.id,
               let main = BeautyAuthMap.makeupMain[categoryID],
               !BeautyAuthMap.isClearItem(catEntry.styleID) {
                let authorized: Bool
                if let sub = BeautyAuthMap.makeupSubType(categoryID: categoryID, styleID: catEntry.styleID) {
                    authorized = FilterEngine.isMakeupSubTypeAuthorized(mainType: main, subType: sub)
                } else {
                    authorized = FilterEngine.isMakeupMainTypeAuthorized(main)
                }
                if !authorized { continue }
            }
            applyMakeupStyle(category: category, styleID: catEntry.styleID, intensity: catEntry.intensity)
        }
    }

    private func applyMakeupStyle(category: RoomBeautyFilter.Key, styleID: String, intensity: Float) {
        let styleInt = resolveStyleInt(for: category, styleID: styleID)
        FilterEngine.engine.filter.beauty[category] = intensity

        switch category {
        case .lipstick:
            if let style = BeautyLipstickStyle(rawValue: styleInt) {
                FilterEngine.engine.filter.beauty.lipstickStyle = style
            }
        case .blush:
            if let style = BeautyBlushStyle(rawValue: styleInt) {
                FilterEngine.engine.filter.beauty.blushStyle = style
            }
        case .eyeLines:
            if let style = BeautyEyelinesStyle(rawValue: styleInt) {
                FilterEngine.engine.filter.beauty.eyeLinesStyle = style
            }
        case .eyeShadow:
            if let style = BeautyEyeshadowStyle(rawValue: styleInt) {
                FilterEngine.engine.filter.beauty.eyeShadowStyle = style
            }
        case .lash:
            if let style = BeautyLashStyle(rawValue: styleInt) {
                FilterEngine.engine.filter.beauty.lashStyle = style
            }
        case .brow:
            if let style = BeautyBrowStyle(rawValue: styleInt) {
                FilterEngine.engine.filter.beauty.browStyle = style
            }
        }
    }

    private func resolveStyleInt(for category: RoomBeautyFilter.Key, styleID: String) -> Int {
        let categoryModel = MakeupCategory.all.first { $0.key == category }
        let style = categoryModel?.styles.first { $0.id == styleID }
        return style?.styleInt ?? BeautyLipstickStyle.none.rawValue
    }

    private func restoreEffectParams() {
        let allParams = loadAllEffectParams()
        for (itemID, params) in allParams {
            guard let effectItem = EffectItem.all.first(where: { $0.id == itemID }),
                  let effectParams = effectItem.params else { continue }

            FilterEngine.engine.filter.effect.value = effectItem.case

            for param in effectParams {
                if let value = params[param.key] {
                    // Apply via filter handle if supported, otherwise store in runtime
                    applyEffectParam(itemID: itemID, paramKey: param.key, value: value)
                }
            }
        }
    }

    private func applyEffectParam(itemID: String, paramKey: String, value: Float) {
        // Effect parameter application depends on SDK filter handle support.
        // For now, store in runtime state for parameterized effects.
        // The actual filter handle integration requires SDK confirmation.
    }
}
