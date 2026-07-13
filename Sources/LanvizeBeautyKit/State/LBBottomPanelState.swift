import Foundation
import SwiftUI

// MARK: - Panel Content Template

/// Defines which visual template the content region should render.
enum LBPanelContentTemplate: Equatable {
    case circularTool
    case squareMaterial
    case roundResource
    case filterThumb
    case stickerThumb
    case stickerThumbNoSwitch

    var showsLeadingControl: Bool {
        switch self {
        case .stickerThumbNoSwitch:
            return false
        default:
            return true
        }
    }
}

// MARK: - Strongly-typed Source Payload

/// Uniquely identifies the underlying domain model behind a panel content item.
enum LBPanelItemSource: Equatable, Hashable {
    case face(String)
    case stylePreset(String)
    case makeup(categoryID: String, styleID: String)
    case filter(String)
    case color(String)
    case virtualBackground(String)
    case sticker(String)
    case effect(String)
    case customAction(String)

    var domainKey: String {
        switch self {
        case .face(let id): return "face:\(id)"
        case .stylePreset(let id): return "style:\(id)"
        case .makeup(let c, let s): return "makeup:\(c):\(s)"
        case .filter(let id): return "filter:\(id)"
        case .color(let id): return "color:\(id)"
        case .virtualBackground(let id): return "vbg:\(id)"
        case .sticker(let id): return "sticker:\(id)"
        case .effect(let id): return "effect:\(id)"
        case .customAction(let id): return "action:\(id)"
        }
    }
}

// MARK: - Panel Tab Item

struct LBPanelTabItem: Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    let isSelected: Bool

    init(id: String, title: String, isSelected: Bool) {
        self.id = id
        self.title = title
        self.isSelected = isSelected
    }
}

// MARK: - Panel Category Item

struct LBPanelCategoryItem: Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    let isSelected: Bool

    init(id: String, title: String, isSelected: Bool) {
        self.id = id
        self.title = title
        self.isSelected = isSelected
    }
}

// MARK: - Panel Content Item Badge

enum LBPanelItemBadge: Equatable, Hashable {
    case none
    case download
    case editing
    case new
    case locked
    case downloadPending    // 待下载
    case downloading(progress: Float)  // 下载中
    case downloadFailed    // 下载失败
}

// MARK: - Sticker Download State

enum StickerDownloadState: Equatable {
    case notDownloaded    // 未下载
    case downloading(progress: Float)  // 下载中（带进度）
    case downloaded       // 已下载
    case failed          // 下载失败
}

// MARK: - Panel Content Item Action Type

enum LBPanelItemActionType: Equatable {
    case selectable
    case add
    case edit
    case blur
}

// MARK: - Panel Content Item

struct LBPanelContentItem: Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    let image: UIImage?
    let imageURL: URL?
    let styleType: LBPanelContentTemplate
    let isSelected: Bool
    let isDisabled: Bool  // True when switch is OFF
    let badge: LBPanelItemBadge
    let actionType: LBPanelItemActionType
    let sliderValue: Float?
    let source: LBPanelItemSource

    init(
        id: String,
        title: String,
        image: UIImage? = nil,
        imageURL: URL? = nil,
        styleType: LBPanelContentTemplate,
        isSelected: Bool = false,
        isDisabled: Bool = false,
        badge: LBPanelItemBadge = .none,
        actionType: LBPanelItemActionType = .selectable,
        sliderValue: Float? = nil,
        source: LBPanelItemSource
    ) {
        self.id = id
        self.title = title
        self.image = image
        self.imageURL = imageURL
        self.styleType = styleType
        self.isSelected = isSelected
        self.isDisabled = isDisabled
        self.badge = badge
        self.actionType = actionType
        self.sliderValue = sliderValue
        self.source = source
    }
}

// MARK: - Panel Leading Control

struct LBPanelLeadingControl: Equatable {
    let isVisible: Bool
    let isOn: Bool
    let isEnabled: Bool
    let label: String
    let showsDivider: Bool
    /// 当前分类是否存在可用（已授权）功能。false 时开关点击应被拦截并提示。
    /// 默认 true；`.hidden`（无开关）时无意义。
    let categoryHasUsableFunction: Bool

    init(
        isVisible: Bool,
        isOn: Bool,
        isEnabled: Bool,
        label: String,
        showsDivider: Bool,
        categoryHasUsableFunction: Bool = true
    ) {
        self.isVisible = isVisible
        self.isOn = isOn
        self.isEnabled = isEnabled
        self.label = label
        self.showsDivider = showsDivider
        self.categoryHasUsableFunction = categoryHasUsableFunction
    }

    /// 返回一个仅替换 `categoryHasUsableFunction` 的副本。
    func settingCategoryHasUsableFunction(_ value: Bool) -> LBPanelLeadingControl {
        LBPanelLeadingControl(
            isVisible: isVisible,
            isOn: isOn,
            isEnabled: isEnabled,
            label: label,
            showsDivider: showsDivider,
            categoryHasUsableFunction: value
        )
    }

    static let visible = LBPanelLeadingControl(
        isVisible: true,
        isOn: true,
        isEnabled: true,
        label: "已开启",
        showsDivider: true
    )
    static let hidden = LBPanelLeadingControl(
        isVisible: false,
        isOn: false,
        isEnabled: false,
        label: "",
        showsDivider: false
    )
}

// MARK: - Panel Footer State

struct LBPanelFooterState: Equatable {
    let isVisible: Bool
    let showsReset: Bool
    let showsSlider: Bool
    let showsTrailingAction: Bool
    let sliderValue: Float
    let displayValue: String

    static let hidden = LBPanelFooterState(
        isVisible: false, showsReset: false, showsSlider: false,
        showsTrailingAction: false, sliderValue: 0, displayValue: ""
    )
    static let standard = LBPanelFooterState(
        isVisible: true, showsReset: true, showsSlider: true,
        showsTrailingAction: true, sliderValue: 0.5, displayValue: "50%"
    )
}

// MARK: - Slider State

struct LBSliderState: Identifiable {
    let id: String
    let label: String
    let value: Float
    let displayValue: String
}

// MARK: - Hold to Disable State

struct LBHoldToDisableState {
    let label: String

    static let standard = LBHoldToDisableState(label: "按住关闭")
}

// MARK: - Parameter Control State

struct LBParameterControlState {
    let isVisible: Bool
    let sliders: [LBSliderState]
    let holdToDisable: LBHoldToDisableState

    static let hidden = LBParameterControlState(
        isVisible: false,
        sliders: [],
        holdToDisable: .standard
    )
}

// MARK: - Action Footer State

struct LBActionFooterState {
    let isVisible: Bool
    let showsReset: Bool
    let primaryAction: PrimaryActionType
    let showsCollapse: Bool

    enum PrimaryActionType {
        case shutter
        case download
    }

    static let standard = LBActionFooterState(
        isVisible: true,
        showsReset: true,
        primaryAction: .shutter,
        showsCollapse: true
    )
}

// MARK: - Bottom Panel Screen Model

struct LBBottomPanelScreenModel {
    let template: LBPanelContentTemplate
    let topTabs: [LBPanelTabItem]
    let selectedTopTabID: String
    let categories: [LBPanelCategoryItem]?
    let selectedCategoryID: String?
    let leadingControl: LBPanelLeadingControl
    let contentItems: [LBPanelContentItem]
    let footer: LBPanelFooterState
    let selectedItemID: String?
    let parameterControl: LBParameterControlState
    let actionFooter: LBActionFooterState

    var selectedItem: LBPanelContentItem? {
        contentItems.first { $0.id == selectedItemID }
    }
}

