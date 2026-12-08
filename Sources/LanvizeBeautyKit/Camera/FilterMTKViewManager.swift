import UIKit
import LanvizeVideoCore

/// 共享预览视图的单例。SwiftUI 的 `updateUIView` 会反复走 representable，
/// 每次新建视图会丢掉正在显示的帧、重编译预览管线；复用把这两件事都消掉。
final class FilterMTKViewManager {

    static let shared = FilterMTKViewManager()

    private(set) var currentView: MetalPreviewView?
    private let viewLock = NSLock()

    private init() {}

    /// 已有则复用，没有则新建。线程安全。
    ///
    /// 新建时立刻注入 `GPUContext`，让两条预览渲染管线（BGRA / NV12）在进页时
    /// 就编译完，而不是卡在第一帧相机回调上。
    func getOrReuseView() -> MetalPreviewView {
        viewLock.lock()
        defer { viewLock.unlock() }

        if let existingView = currentView {
            return existingView
        }

        let view: MetalPreviewView
        if let context = try? GPUContext() {
            view = MetalPreviewView(context: context)
        } else {
            view = MetalPreviewView()
        }
        currentView = view
        return view
    }

    func forceCleanup() {
        viewLock.lock()
        defer { viewLock.unlock() }
        currentView?.forceCleanup()
    }

    func releaseView() {
        viewLock.lock()
        defer { viewLock.unlock() }
        currentView?.cleanup()
        currentView = nil
    }
}
