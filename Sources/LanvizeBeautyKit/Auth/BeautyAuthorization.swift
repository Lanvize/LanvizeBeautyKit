import Foundation
import Combine
internal import gpupixel

// MARK: - App → proto 授权类型映射契约
//
// 权威编号 = `Beauty.proto` 枚举值（0 起）。SDK 内核（`gpupixel::LipStyle` 等）已按
// 同一套值内部鉴权，无需后端另出对照表。本表把 App 的 contentItem 稳定 id 映射到
// proto 整型值，供 UI 级两级鉴权预判使用。
//
// 说明：
//  - 单点妆 `subType` = SDK 样式枚举 rawValue - 1（SDK 含 `none=0`，proto 从色号 0 起）。
//  - 「无 / none / lb_none」等清除项不参与鉴权（永远视为可用）。
//  - `清晰(sharpen)` 已下线，不在表内。
enum BeautyAuthMap {

    /// 美颜项 id → proto `BeautyFaceType`
    static let face: [String: Int] = [
        "f1": 1,    // 美白  FaceWhite
        "f2": 0,    // 磨皮  FaceSmooth
        "f3": 2,    // 红润  FaceRuddy
        "f5": 6,    // 瘦脸  FaceThinFace
        "f6": 4,    // 大眼  FaceBigEye
        "f_n4": 7,  // 窄脸  FaceNarrowFace
        "f_n2": 8,  // 下巴  FaceThinChin
        "f_n6": 11, // 嘴型  FaceMouthSize
        "f_t": 12,  // 白牙  FaceTeethWhitening
        "f_n1": 9,  // 瘦鼻  FaceThinNose
        "f_n5": 10, // 长鼻  FaceLongNose
        "f_n3": 5,  // 眼距  FaceEyeDistance
    ]

    /// 风格妆项 id → proto `BeautyStyleType`（0=StyleNone 为清除项，不入表）
    static let style: [String: Int] = [
        "home_sweet": 2,       // 甜美  StyleSweet
        "home_fairSkinned": 1, // 白皙  StyleFairSkinned
        "home_temperament": 3, // 气质  StyleTemperament
        "home_flicker": 4,     // 微闪  StyleFlicker
        "home_paleColored": 5, // 淡颜  StylePaleColored
        "home_smokyEyes": 6,   // 烟熏妆 StyleSmokyEyes
    ]

    /// 单点妆类目 id → proto `MakeupMainType`
    static let makeupMain: [String: Int] = [
        "lipstick": 0,  // 口红  Lipstick
        "blush": 1,     // 腮红  Blusher
        "brow": 2,      // 眉毛  Eyebrow
        "eyeLines": 3,  // 眼线  EyeLine
        "eyeShadow": 4, // 眼影  EyeShadow
        "lash": 5,      // 睫毛  EyeLash
    ]

    /// 特效项 id → proto `BeautyEffectsType`（0=EffectsNone 为清除项，不入表）
    static let effects: [String: Int] = [
        "filter_e_9": 1,   // 镜像     EffectsMirror
        "filter_e_6": 2,   // 灵魂出窍  EffectsSoulOut
        "filter_e_3": 3,   // 抖动     EffectsShake
        "filter_e_4": 4,   // 闪白     EffectsShineWhite
        "filter_e_2": 5,   // 毛刺     EffectsGlitch
        "filter_e_1": 6,   // 水波纹   EffectsMoire
        "filter_e_0": 7,   // 缩放     EffectsZoom
        "filter_e_7": 8,   // 模糊放大  EffectsZoomBlur
        "filter_e_8": 9,   // 马赛克   EffectsMosaic
        "filter_e_10": 10, // 素描     EffectsSketch
        "filter_e_11": 11, // 油画1    EffectsToon
        "filter_e_12": 12, // 油画2    EffectsSmoothToon
        "filter_e_13": 13, // 浮雕描边  EffectsEdgeDetection
        "filter_e_14": 16, // 3分屏    EffectsSplitScreen3
        "filter_e_15": 17, // 4分屏    EffectsSplitScreen4
        "filter_e_16": 18, // 6分屏    EffectsSplitScreen6
        "filter_e_17": 19, // 9分屏    EffectsSplitScreen9
        "filter_e_5": 20,  // 怀旧     EffectsNostalgia
    ]

    /// 画质项 id → proto `BeautyColorType`
    static let color: [String: Int] = [
        "q_n1": 0,    // 色相   ColorHue
        "q1": 1,      // 色调   ColorTint
        "q5": 2,      // 色温   ColorTemperature
        "q4": 3,      // 曝光度  ColorExposure
        "q2": 4,      // 对比度  ColorContrast
        "q3": 5,      // 饱和度  ColorSaturation
        "q_n11": 6,   // 亮度   ColorBrightness
        "q_depth": 7, // 阴影   ColorShadow
        "q_n4": 9,    // 暗角   ColorVignette
    ]

    /// 判定某 id 是否为清除项（无 / none / lb_none）。
    static func isClearItem(_ id: String) -> Bool {
        id == "none" || id == "lb_none"
    }

    /// 由单点妆类目 id + 样式 id 解析 proto subType（= SDK styleInt - 1）。
    /// 清除项或无法解析时返回 nil（调用方据此退回仅按主类型判定）。
    static func makeupSubType(categoryID: String, styleID: String) -> Int? {
        guard !isClearItem(styleID),
              let category = MakeupCategory.all.first(where: { $0.id == categoryID }),
              let style = category.styles.first(where: { $0.id == styleID }),
              style.styleInt > 0 else {
            return nil
        }
        return style.styleInt - 1
    }
}

// MARK: - 两级鉴权判定服务
//
// 统一封装对 `FilterEngine` 两级授权 API 的调用，并按 `authEpoch + auth` 做快照缓存
// （变化时失效重建），避免频繁跨语言调用。订阅 `FilterEngine.authPublisher`，在线
// 复核 / 撤销导致授权变化时发布 `objectWillChange` 供 UI 刷新。
@MainActor
final class BeautyAuthorizationService: ObservableObject {

    static let shared = BeautyAuthorizationService()

    /// 鉴权调试日志开关（运行时）。开启后：
    ///  - SDK 内核打印【AUTH】（每次查询返回值）/【AUTH-PB】（证书授权结构 dump）；
    ///  - App 侧打印【AUTH-APP】（每个 tab/item 的判定结果）。
    /// 默认关闭；通过 `setDebugLog(_:)` 运行时切换（同时驱动内核与 App 侧）。
    nonisolated(unsafe) static var debugLogEnabled = false

    /// 授权变化计数器：每次整体授权状态变化自增，供上层做 UI 刷新触发器。
    @Published private(set) var revision: Int = 0

    /// 当前授权撤销原因，镜像内核 `FilterEngine.authReason`（宽限到期 / 服务端判否）。
    @Published private(set) var authReason: AuthReason = .authorized

    private var token: String = ""
    private var cache: [String: Bool] = [:]
    private var cancellables = Set<AnyCancellable>()

    private init() {
        FilterEngine.authPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.invalidate()
                self.revision &+= 1
            }
            .store(in: &cancellables)

        // 镜像撤销原因：与 auth 并行，供上层选择提示文案。
        FilterEngine.authReasonPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] reason in
                self?.authReason = reason
            }
            .store(in: &cancellables)

        // 运行时开关：启动参数 `-BeautyAuthDebugLog` 或 UserDefaults 键
        // `beauty_auth_debug_log` 为真时自动开启，便于免改代码抓日志。
        if ProcessInfo.processInfo.arguments.contains("-BeautyAuthDebugLog")
            || UserDefaults.standard.bool(forKey: "beauty_auth_debug_log") {
            setDebugLog(true)
        }
    }

    // MARK: - 整体可用性 & 提示文案

    /// 整体美颜是否不可用（`FilterEngine.auth == false`，含宽限到期 / 服务端判否）。
    var isBeautyGloballyUnavailable: Bool { !FilterEngine.auth }

    /// 当前在线鉴权若处于非健康态，返回 (原因, 文案) 供上层提示；健康态（`authorized`）返回 nil。
    /// 读取实时 `FilterEngine.authReason` 以避免发布订阅的短暂滞后。
    /// - `networkGracePending`：宽限进行中，美颜仍可用，给软提示（不含“已暂停”）。
    /// - `networkGraceExpired` / `serverDenied`：美颜已停用，给对应原因。
    func currentAuthToast() -> (reason: AuthReason, message: String)? {
        let reason = FilterEngine.authReason
        guard let message = Self.toastMessage(for: reason) else { return nil }
        return (reason, message)
    }

    /// 授权原因 → 用户提示文案；`authorized` 返回 nil（不提示）。
    static func toastMessage(for reason: AuthReason) -> String? {
        switch reason {
        case .authorized:
            return nil
        case .networkGracePending:
            return "网络异常，美颜鉴权失败，请检查网络"
        case .networkGraceExpired:
            return "网络异常，美颜鉴权超时，已暂停美颜效果，请检查网络后重试"
        case .serverDenied:
            return "当前账号暂无美颜使用权限"
        @unknown default:
            return "美颜暂不可用，请稍后重试"
        }
    }

    /// 运行时开关鉴权调试日志：一次调用同时驱动 SDK 内核（【AUTH】/【AUTH-PB】）
    /// 与 App 侧（【AUTH-APP】）。开启当下内核会立即 dump 一次当前证书授权结构。
    func setDebugLog(_ enabled: Bool) {
        Self.debugLogEnabled = enabled
        FilterEngine.setAuthDebugLog(enabled)
        print("【AUTH-APP】setDebugLog enabled=\(enabled) auth=\(FilterEngine.auth) epoch=\(FilterEngine.authEpoch)")
    }

    /// 当前授权快照版本标识（auth 布尔 + C++ license epoch）。
    private var currentToken: String {
        "\(FilterEngine.auth)-\(FilterEngine.authEpoch)"
    }

    private func invalidate() {
        cache.removeAll(keepingCapacity: true)
        token = currentToken
    }

    private func cached(_ key: String, _ compute: () -> Bool) -> Bool {
        let now = currentToken
        if now != token {
            cache.removeAll(keepingCapacity: true)
            token = now
        }
        if let hit = cache[key] { return hit }
        let value = compute()
        cache[key] = value
        return value
    }

    // MARK: tab 级

    func isTabAuthorized(_ tab: FilterTab) -> Bool {
        cached("tab:\(tab.rawValue)") {
            Self.evaluateTab(tab)
        }
    }

    // MARK: item 级
    //
    // 底层 C++ item 查询已内含「模块 enabled + 命中 allowed 列表」的判定
    // （空列表=全禁自然成立），故此处直接调用 item 级查询即可覆盖两级。

    func isItemAuthorized(_ source: LBPanelItemSource) -> Bool {
        cached("item:\(source.domainKey)") {
            Self.evaluate(source)
        }
    }

    // MARK: 分类可用性（开关门控）

    /// 分类是否存在可用（已授权）功能：模块级授权为真直接可用；否则退化为
    /// 「分类内是否存在至少一个已授权的功能项」。清除项（无/none/lb_none）与
    /// 操作项（customAction，如虚拟背景添加/编辑）不计入功能计数。
    nonisolated static func hasUsableFunction(tab: FilterTab, itemSources: [LBPanelItemSource]) -> Bool {
        if evaluateTab(tab) { return true }
        return itemSources.contains { isFunctionSource($0) && evaluate($0) }
    }

    /// 是否为参与门控计数的「功能项」。清除项与操作项返回 false。
    private nonisolated static func isFunctionSource(_ source: LBPanelItemSource) -> Bool {
        switch source {
        case .face, .color:
            return true
        case .stylePreset(let id), .filter(let id), .sticker(let id), .effect(let id):
            return !BeautyAuthMap.isClearItem(id)
        case .makeup(_, let styleID):
            return !BeautyAuthMap.isClearItem(styleID)
        case .virtualBackground(let id):
            return !BeautyAuthMap.isClearItem(id)
        case .customAction:
            return false
        }
    }

    // MARK: - 无缓存的纯判定（可从任意上下文调用，如面板 mapper）

    /// tab 是否授权（不走缓存）。
    nonisolated static func evaluateTab(_ tab: FilterTab) -> Bool {
        // 全局闸：整体未授权（宽限到期 / 服务端判否）时该 tab 一律置灰，
        // 不再下问 C++ 逐项查询，保证 UI 置灰与渲染停止一致。
        guard FilterEngine.auth else {
            if debugLogEnabled {
                print("【AUTH-APP】tab=\(tab.rawValue) => false(global auth off)")
            }
            return false
        }
        let module: BeautyAuthModule
        switch tab {
        case .face:      module = .face
        case .style:     module = .style
        case .makeup:    module = .makeup
        case .filter:    module = .filter
        case .sticker:   module = .sticker
        case .effects:   module = .effects
        case .color:     module = .color
        case .virtualBG: module = .virtualBackground
        }
        let result = FilterEngine.isModuleAuthorized(module)
        if debugLogEnabled {
            print("【AUTH-APP】tab=\(tab.rawValue) module=\(module.rawValue) => \(result)")
        }
        return result
    }

    /// contentItem 是否授权（不走缓存）。清除项恒为 true。
    nonisolated static func evaluate(_ source: LBPanelItemSource) -> Bool {
        let result = evaluateRaw(source)
        if debugLogEnabled {
            print("【AUTH-APP】item key=\(source.domainKey) => \(result)")
        }
        return result
    }

    /// 即使整体未授权也保持可用的项：清除项（无/none/lb_none）与恒可用操作项
    /// （非虚拟背景增改的 customAction）。用于全局闸放行，保持“清除/恢复原图”语义。
    nonisolated static func isAlwaysAvailableSource(_ source: LBPanelItemSource) -> Bool {
        switch source {
        case .stylePreset(let id), .filter(let id), .sticker(let id), .effect(let id), .virtualBackground(let id):
            return BeautyAuthMap.isClearItem(id)
        case .makeup(_, let styleID):
            return BeautyAuthMap.isClearItem(styleID)
        case .customAction(let actionID):
            return !(actionID == "virtual_bg_add" || actionID == "virtual_bg_edit")
        case .face, .color:
            return false
        }
    }

    private nonisolated static func evaluateRaw(_ source: LBPanelItemSource) -> Bool {
        // 清除项 / 恒可用操作项即使整体未授权也保持可用（清除/恢复原图语义）。
        if isAlwaysAvailableSource(source) { return true }
        // 全局闸：整体未授权时功能项一律未授权，使 UI 置灰与渲染停止一致。
        guard FilterEngine.auth else {
            if debugLogEnabled {
                print("【AUTH-APP】item key=\(source.domainKey) => false(global auth off)")
            }
            return false
        }
        switch source {
        case .face(let id):
            guard let t = BeautyAuthMap.face[id] else { return true }
            return FilterEngine.isFaceTypeAuthorized(t)

        case .stylePreset(let id):
            if BeautyAuthMap.isClearItem(id) { return true }
            guard let t = BeautyAuthMap.style[id] else { return true }
            return FilterEngine.isStyleTypeAuthorized(t)

        case .makeup(let categoryID, let styleID):
            if BeautyAuthMap.isClearItem(styleID) { return true }
            guard let main = BeautyAuthMap.makeupMain[categoryID] else { return true }
            if let sub = BeautyAuthMap.makeupSubType(categoryID: categoryID, styleID: styleID) {
                return FilterEngine.isMakeupSubTypeAuthorized(mainType: main, subType: sub)
            }
            return FilterEngine.isMakeupMainTypeAuthorized(main)

        case .filter(let id):
            if BeautyAuthMap.isClearItem(id) { return true }
            // SDK 按语义 key 鉴权，App 领域标识是素材 id：经 MaterialCatalog 解析 id→key。
            // 解析不到（素材未加载/查不到）默认拦截，避免误判为已授权。
            guard let key = MaterialCatalog.filterKey(forId: id) else {
                if debugLogEnabled { print("【AUTH-APP】filter id=\(id) key=<unresolved> => false(intercept)") }
                return false
            }
            return FilterEngine.isFilterAuthorized(key)

        case .sticker(let id):
            if BeautyAuthMap.isClearItem(id) { return true }
            // 本地导入贴纸：无服务端语义 key。按 `localStickerImportRequiresAuth` 决策——
            // 默认放行（false → true）；开启鉴权（true）时无 key 走原逻辑判为未授权（false）。
            if LocalStickerRepository.isLocalStickerId(id) {
                let allowed = !GPUPixelConfig.localStickerImportRequiresAuth
                if debugLogEnabled { print("【AUTH-APP】sticker local id=\(id) requiresAuth=\(GPUPixelConfig.localStickerImportRequiresAuth) => \(allowed)") }
                return allowed
            }
            guard let key = MaterialCatalog.stickerKey(forId: id) else {
                if debugLogEnabled { print("【AUTH-APP】sticker id=\(id) key=<unresolved> => false(intercept)") }
                return false
            }
            return FilterEngine.isStickerAuthorized(key)

        case .color(let id):
            guard let t = BeautyAuthMap.color[id] else { return true }
            return FilterEngine.isColorTypeAuthorized(t)

        case .effect(let id):
            if BeautyAuthMap.isClearItem(id) { return true }
            guard let t = BeautyAuthMap.effects[id] else { return true }
            return FilterEngine.isEffectsTypeAuthorized(t)

        case .virtualBackground(let id):
            if BeautyAuthMap.isClearItem(id) { return true }
            if id == "bg_blur" { return FilterEngine.isVirtualBlurAuthorized }
            // 其余（自定义图片 / demo 背景）走 allowCustom
            return FilterEngine.isVirtualCustomAuthorized

        case .customAction(let actionID):
            // 虚拟背景「添加/编辑」纳入鉴权，等同虚拟背景自定义授权；其余操作项恒可用。
            if actionID == "virtual_bg_add" || actionID == "virtual_bg_edit" {
                return FilterEngine.isVirtualCustomAuthorized
            }
            return true
        }
    }
}
