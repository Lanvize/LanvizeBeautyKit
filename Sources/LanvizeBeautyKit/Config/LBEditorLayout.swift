import CoreGraphics
import SwiftUI

enum LBEditorLayout {
    // MARK: - Top Bar

    static let topBarStatusAreaHeight: CGFloat = 64
    static let topBarActionRowHeight: CGFloat = 44
    static let topBarIconSize: CGFloat = 24
    static let topBarCellIconTextSpacing: CGFloat = 6
    static let topBarFontName: String = "Manrope-Regular"
    static let topBarFontSize: CGFloat = 11
    static let topBarTextColor: Color = .white
    static let topBarBackgroundColor: Color = .black
    static let topBarDividerColor: Color = .white.opacity(0.08)
    static let topBarDividerHeight: CGFloat = 1 / UIScreen.main.scale

    // MARK: - Content

    static let contentHorizontalInset: CGFloat = 0
    static let contentTopInset: CGFloat = 88
    static let contentBottomInset: CGFloat = bottomBarHeight
    static let contentCornerRadius: CGFloat = 0

    // MARK: - Bottom Panel

    static let bottomPanelHeight: CGFloat = 254
    static let bottomPanelAndSliderHeight: CGFloat = 335
    static let bottomOperationBarHeight: CGFloat = 121
    static let bottomBarHeight: CGFloat = 112
    static let bottomBarCornerRadius: CGFloat = 20
    static let bottomBarHorizontalPadding: CGFloat = 20
    static let bottomBarTopPadding: CGFloat = 22
    static let bottomBarBottomPadding: CGFloat = 36
    static let bottomBarItemIconSize: CGFloat = 28
    static let bottomBarItemLabelFontSize: CGFloat = 12
    static let bottomBarHomeIndicatorWidth: CGFloat = 134
    static let bottomBarHomeIndicatorHeight: CGFloat = 5
    static let bottomBarHomeIndicatorBottomInset: CGFloat = 8
    static let bottomPanelHorizontalPadding: CGFloat = 20
    static let bottomPanelLeadingWidth: CGFloat = 72
}
