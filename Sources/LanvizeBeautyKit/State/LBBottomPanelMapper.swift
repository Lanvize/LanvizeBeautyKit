import Foundation
import UIKit
internal import gpupixel

// MARK: - 鉴权调试：素材 id/key dump
//
// 用于定位「滤镜/贴纸提示未授权」的 id 命名空间问题：把 App 侧素材的 id 与 key
// 一并打出，配合 SDK 侧【AUTH-PB】allowedIds 明文比对，判断证书 allowedIds 到底
// 按 id 还是 key 存储。仅在 BeautyAuthorizationService.debugLogEnabled 开启时输出，
// 并按 (kind:id) 去重，避免面板频繁重建刷屏。
private enum AuthMaterialLogDedupe {
  nonisolated(unsafe) static var seen = Set<String>()
}

private func debugLogMaterialAuth(_ kind: String, id: String, key: String) {
  guard BeautyAuthorizationService.debugLogEnabled else { return }
  let dedupeKey = "\(kind):\(id)"
  guard !AuthMaterialLogDedupe.seen.contains(dedupeKey) else { return }
  AuthMaterialLogDedupe.seen.insert(dedupeKey)
  let authorized = kind == "filter"
    ? BeautyAuthorizationService.evaluate(.filter(id))
    : BeautyAuthorizationService.evaluate(.sticker(id))
  print("【AUTH-APP-MAT】\(kind) id=\(id) key=\(key) authorized=\(authorized)")
}

// MARK: - PrimaryTab Extension for Sub Tab Items

extension LBEditorState.PrimaryTab {
  func makeSubTabItems() -> [LBPanelTabItem] {
    switch self {
    case .beauty(let selected):
      return BeautySubTab.allCases.map { sub in
        LBPanelTabItem(id: sub.rawValue, title: sub.rawValue, isSelected: sub == selected)
      }
    case .makeup(let selected):
      return MakeupSubTab.allCases.map { sub in
        LBPanelTabItem(id: sub.rawValue, title: sub.rawValue, isSelected: sub == selected)
      }
    case .stickerEffect(let selected):
      return StickerEffectSubTab.allCases.map { sub in
        LBPanelTabItem(id: sub.rawValue, title: sub.rawValue, isSelected: sub == selected)
      }
    case .filter:
      return []
    }
  }
}

// MARK: - LBBottomPanelMapper

@MainActor
struct LBBottomPanelMapper {
  func makeScreenModel(from state: LBEditorState) -> LBBottomPanelScreenModel {
    
    switch state.activeTab {
    case .beauty:
      return makeBeautyModel(from: state)
    case .makeup:
      return makeMakeupModel(from: state)
    case .filter:
      return makeFilterModel(from: state)
    case .stickerEffect:
      return makeEffectModel(from: state)
    }
  }

  // MARK: - Leading Control State Helper

  private func leadingControlState(for categoryID: String) -> LBPanelLeadingControl {
    // "贴纸" category has no switch control
    if categoryID == "贴纸" {
      return .hidden
    }

    // Check if this is first time opening (no persisted switch state)
    let hasPersistedState: Bool
    if categoryID == "基础" || categoryID == "高级" {
      hasPersistedState = BeautyPreferenceStore.shared.hasPersistedSwitchState(for: categoryID)
    } else {
      hasPersistedState = BeautyPreferenceStore.shared.hasPersistedSwitchState(for: categoryID)
    }

    // First time: default to OFF
    // After first toggle: use persisted value
    let isOn: Bool
    if !hasPersistedState {
      isOn = false
    } else if categoryID == "基础" || categoryID == "高级" {
      isOn = BeautyPreferenceStore.shared.loadFaceEnabled()
    } else {
      isOn = BeautyPreferenceStore.shared.loadEnabled(categoryID: categoryID)
    }

    return LBPanelLeadingControl(
      isVisible: true,
      isOn: isOn,
      isEnabled: true,
      label: categoryID,
      showsDivider: true
    )
  }

  // MARK: - Beauty Model

  private func makeBeautyModel(from state: LBEditorState) -> LBBottomPanelScreenModel {
    guard let beautySubTab = state.beautySubTab else {
      return emptyModel(for: state)
    }

    let categories = LBEditorState.PrimaryTab.BeautySubTab.allCases.map {
      LBPanelCategoryItem(id: $0.rawValue, title: $0.rawValue, isSelected: beautySubTab == $0)
    }

    let leadingControl = leadingControlState(for: beautySubTab.rawValue)
    let isDisabled = !leadingControl.isOn

    let sourceItems = beautySubTab == .basic
    ? Array(FaceParamItem.all.prefix(3))
    : Array(FaceParamItem.all.dropFirst(3))

    let items = sourceItems.map { item in
      LBPanelContentItem(
        id: item.id,
        title: item.name,
        image: item.icon,
        imageURL: nil,
        styleType: .circularTool,
        isSelected: isDisabled ? false : (state.selectedContentItemSource == .face(item.id)),
        isDisabled: isDisabled,
        sliderValue: state.sliderValue(for: .face(item.id)),
        source: .face(item.id)
      )
    }

    // 门控：当前分类（基础/高级各自子集）是否存在可用功能。
    let gatedControl = leadingControl.settingCategoryHasUsableFunction(
      BeautyAuthorizationService.hasUsableFunction(tab: .face, itemSources: items.map { $0.source })
    )

    return LBBottomPanelScreenModel(
      template: .circularTool,
      topTabs: state.activeTab.makeSubTabItems(),
      selectedTopTabID: state.activeTab.displayTitle,
      categories: categories,
      selectedCategoryID: beautySubTab.rawValue,
      leadingControl: gatedControl,
      contentItems: applyAuthBadges(items),
      footer: .hidden,
      selectedItemID: selectedItemID(in: items, source: state.selectedContentItemSource),
      parameterControl: parameterControlState(from: items, selected: state.selectedContentItemSource),
      actionFooter: actionFooterState()
    )
  }

  // MARK: - Makeup Model

  private func makeMakeupModel(from state: LBEditorState) -> LBBottomPanelScreenModel {
    guard let makeupSubTab = state.makeupSubTab else {
      return emptyModel(for: state)
    }

    let categories = LBEditorState.PrimaryTab.MakeupSubTab.allCases.map {
      LBPanelCategoryItem(id: $0.rawValue, title: $0.rawValue, isSelected: makeupSubTab == $0)
    }

    let leadingControl = leadingControlState(for: makeupSubTab.rawValue)
    let isDisabled = !leadingControl.isOn

    let items: [LBPanelContentItem]
    let template: LBPanelContentTemplate
    let parameterControl: LBParameterControlState

    switch makeupSubTab {
    case .style:
      items = StylePresetItem.all.map { item in
        LBPanelContentItem(
          id: item.id,
          title: item.name,
          image: item.icon,
          imageURL: nil,
          styleType: .squareMaterial,
          isSelected: isDisabled ? false : (state.selectedContentItemSource == .stylePreset(item.id)),
          isDisabled: isDisabled,
          sliderValue: item.id == "none" ? nil : state.sliderValue(for: .stylePreset(item.id)),
          source: .stylePreset(item.id)
        )
      }
      template = .squareMaterial
      parameterControl = makeupStyleParameterControl(from: state, items: items)

    case .single:
      let currentCategory = state.currentMakeupCategory ?? MakeupCategory.all.first!
      items = currentCategory.styles.map { style in
        let isSelected = state.selectedContentItemSource == .makeup(categoryID: currentCategory.id, styleID: style.id)
        return LBPanelContentItem(
          id: style.id,
          title: style.name,
          image: style.icon,
          imageURL: nil,
          styleType: .squareMaterial,
          isSelected: isDisabled ? false : isSelected,
          isDisabled: isDisabled,
          sliderValue: style.id == "none" ? nil : state.sliderValue(for: .makeup(categoryID: currentCategory.id, styleID: style.id)),
          source: .makeup(categoryID: currentCategory.id, styleID: style.id)
        )
      }
      template = .squareMaterial
      parameterControl = parameterControlState(from: items, selected: state.selectedContentItemSource)
    }

    // 门控：风格妆 → style 模块；单点妆 → makeup 模块。
    let makeupTab: FilterTab = makeupSubTab == .style ? .style : .makeup
    let gatedControl = leadingControl.settingCategoryHasUsableFunction(
      BeautyAuthorizationService.hasUsableFunction(tab: makeupTab, itemSources: items.map { $0.source })
    )

    return LBBottomPanelScreenModel(
      template: template,
      topTabs: state.activeTab.makeSubTabItems(),
      selectedTopTabID: state.activeTab.displayTitle,
      categories: categories,
      selectedCategoryID: categories.first(where: { $0.isSelected })?.id,
      leadingControl: gatedControl,
      contentItems: applyAuthBadges(items),
      footer: .hidden,
      selectedItemID: selectedItemID(in: items, source: state.selectedContentItemSource),
      parameterControl: parameterControl,
      actionFooter: actionFooterState()
    )
  }

  private func makeupStyleParameterControl(from state: LBEditorState, items: [LBPanelContentItem]) -> LBParameterControlState {
    guard let selectedItem = items.first(where: { $0.source == state.selectedContentItemSource }),
          let sliderValue = selectedItem.sliderValue else {
      return .hidden
    }

    let beautyPercent = Int((sliderValue * 100).rounded())

    // Style beauty "filter" intensity comes from the SDK subscript directly.
    let filterValue: Float
    if let item = StylePresetItem.all.first(where: { $0.id == selectedItem.id }),
       item.case != .none {
        filterValue = FilterEngine.engine.filter.styleBeauty[item.case, .filter]
    } else {
        filterValue = 0.5
    }
    let filterPercent = Int((filterValue * 100).rounded())

    let beautySlider = LBSliderState(
      id: "\(selectedItem.id)-beauty",
      label: "妆",
      value: sliderValue,
      displayValue: "\(beautyPercent)%"
    )

    let filterSlider = LBSliderState(
      id: "\(selectedItem.id)-filter",
      label: "滤镜",
      value: filterValue,
      displayValue: "\(filterPercent)%"
    )

    return LBParameterControlState(
      isVisible: true,
      sliders: [beautySlider, filterSlider],
      holdToDisable: .standard
    )
  }

  // MARK: - Filter Model

  private func makeFilterModel(from state: LBEditorState) -> LBBottomPanelScreenModel {
    let categories = [
      LBPanelCategoryItem(id: FilterTab.filter.title, title: FilterTab.filter.title, isSelected: state.styleFilterCategorySelected),
      LBPanelCategoryItem(id: FilterTab.color.title, title: FilterTab.color.title, isSelected: !state.styleFilterCategorySelected)
    ]

    let selectedCategoryID = state.styleFilterCategorySelected ? FilterTab.filter.title : FilterTab.color.title
    let leadingControl = leadingControlState(for: selectedCategoryID)
//    let isDisabled = !leadingControl.isOn
    let isDisabled = false

    if state.styleFilterCategorySelected {
      // Build filter items from FilterEngine availableStyles
      var items = state.availableStyles.map { style in
        let downloadState = state.getStyleDownloadState(for: style.id)
        let badge = badgeFromDownloadState(downloadState)
        debugLogMaterialAuth("filter", id: style.id, key: style.key)

        return LBPanelContentItem(
          id: style.id,
          title: style.name,
          image: nil,
          imageURL: URL(string: style.breviarie),
          styleType: .filterThumb,
          isSelected: isDisabled ? false : (state.selectedContentItemSource == .filter(style.id)),
          isDisabled: isDisabled,
          badge: badge,
          sliderValue: state.sliderValue(for: .filter(style.id)),
          source: .filter(style.id)
        )
      }
      
      // Add "无" placeholder item at the beginning
      items.insert(LBPanelContentItem(
        id: "lb_none",
        title: "无",
        image: lbImage("lb_none"),
        imageURL: nil,
        styleType: .filterThumb,
        isSelected: isDisabled ? false : (state.selectedContentItemSource == .filter("lb_none")),
        isDisabled: isDisabled,
        badge: .none,
        sliderValue: nil,
        source: .filter("lb_none")
      ), at: 0)

      let gatedControl = leadingControl.settingCategoryHasUsableFunction(
        BeautyAuthorizationService.hasUsableFunction(tab: .filter, itemSources: items.map { $0.source })
      )

      return LBBottomPanelScreenModel(
        template: .filterThumb,
        topTabs: state.activeTab.makeSubTabItems(),
        selectedTopTabID: state.activeTab.displayTitle,
        categories: categories,
        selectedCategoryID: selectedCategoryID,
        leadingControl: gatedControl,
        contentItems: applyAuthBadges(items),
        footer: .hidden,
        selectedItemID: selectedItemID(in: items, source: state.selectedContentItemSource),
        parameterControl: parameterControlState(from: items, selected: state.selectedContentItemSource),
        actionFooter: actionFooterState()
      )
    } else {
      let items = ColorParamItem.all.map { item in
        LBPanelContentItem(
          id: item.id,
          title: item.name,
          image: item.icon,
          imageURL: nil,
          styleType: .circularTool,
          isSelected: isDisabled ? false : (state.selectedContentItemSource == .color(item.id)),
          isDisabled: isDisabled,
          sliderValue: state.sliderValue(for: .color(item.id)),
          source: .color(item.id)
        )
      }

      let gatedControl = leadingControl.settingCategoryHasUsableFunction(
        BeautyAuthorizationService.hasUsableFunction(tab: .color, itemSources: items.map { $0.source })
      )

      return LBBottomPanelScreenModel(
        template: .circularTool,
        topTabs: state.activeTab.makeSubTabItems(),
        selectedTopTabID: state.activeTab.displayTitle,
        categories: categories,
        selectedCategoryID: selectedCategoryID,
        leadingControl: gatedControl,
        contentItems: applyAuthBadges(items),
        footer: .hidden,
        selectedItemID: selectedItemID(in: items, source: state.selectedContentItemSource),
        parameterControl: parameterControlState(from: items, selected: state.selectedContentItemSource),
        actionFooter: actionFooterState()
      )
    }
  }

  // MARK: - Sticker Effect Model

  func makeEffectModel(from state: LBEditorState) -> LBBottomPanelScreenModel {
    guard let stickerEffectSubTab = state.stickerEffectSubTab else {
      return emptyModel(for: state)
    }

    let categories = LBEditorState.PrimaryTab.StickerEffectSubTab.allCases.map {
      LBPanelCategoryItem(id: $0.rawValue, title: $0.rawValue, isSelected: stickerEffectSubTab == $0)
    }

    let leadingControl = leadingControlState(for: stickerEffectSubTab.rawValue)
    // Sticker has no switch, so it should never be disabled
    let isSwitchDisabled = stickerEffectSubTab == .sticker ? false : !leadingControl.isOn

    var items: [LBPanelContentItem]
    let template: LBPanelContentTemplate

    switch stickerEffectSubTab {
    case .sticker:
      items = state.materials.map { material in
        let downloadState = state.getStickerDownloadState(for: material.id)
        let badge = badgeFromDownloadState(downloadState)
        debugLogMaterialAuth("sticker", id: material.id, key: material.key)

        return LBPanelContentItem(
          id: material.id,
          title: material.name,
          image: nil,
          imageURL: URL(string: material.breviarie),
          styleType: .stickerThumb,
          isSelected: state.selectedContentItemSource == .sticker(material.id),
          isDisabled: false, // Sticker has no switch
          badge: badge,
          sliderValue: nil,
          source: .sticker(material.id)
        )
      }
      items.insert(LBPanelContentItem(
        id: "lb_none",
        title: "无",
        image: lbImage("lb_none"),
        imageURL: nil,
        styleType: .stickerThumb,
        isSelected: state.selectedContentItemSource == .sticker("lb_none"),
        isDisabled: false, // Sticker has no switch
        sliderValue: nil,
        source: .sticker("lb_none")
      ), at: 0)

      // 本地导入贴纸：紧随「无」之后。缩略图用本地 UIImage（stickerThumb 模板 image 优先于 imageURL），
      // 无缩略图时回退占位图标。id 走 `local_` 命名空间，与服务端素材互不冲突。
      let localItems = state.localStickerItems.map { local -> LBPanelContentItem in
        LBPanelContentItem(
          id: local.id,
          title: local.name,
          image: LocalStickerRepository.shared.thumbnail(for: local.id) ?? lbImage("lb_none"),
          imageURL: nil,
          styleType: .stickerThumb,
          isSelected: state.selectedContentItemSource == .sticker(local.id),
          isDisabled: false,
          badge: .none,
          sliderValue: nil,
          source: .sticker(local.id)
        )
      }
      if !localItems.isEmpty {
        items.insert(contentsOf: localItems, at: 1)
      }

      // 「导入」入口（末尾，操作项：点击弹文件选择器）。
      items.append(LBPanelContentItem(
        id: "sticker_import",
        title: "导入",
        image: lbImage("bg_add") ?? UIImage(systemName: "plus"),
        imageURL: nil,
        styleType: .stickerThumb,
        badge: .new,
        actionType: .add,
        sliderValue: nil,
        source: .customAction("sticker_import")
      ))
      template = .stickerThumb

    case .effects:
      items = EffectItem.all.map { item in
        LBPanelContentItem(
          id: item.id,
          title: item.name,
          image: item.icon,
          imageURL: nil,
          styleType: .circularTool,
          isSelected: isSwitchDisabled ? false : (state.selectedContentItemSource == .effect(item.id)),
          isDisabled: isSwitchDisabled,
          sliderValue: item.isParameterized ? state.sliderValue(for: .effect(item.id)) : nil,
          source: .effect(item.id)
        )
      }
      template = .circularTool

    case .virtualBackground:
      items = VirtualBGItem.all.map { item in
        let actionType: LBPanelItemActionType = item.type == .blur ? .blur : .selectable
        return LBPanelContentItem(
          id: item.id,
          title: item.name,
          image: item.icon,
          imageURL: nil,
          styleType: .roundResource,
          isSelected: isSwitchDisabled ? false : (state.selectedContentItemSource == .virtualBackground(item.id)),
          isDisabled: isSwitchDisabled,
          actionType: actionType,
          sliderValue: nil,
          source: .virtualBackground(item.id)
        )
      }

      if let customImage = state.customVirtualBGImage {
        let editIcon = lbImage("bg_edit_icon") ?? UIImage(systemName: "pencil")!
//        let blurredImage = makeBlurredImageWithOverlay(
//          baseImage: customImage,
//          overlayIcon: editIcon
//        )

        items.append(LBPanelContentItem(
          id: "custom_edit",
          title: "编辑",
          image: customImage,
          imageURL: nil,
          styleType: .roundResource,
          isSelected: isSwitchDisabled ? false : (state.selectedContentItemSource == .virtualBackground("custom")),
          isDisabled: isSwitchDisabled,
          actionType: .edit,
          sliderValue: nil,
          source: .customAction("virtual_bg_edit")
        ))
      }

      items.append(LBPanelContentItem(
        id: "custom_add",
        title: "添加",
        image: lbImage("bg_add") ?? UIImage(systemName: "plus"),
        imageURL: nil,
        styleType: .roundResource,
        badge: .new,
        actionType: .add,
        sliderValue: nil,
        source: .customAction("virtual_bg_add")
      ))

      template = .roundResource
    }

    // 门控：贴纸无开关不计；特效 → effects 模块；虚拟背景 → virtualBG 模块。
    let effectTab: FilterTab? = {
      switch stickerEffectSubTab {
      case .sticker: return nil
      case .effects: return .effects
      case .virtualBackground: return .virtualBG
      }
    }()
    let gatedControl: LBPanelLeadingControl
    if let effectTab {
      gatedControl = leadingControl.settingCategoryHasUsableFunction(
        BeautyAuthorizationService.hasUsableFunction(tab: effectTab, itemSources: items.map { $0.source })
      )
    } else {
      gatedControl = leadingControl
    }

    return LBBottomPanelScreenModel(
      template: template,
      topTabs: state.activeTab.makeSubTabItems(),
      selectedTopTabID: state.activeTab.displayTitle,
      categories: categories,
      selectedCategoryID: stickerEffectSubTab.rawValue,
      leadingControl: gatedControl,
      contentItems: applyAuthBadges(items),
      footer: .hidden,
      selectedItemID: selectedItemID(in: items, source: state.selectedContentItemSource),
      parameterControl: parameterControlState(from: items, selected: state.selectedContentItemSource),
      actionFooter: actionFooterState()
    )
  }

  // MARK: - Helper Methods

  private func makeBlurredImageWithOverlay(baseImage: UIImage, overlayIcon: UIImage) -> UIImage {
    let size = baseImage.size
    let renderer = UIGraphicsImageRenderer(size: size)
    
    return renderer.image { context in
      baseImage.draw(in: CGRect(origin: .zero, size: size))
      
      let iconSize = CGSize(width: size.width * 0.35, height: size.height * 0.35)
      let iconRect = CGRect(
        x: (size.width - iconSize.width) / 2,
        y: (size.height - iconSize.height) / 2,
        width: iconSize.width,
        height: iconSize.height
      )
      overlayIcon.draw(in: iconRect)
    }
  }
  
  private func applyGaussianBlur(to image: UIImage, radius: CGFloat) -> UIImage? {
    guard let ciImage = CIImage(image: image) else { return nil }
    let filter = CIFilter(name: "CIGaussianBlur")
    filter?.setValue(ciImage, forKey: kCIInputImageKey)
    filter?.setValue(radius, forKey: kCIInputRadiusKey)
    guard let output = filter?.outputImage else { return nil }
    let context = CIContext(options: nil)
    guard let cgImage = context.createCGImage(output, from: ciImage.extent) else { return nil }
    return UIImage(cgImage: cgImage)
  }
  
  private func emptyModel(for state: LBEditorState) -> LBBottomPanelScreenModel {
    LBBottomPanelScreenModel(
      template: .circularTool,
      topTabs: [],
      selectedTopTabID: state.activeTab.displayTitle,
      categories: nil,
      selectedCategoryID: nil,
      leadingControl: .hidden,
      contentItems: [],
      footer: .hidden,
      selectedItemID: nil,
      parameterControl: .hidden,
      actionFooter: actionFooterState()
    )
  }

  private func selectedItemID(in items: [LBPanelContentItem], source: LBPanelItemSource?) -> String? {
    items.first(where: { $0.source == source })?.id ?? items.first?.id
  }

  func parameterControlState(from items: [LBPanelContentItem], selected: LBPanelItemSource?) -> LBParameterControlState {
    guard let selectedItem = items.first(where: { $0.source == selected }),
          let sliderValue = selectedItem.sliderValue else {
      return .hidden
    }

    let percent = Int((sliderValue * 100).rounded())
    let slider = LBSliderState(
      id: selectedItem.id,
      label: "",
      value: sliderValue,
      displayValue: "\(percent)%"
    )

    return LBParameterControlState(
      isVisible: true,
      sliders: [slider],
      holdToDisable: .standard
    )
  }

  func actionFooterState() -> LBActionFooterState {
    return .standard
  }

  /// 两级鉴权：给未授权 item 打 `.locked` 徽标（保持可点击、不置灰）。
  /// 仅在原本无徽标（`.none`）时覆盖，以免遮盖下载态徽标。
  private func applyAuthBadges(_ items: [LBPanelContentItem]) -> [LBPanelContentItem] {
    items.map { item in
      // 操作项（虚拟背景 添加/编辑）不打锁，仅在点击时弹提示。
      if case .customAction = item.source { return item }
      guard item.badge == .none,
            !BeautyAuthorizationService.evaluate(item.source) else { return item }
      return LBPanelContentItem(
        id: item.id,
        title: item.title,
        image: item.image,
        imageURL: item.imageURL,
        styleType: item.styleType,
        isSelected: item.isSelected,
        isDisabled: item.isDisabled,
        badge: .locked,
        actionType: item.actionType,
        sliderValue: item.sliderValue,
        source: item.source
      )
    }
  }

  private func badgeFromDownloadState(_ state: StickerDownloadState) -> LBPanelItemBadge {
    switch state {
    case .notDownloaded:
      return .downloadPending
    case .downloading(let progress):
      return .downloading(progress: progress)
    case .downloaded:
      return .none
    case .failed:
      return .downloadFailed
    }
  }
}
