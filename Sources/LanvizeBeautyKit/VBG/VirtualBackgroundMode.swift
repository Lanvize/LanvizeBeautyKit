import LanvizeGLBeauty
import UIKit

/// 宿主面向的虚拟背景形态。
///
/// 与内核的 `VirtualBackgroundStyle` 分开，是因为两者的边界不同：这一层收 `UIImage`
/// （宿主从相册/资源里拿到的东西），内核那一层收 `CGImage`，纹理上传由持有 device 的
/// 一方做。`.none` 在内核侧表达为「没有形态」而非某个具体形态——枚举里多一个
/// 「关闭」取值，就不会有人把「关闭」实现成「模糊但不显示」。
public enum VirtualBackgroundMode: Equatable {
    case none
    case blur
    case image(UIImage?)

    /// 映射到处理链的形态。`.none`、以及取不到位图的 `.image` 均映射为 `nil`（不合成）。
    var pipelineStyle: VirtualBackgroundStyle? {
        switch self {
        case .none:
            return nil
        case .blur:
            return .blur
        case .image(let image):
            // 拿不到 `cgImage` 的 UIImage 是存在的（纯 CIImage 背书、或已被释放的
            // 后备存储）。此时回退到 `nil` 而非 `.blur`：调用方给的是一张图，
            // 悄悄换成模糊会让「为什么背景不是我选的那张」无从排查。
            guard let cgImage = image?.cgImage else { return nil }
            return .image(cgImage)
        }
    }
}
