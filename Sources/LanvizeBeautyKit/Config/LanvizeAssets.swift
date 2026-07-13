import UIKit

/// 统一从本包资源 bundle 加载图片。
///
/// Swift Package 里 `UIImage(named:)` 默认查 `Bundle.main`（宿主 App），
/// 会导致迁入的美颜图标全部丢失。所有模型/映射层的图标加载改走此函数，
/// 显式指向 `Bundle.module`。
func lbImage(_ name: String) -> UIImage? {
    UIImage(named: name, in: .module, compatibleWith: nil)
}
