import SwiftUI
import Kingfisher

/// 仅圆角顶部两角的形状（iOS 15 兼容，替代 iOS 16 的 `UnevenRoundedRectangle`）。
private struct TopRoundedShape: Shape {
    let radius: CGFloat
    func path(in rect: CGRect) -> Path {
        let bezier = UIBezierPath(
            roundedRect: rect,
            byRoundingCorners: [.topLeft, .topRight],
            cornerRadii: CGSize(width: radius, height: radius)
        )
        return Path(bezier.cgPath)
    }
}

/// 仅为「本地导入贴纸」项附加长按删除菜单；其余项不加，避免出现空的上下文菜单。
private struct LocalStickerDeleteMenu: ViewModifier {
  let item: LBPanelContentItem
  let onDelete: ((LBPanelItemSource) -> Void)?

  @ViewBuilder
  func body(content: Content) -> some View {
    if case .sticker = item.source, LocalStickerRepository.isLocalStickerId(item.id), let onDelete {
      content.contextMenu {
        Button(role: .destructive) {
          onDelete(item.source)
        } label: {
          Label("删除", systemImage: "trash")
        }
      }
    } else {
      content
    }
  }
}

struct LBEditorPresentedPanel: View {
  @ObservedObject var state: LBEditorState
  let onSecondaryTabSelect: (String) -> Void
  let onContentItemSelect: (LBPanelItemSource) -> Void
  let onResetTap: () -> Void
  let onDismissTap: () -> Void
  let onLeadingControlToggle: (Bool) -> Void
  let onSliderChange: (String, Float) -> Void
  let onHoldBegin: () -> Void
  let onHoldEnd: () -> Void
  let onPrimaryActionTap: () -> Void
  /// 本地导入贴纸的删除回调（可选）。仅本地贴纸项长按菜单触发；未设置时不提供删除。
  var onContentItemDelete: ((LBPanelItemSource) -> Void)? = nil
  
  private var panel: LBBottomPanelScreenModel {
    state.currentPanelModel
  }
  
  var body: some View {
    ZStack(alignment: .bottom) {
      if state.isBottomPanelPresented {
        panelContent
          .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
//    .ignoresSafeArea(edges: .top)
    .animation(.spring(duration: 0.35, bounce: 0.2), value: state.isBottomPanelPresented)
  }

  private var panelContent: some View {
    VStack(spacing: 0) {
      parameterRegion

      VStack(spacing: 0) {
        headerRegion
        bodyRegion
        footerRegion
      }
      .frame(maxWidth: .infinity, minHeight: panel.template == .filterThumb ? 301 : nil)
      .background(Color.black)
      .disabled(state.isExporting)
      .opacity(state.isExporting ? 0.5 : 1.0)
      .clipShape(
        TopRoundedShape(radius: LBEditorLayout.bottomBarCornerRadius)
      )
    }
  }
  
  private var parameterRegion: some View {
    Group {
      if panel.parameterControl.isVisible {
        LBParameterRegionView(
          state: panel.parameterControl,
          onSliderChange: onSliderChange,
          onHoldBegin: onHoldBegin,
          onHoldEnd: onHoldEnd
        )
      } else {
        switch panel.template {
        case .circularTool:
          Spacer().frame(height: 80)
        case .squareMaterial:

          if panel.selectedCategoryID == "风格妆" {
            Spacer().frame(height: 80)
          }else {
            Spacer().frame(height: 42)
          }
        case .roundResource:
          if panel.selectedCategoryID == "虚拟背景" {
            Spacer().frame(height: 80)
          }else {
            Spacer().frame(height: 42)
          }

        case .filterThumb:
          Spacer()
        case .stickerThumb:
          Spacer()
        case .stickerThumbNoSwitch:
          Spacer()
        }
      }
    }
  }
  
  private var headerRegion: some View {
    VStack(spacing: 10) {
      // 原有一级 tab（categories）
      if let categories = panel.categories, !categories.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 10) {
            ForEach(categories) { category in
              Button {
                if !state.isExporting {
                  onSecondaryTabSelect(category.id)
                }
              } label: {
                Text(category.title)
                  .font(.custom("Manrope-Regular", size: 12))
                  .foregroundColor(category.isSelected ? .white : .white.opacity(0.68))
                  .padding(.horizontal, 14)
                  .frame(height: 30)
                  .background(category.isSelected ? Color.white.opacity(0.16) : Color.white.opacity(0.08))
                  .clipShape(Capsule())
              }
              .buttonStyle(.plain)
              .disabled(state.isExporting)
            }
          }
          .padding(.horizontal, LBEditorLayout.bottomPanelHorizontalPadding)
        }
      }

      // 二级 tab（仅"单点妆"时显示）
      if case .makeup(.single) = state.activeTab {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 10) {
            ForEach(MakeupCategory.all) { category in
              Button {
                if !state.isExporting {
                  onSecondaryTabSelect(category.id)
                }
              } label: {
                Text(category.name)
                  .font(.custom("Manrope-Regular", size: 12))
                  .foregroundColor(category.id == state.currentMakeupCategory?.id ? .white : .white.opacity(0.68))
                  .padding(.horizontal, 14)
                  .frame(height: 30)
                  .background(category.id == state.currentMakeupCategory?.id ? Color.white.opacity(0.16) : Color.white.opacity(0.08))
                  .clipShape(Capsule())
              }
              .buttonStyle(.plain)
              .disabled(state.isExporting)
            }
          }
          .padding(.horizontal, LBEditorLayout.bottomPanelHorizontalPadding)
        }
      }
    }
    .padding(.top, 16)
  }
  
  private var bodyRegion: some View {
    HStack(spacing: 0) {
      if panel.template != .stickerThumb , panel.template != .stickerThumbNoSwitch, panel.template != .filterThumb {
        if panel.template.showsLeadingControl {
          leadingControlRegion
            .frame(width: 57)
          
          Divider()
            .overlay(Color.white.opacity(panel.leadingControl.showsDivider ? 0.08 : 0))
            .padding(.vertical, 24)
            .padding(.leading, 14)
        }
      }
      
      contentTemplateRegion
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .padding(.top, 14)
    .padding(.horizontal, LBEditorLayout.bottomPanelHorizontalPadding)
  }
  
  @ViewBuilder
  private var leadingControlRegion: some View {
    if panel.leadingControl.isVisible {
      VStack(spacing: 6) {
        LBSwitchView(
          isOn: panel.leadingControl.isOn,
          isEnabled: panel.leadingControl.isEnabled,
          action: { onLeadingControlToggle(!panel.leadingControl.isOn) }
        )
        Text(panel.leadingControl.isOn ? "已开启" : "已关闭")
          .font(.custom("Manrope-Regular", size: 11))
          .foregroundColor(.white.opacity(panel.leadingControl.isEnabled ? 0.7 : 0.45))
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      Color.clear
    }
  }
  
  @ViewBuilder
  private var contentTemplateRegion: some View {
    switch panel.template {
    case .circularTool:
      circularToolTemplate
    case .squareMaterial:
      squareMaterialTemplate
    case .roundResource:
      roundResourceTemplate
    case .filterThumb:
      filterThumbTemplate
    case .stickerThumb, .stickerThumbNoSwitch:
      stickerThumbTemplate
    }
  }
  
  private var circularToolTemplate: some View {
      ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 20) {
              ForEach(panel.contentItems) { item in
                  Button {
                      if !item.isDisabled && !state.isExporting {
                          onContentItemSelect(item.source)
                      }
                  } label: {
                      VStack(spacing: 8) {
                          ZStack {
                              Circle()
                                  .fill(item.isDisabled ? Color.white.opacity(0.04) : (item.isSelected ? Color.white.opacity(0.18) : Color.white.opacity(0.08)))
                                  .frame(width: 40, height: 40)
                              if let image = item.image {
                                  Image(uiImage: image)
                                      .resizable()
                                      .scaledToFit()
                                      .frame(width: 24, height: 24)
                                      .clipShape(Circle())
                                      .opacity(item.isDisabled ? 0.3 : 1.0)
                              } else {
                                  Image(systemName: "sparkles")
                                      .foregroundColor(item.isDisabled ? .white.opacity(0.3) : .white)
                              }
                          }
                          .overlay(alignment: .center) {
                              centeredLockOverlay(for: item.badge)
                          }
                          Text(item.title)
                              .font(.custom("Manrope-Regular", size: 12))
                              .foregroundColor(item.isDisabled ? .white.opacity(0.3) : (item.isSelected ? .white : .white.opacity(0.7)))
                              .lineLimit(1) // 单行不换行，超长自动挤压文字宽度
                      }
                  }
                  .buttonStyle(.plain)
                  .disabled(item.isDisabled || state.isExporting)
              }
          }
          .padding(.horizontal, 14)
      }
  }
  
  private var squareMaterialTemplate: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 14) {
        ForEach(panel.contentItems) { item in
          Button {
            if !item.isDisabled && !state.isExporting {
              onContentItemSelect(item.source)
            }
          } label: {
            VStack(spacing: 8) {
              ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                  .fill(item.isDisabled ? Color.white.opacity(0.04) : (item.isSelected ? Color.white.opacity(0.18) : Color.white.opacity(0.08)))
                  .frame(width: 46, height: 46)
                if let image = item.image {
                  Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 46, height: 46)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .opacity(item.isDisabled ? 0.3 : 1.0)
                }
                badgeView(for: item.badge)
                  .padding(6)
              }
              .overlay(alignment: .center) {
                centeredLockOverlay(for: item.badge)
              }
              Text(item.title)
                .font(.custom("Manrope-Regular", size: 12))
                .foregroundColor(item.isDisabled ? .white.opacity(0.3) : (item.isSelected ? .white : .white.opacity(0.7)))
            }
          }
          .buttonStyle(.plain)
          .disabled(item.isDisabled || state.isExporting)
        }
      }
      .padding(.horizontal, 14)
    }
  }
  
  private var roundResourceTemplate: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 16) {
        ForEach(panel.contentItems) { item in
          Button {
            if !item.isDisabled && !state.isExporting {
              onContentItemSelect(item.source)
            }
          } label: {
            VStack(spacing: 8) {
              ZStack(alignment: .topTrailing) {
                ZStack(alignment: .center) {
                  ZStack {
                    Circle()
                      .fill(item.isDisabled ? Color.white.opacity(0.04) : (item.isSelected ? Color.white.opacity(0.18) : Color.white.opacity(0.08)))
                      .frame(width: 40, height: 40)
                    if item.isSelected && !item.isDisabled {
                      Circle()
                        .stroke(Color.white, lineWidth: 2)
                        .frame(width: 40, height: 40)
                    }
                    if let image = item.image {
                      Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 40, height: 40)
                        .clipShape(Circle())
                        .opacity(item.isDisabled ? 0.3 : 1.0)
                    } else {
                      Image(systemName: symbolName(for: item.actionType))
                        .font(.system(size: 22, weight: .medium))
                        .foregroundColor(item.isDisabled ? .white.opacity(0.3) : .white)
                    }
                  }.overlay(alignment: .center) {
                    if item.actionType == .edit {
                      Circle()
                        .fill(Color.black.opacity(0.35))
                        .frame(width: 40, height: 40)
                    }
                  }

                  if item.actionType == .edit {
                    Image("bg_edit_icon", bundle: .module).frame(width: 20, height: 20, alignment: .center)
                  }
                }
                .overlay(alignment: .center) {
                  centeredLockOverlay(for: item.badge)
                }

                if (item.actionType != .add && item.actionType != .edit) || panel.selectedCategoryID == "贴纸" {
                  badgeView(for: item.badge)
                    .padding(4)
                }

              }
              Text(item.title)
                .font(.custom("Manrope-Regular", size: 12))
                .foregroundColor(item.isDisabled ? .white.opacity(0.3) : (item.isSelected ? .white : .white.opacity(0.7)))
            }
          }
        }
      }
      .padding(.horizontal, 6)
    }
  }
  
  private var filterThumbTemplate: some View {
    let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 5)
    return ScrollView(.vertical, showsIndicators: false) {
      LazyVGrid(columns: columns, spacing: 9) {
        ForEach(panel.contentItems) { item in
          Button {
            if !state.isExporting {
              onContentItemSelect(item.source)
            }
          } label: {
            VStack(spacing: 0) {
              ZStack(alignment: .topTrailing) {
                ZStack {
                  ZStack {
                    if let image = item.image {
                      Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 40, height: 40)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else if let url = item.imageURL {
                      KFImage(url)
                        .placeholder {
                          Color.clear
                        }
                        .resizable()
                        .scaledToFill()
                        .frame(width: 40, height: 40)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                  }.overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                      .stroke(item.isSelected ? Color("itemSelected", bundle: .module) : Color.clear, lineWidth: 2)
                  }
                  // 未授权项压暗（保持可点，点击弹提示；居中锁在外层，不受压暗影响）。
                  .opacity(item.badge == .locked ? 0.4 : 1)

                  if panel.template == .stickerThumb || panel.template == .stickerThumbNoSwitch || panel.template == .filterThumb {
                    stickerDownloadBadgeView(for: item.badge)
                      .padding(1)
                  }
                }
                .overlay(alignment: .center) {
                  centeredLockOverlay(for: item.badge)
                }
              }
              .padding(.vertical, 8)
              Text(item.title)
                .font(.custom("Manrope-Regular", size: 11))
                .foregroundColor(item.isSelected ? Color("itemSelected", bundle: .module) : .white.opacity(0.7))
                .lineLimit(1)
            }
          }
          .buttonStyle(.plain)
          .disabled(state.isExporting)
        }
      }
    }
  }

  private var stickerThumbTemplate: some View {
    let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 5)
    return ScrollView(.vertical, showsIndicators: false) {
      LazyVGrid(columns: columns, spacing: 9) {
        ForEach(panel.contentItems) { item in
          Button {
            if !state.isExporting {
              onContentItemSelect(item.source)
            }
          } label: {
            VStack(spacing: 0) {
              ZStack {
                ZStack {
                  if let image = item.image {
                    Image(uiImage: image)
                      .resizable()
                      .scaledToFill()
                      .frame(width: 40, height: 40)
                      .clipped()
                      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                  } else if let url = item.imageURL {
                    KFImage(url)
                      .placeholder {
                        Color.clear
                      }
                      .resizable()
                      .scaledToFill()
                      .frame(width: 40, height: 40)
                      .clipped()
                      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                  }
                }.overlay {
                  RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(item.isSelected ? Color("itemSelected", bundle: .module) : Color.clear, lineWidth: 2)
                }
                // 未授权项压暗（保持可点，点击弹提示；居中锁在外层，不受压暗影响）。
                .opacity(item.badge == .locked ? 0.4 : 1)
                
                if panel.template == .stickerThumb || panel.template == .stickerThumbNoSwitch || panel.template == .filterThumb {
                  stickerDownloadBadgeView(for: item.badge)
                    .padding(1)
                }
              }
              .overlay(alignment: .center) {
                centeredLockOverlay(for: item.badge)
              }
              .padding(.vertical, 8)
              Text(item.title)
                .font(.custom("Manrope-Regular", size: 11))
                .foregroundColor(item.isSelected ? Color("itemSelected", bundle: .module) : .white.opacity(0.7))
                .lineLimit(1)
            }
          }
          .buttonStyle(.plain)
          .disabled(state.isExporting)
          .modifier(LocalStickerDeleteMenu(item: item, onDelete: onContentItemDelete))
        }
      }
    }
  }
  
  @ViewBuilder
  private func badgeView(for badge: LBPanelItemBadge) -> some View {
    switch badge {
    case .none:
      EmptyView()
    case .download:
      miniBadge(symbol: "arrow.down.circle.fill")
    case .editing:
      miniBadge(symbol: "slider.horizontal.3")
    case .new:
      miniBadge(symbol: "plus.circle.fill")
    case .locked:
      // 锁改为缩略图居中蒙层（centeredLockOverlay），角标位置不再渲染。
      EmptyView()
    case .downloadPending:
      stickerDownloadBadge(symbol: "arrow.down.circle.fill", foregroundColor: .white)
    case .downloading(let progress):
      CircularProgressBadge(progress: progress)
    case .downloadFailed:
      stickerDownloadBadge(symbol: "exclamationmark.circle.fill", foregroundColor: .red)
    }
  }

  @ViewBuilder
  private func stickerDownloadBadgeView(for badge: LBPanelItemBadge) -> some View {
    switch badge {
    case .none:
      EmptyView()
    case .download:
      miniBadge(symbol: "arrow.down.circle.fill")
    case .editing:
      miniBadge(symbol: "slider.horizontal.3")
    case .new:
      miniBadge(symbol: "plus.circle.fill")
    case .locked:
      // 锁改为缩略图居中蒙层（centeredLockOverlay），角标位置不再渲染。
      EmptyView()
    case .downloadPending:
      stickerDownloadBadge(symbol: "arrow.down.circle.fill", foregroundColor: .white)
    case .downloading(let progress):
      CircularProgressBadge(progress: progress)
    case .downloadFailed:
      stickerDownloadBadge(symbol: "exclamationmark.circle.fill", foregroundColor: .red)
    }
  }

  private func stickerDownloadBadge(symbol: String, foregroundColor: Color) -> some View {
    Image(systemName: symbol)
      .font(.system(size: 14, weight: .semibold))
      .foregroundColor(foregroundColor)
      .clipShape(Circle())
  }

  struct CircularProgressBadge: View {
    let progress: Float

    var body: some View {
      ZStack {
        Circle()
          .stroke(Color.white.opacity(0.3), lineWidth: 1.5)
          .frame(width: 18, height: 18)
        Circle()
          .trim(from: 0, to: CGFloat(progress))
          .stroke(Color.white, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
          .frame(width: 18, height: 18)
          .rotationEffect(.degrees(-90))
      }
      .padding(4)
      .background(Color.black.opacity(0.6))
      .clipShape(Circle())
    }
  }
  
  private func miniBadge(symbol: String) -> some View {
    Image(systemName: symbol)
      .font(.system(size: 11, weight: .semibold))
      .foregroundColor(.white)
      .padding(4)
      .background(Color.black.opacity(0.6))
      .clipShape(Circle())
  }

  /// 未授权锁：居中覆盖在缩略图正中，形状无关（圆/方通用）。
  @ViewBuilder
  private func centeredLockOverlay(for badge: LBPanelItemBadge) -> some View {
    if case .locked = badge {
      Image(systemName: "lock.fill")
        .font(.system(size: 13, weight: .semibold))
        .foregroundColor(.white)
        .padding(6)
        .background(Color.black.opacity(0.55))
        .clipShape(Circle())
    }
  }
  
  private func symbolName(for actionType: LBPanelItemActionType) -> String {
    switch actionType {
    case .selectable:
      return "photo"
    case .add:
      return "plus"
    case .edit:
      return "slider.horizontal.3"
    case .blur:
      return "circle.lefthalf.filled"
    }
  }
  
  @ViewBuilder
  private var footerRegion: some View {
    if panel.actionFooter.isVisible {
      HStack(spacing: 12) {
        if panel.actionFooter.showsReset {
          Button(action: onResetTap) {
            Image("lb_reset", bundle: .module)
              .resizable()
              .scaledToFit()
              .frame(width: 68, height: 30)
          }
          .buttonStyle(.plain)
          .disabled(state.isExporting)
        }
        
        Spacer()

        // 通话上下文（call）隐藏拍照/下载/导出主按钮，仅保留重置与收起。
        if state.panelContext.showsPrimaryAction {
          primaryActionButton
        }

        Spacer()
        Spacer().frame(width: 30)
        
        if panel.actionFooter.showsCollapse {
          Button(action: onDismissTap) {
            Image("lb_down_arrow", bundle: .module)
              .resizable()
              .scaledToFit()
              .frame(width: 28, height: 28)
          }
          .buttonStyle(.plain)
          .disabled(state.isExporting)
        }
      }
      .padding(.horizontal, 28)
      .padding(.top, 14)
      .padding(.bottom, 14)
    }
  }
  
  private var primaryActionButton: some View {
    Button(action: onPrimaryActionTap) {
      if state.sourceType == .photo {
        Image("lb_download", bundle: .module)
          .resizable()
          .aspectRatio(contentMode: .fit)
          .frame(width: 52, height: 52)
      } else {
        Image("lb_take_picture", bundle: .module)
          .resizable()
          .aspectRatio(contentMode: .fit)
          .frame(width: 52, height: 52)
      }
    }
    .buttonStyle(.plain)
    .disabled(state.isExporting)
  }
}


#Preview {
  ZStack(alignment: .bottom) {
    Color.black.ignoresSafeArea()
    LBEditorPresentedPanel(
      state: LBEditorState(sourceType: .photo, isBottomPanelPresented: true),
      onSecondaryTabSelect: { _ in },
      onContentItemSelect: { _ in },
      onResetTap: {},
      onDismissTap: {},
      onLeadingControlToggle: { _ in },
      onSliderChange: { _, _ in },
      onHoldBegin: {},
      onHoldEnd: {},
      onPrimaryActionTap: {}
    )
  }
}
