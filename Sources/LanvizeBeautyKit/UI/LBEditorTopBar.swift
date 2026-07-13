import SwiftUI

struct LBEditorTopBar: View {
    enum TopBarItem: String, Identifiable, CaseIterable {
        case back = "返回"
        case album = "相册"
        case rotate = "旋转"
        case flip = "翻转"

        var id: String { rawValue }

        var iconName: String {
            switch self {
            case .back:
                return "chevron.left"
            case .album:
                return "photo.on.rectangle"
            case .rotate:
                return "rotate.right"
            case .flip:
                return "arrow.left.and.right.righttriangle.left.righttriangle.right"
            }
        }
    }

    let sourceType: LBSourceType
    let topSafeAreaInset: CGFloat
    let onItemTap: (TopBarItem) -> Void

    private var items: [TopBarItem] {
        switch sourceType {
        case .camera:
            return [.back, .flip]
        case .photo, .video:
            return [.back, .album, .rotate, .flip]
        }
    }

    private var totalHeight: CGFloat {
        topSafeAreaInset + LBEditorLayout.topBarStatusAreaHeight + LBEditorLayout.topBarActionRowHeight
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color.clear)
                .frame(width: .infinity, height: topSafeAreaInset + LBEditorLayout.topBarStatusAreaHeight)

            HStack(spacing: 0) {
                ForEach(items) { item in
                    TopBarActionCell(item: item) {
                        onItemTap(item)
                    }
                    .frame(width: .infinity, height: LBEditorLayout.topBarActionRowHeight)
                }
            }
            .frame(width: .infinity, height: LBEditorLayout.topBarActionRowHeight)
        }
        .frame(width: .infinity, height: totalHeight)
        .background(LBEditorLayout.topBarBackgroundColor)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(LBEditorLayout.topBarDividerColor)
                .frame(width: .infinity, height: LBEditorLayout.topBarDividerHeight)
        }
    }
}

private struct TopBarActionCell: View {
    let item: LBEditorTopBar.TopBarItem
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: LBEditorLayout.topBarCellIconTextSpacing) {
                Image(systemName: item.iconName)
                    .font(.system(size: LBEditorLayout.topBarIconSize, weight: .medium))
                    .foregroundColor(LBEditorLayout.topBarTextColor)

                Text(item.rawValue)
                    .font(.custom(LBEditorLayout.topBarFontName, size: LBEditorLayout.topBarFontSize))
                    .foregroundColor(LBEditorLayout.topBarTextColor)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
    }
}

#if DEBUG
#Preview("camera") {
    ZStack(alignment: .top) {
        Color.black.ignoresSafeArea()
        LBEditorTopBar(sourceType: .camera, topSafeAreaInset: 59) { _ in }
    }
}

#Preview("photo") {
    ZStack(alignment: .top) {
        Color.black.ignoresSafeArea()
        LBEditorTopBar(sourceType: .photo, topSafeAreaInset: 59) { _ in }
    }
}
#endif
