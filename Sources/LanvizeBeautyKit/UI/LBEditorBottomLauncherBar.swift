import SwiftUI

struct LBEditorBottomLauncherBar: View {
    @ObservedObject var state: LBEditorState
    let onPrimaryTabTap: (LBEditorState.PrimaryTab) -> Void
    let onCaptureTap: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(Array(state.defaultBottomBarTabs.prefix(2)), id: \.id) { tab in
                    launcherItem(for: tab)
                        .frame(maxWidth: .infinity)
                }

                captureButton
                .frame(width: 88)

                ForEach(Array(state.defaultBottomBarTabs.suffix(2)), id: \.id) { tab in
                    launcherItem(for: tab)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, LBEditorLayout.bottomBarHorizontalPadding)
            .padding(.top, LBEditorLayout.bottomBarTopPadding)
            .padding(.bottom, LBEditorLayout.bottomBarBottomPadding)
            .background(Color.black)
        }
        .frame(maxWidth: .infinity)
        .frame(height: LBEditorLayout.bottomBarHeight)
    }

  private func launcherItem(for tab: LBEditorState.PrimaryTab) -> some View {
    let isSelected = state.launcherSelectedTab == tab

    return Button {
        onPrimaryTabTap(tab)
    } label: {
        VStack(spacing: 8) {
          Image(uiImage: lbImage(tab.iconName)!)
                .font(.system(size: LBEditorLayout.bottomBarItemIconSize, weight: .medium))
                .foregroundColor(isSelected ? .white : .white)
                .frame(width: 28, height: 28)

            Text(tab.displayTitle)
                .font(.custom("Manrope-Regular", size: LBEditorLayout.bottomBarItemLabelFontSize))
                .foregroundColor(isSelected ? .white : .white)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(state.isExporting)
    .opacity(state.isExporting ? 0.5 : 1.0)
  }

  @ViewBuilder
  private var captureButton: some View {
    // 通话上下文（call）隐藏中间的拍照/下载键，仅保留占位以维持 2+2 tab 布局。
    if !state.panelContext.showsPrimaryAction {
      Color.clear
    } else {
    Button(action: onCaptureTap) {
      ZStack {
        if state.sourceType == .photo {
          Image("lb_download", bundle: .module)
            .resizable()
            .aspectRatio(contentMode: .fit)
        } else if state.sourceType == .video {
          Image("lb_download", bundle: .module)
            .resizable()
            .aspectRatio(contentMode: .fit)
        } else {
          Image("lb_take_picture", bundle: .module)
            .resizable()
            .aspectRatio(contentMode: .fit)
        }
      }
    }
    .buttonStyle(.plain)
    .disabled(state.isExporting)
    .opacity(state.isExporting ? 0.5 : 1.0)
    .offset(y: 0)
    .accessibilityLabel(state.floatingPrimaryActionTitle)
    }
  }
}

#Preview {
    ZStack(alignment: .bottom) {
        Color.black.ignoresSafeArea()
        LBEditorBottomLauncherBar(
            state: LBEditorState(sourceType: .camera),
            onPrimaryTabTap: { _ in },
            onCaptureTap: {}
        )
    }
}
