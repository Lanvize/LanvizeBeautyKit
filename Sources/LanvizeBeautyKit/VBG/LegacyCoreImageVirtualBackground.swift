import Foundation
import UIKit
import CoreVideo
internal import gpupixel

/// 改造前的虚拟背景：Vision 抠图 + CoreImage 合成，全程 CPU/CIContext。
///
/// 纹理链路下的对应物是内核的 `LanvizeVideoCore.VirtualBackgroundFeature`
/// （Metal compute + `VisionSegmentationProvider`）。本类只在
/// `VideoPipeline.mode == .buffer` 时被驱动，用于取改造前的基线。
///
/// 它原名就叫 `VirtualBackgroundFeature`，改名是因为内核那份同名类型现在也在依赖图里：
/// 同名不冲突（分属两个 module），但「这一行用的是哪一个」就得靠 import 顺序去推，
/// 而这两者的像素输出并不一致。
///
/// - Warning: 携带改造前的两个已知缺陷：输出池声明
///   `kCVPixelBufferMetalCompatibilityKey: false`（产物不能绑 Metal 纹理），
///   以及抠图不可用时重发缓存的上一帧（表现为画面定格）。这是它本来的样子，
///   测量基线时不要修，也不要拿它的定格行为去判断纹理链路。
public final class LegacyCoreImageVirtualBackground {

    private let virtualBackground: RoomVirtualBackground
    public private(set) var currentMode: VirtualBackgroundMode = .none

    public init() {
        self.virtualBackground = RoomVirtualBackground()
    }

    public func configure(mode: VirtualBackgroundMode) {
        currentMode = mode
        switch mode {
        case .none:
            virtualBackground.backType = .blur
        case .blur:
            virtualBackground.backType = .blur
        case .image(let image):
            let ciImage: CIImage? = {
                guard let ui = image, let cg = ui.cgImage else { return nil }
                return CIImage(cgImage: cg)
            }()
            virtualBackground.backType = .mask(ciImage)
        }
    }

    /// 合成一帧。`nil` 表示当前没有启用的形态（`.none`），调用方应原样使用输入帧。
    public func process(buffer: CVPixelBuffer, completion: @escaping (CVPixelBuffer?) -> Void) {
        guard currentMode != .none else {
            completion(nil)
            return
        }
        virtualBackground.setForegroundMask(from: buffer) { processed in
            completion(processed)
        }
    }

    public func cleanup() {
        virtualBackground.clear()
    }
}

/// buffer 链路的虚拟背景实例，进程内一份。
///
/// 与 `GLBeautyPipeline.setVirtualBackground` 对称：形态由 UI 推入，预览与导出读同一份，
/// 因而天然同步。改造前这份实例要作为参数从编辑器一路传进导出泵（`export(virtualBackground:)`
/// → `runPump` → `ExportFrameProcessor.init`），就是因为没有这样一个共同的落脚点。
///
/// 懒构造：`.none` 不创建实例。Vision 请求与 `CIContext` 不该为一条可能整个进程都没跑过的
/// 链路常驻——纹理链路下它确实一次都不会跑。
public enum LegacyVirtualBackground {

    private static let lock = NSLock()
    private static var instance: LegacyCoreImageVirtualBackground?

    /// 已存在的实例；没有就是没有，不触发构造。
    public static var existing: LegacyCoreImageVirtualBackground? {
        lock.lock()
        defer { lock.unlock() }
        return instance
    }

    /// 推入形态。重复推同一形态不会重置内部缓存——`backType` 的 `didSet` 会 `clear()`，
    /// 而 UI 重建面板时会重复 set 同一张图。
    public static func configure(mode: VirtualBackgroundMode) {
        lock.lock()
        defer { lock.unlock() }

        guard mode != .none else {
            instance?.configure(mode: .none)
            instance?.cleanup()
            return
        }
        let target = instance ?? LegacyCoreImageVirtualBackground()
        instance = target
        guard target.currentMode != mode else { return }
        target.configure(mode: mode)
    }

    public static func release() {
        lock.lock()
        defer { lock.unlock() }
        instance?.cleanup()
        instance = nil
    }
}
