import Foundation

/// 逐帧处理走哪条链路。
///
/// 两条链路的差别不在效果参数，而在**像素怎么流动**：
///
/// ```
///   .texture   相机帧 ──纹理──► 美颜 ──回读──► 拷进调用方帧 ──► Metal 虚拟背景 ──► 出口
///
///   .buffer    相机帧 ──────► 美颜 ──SDK 内 CPU 回读──► NV12 ──► CoreImage 虚拟背景 ──► 出口
///                              每帧两趟全帧 CPU 转换 + CoreImage 合成
/// ```
///
/// `.buffer` 是改造前的实现，保留它只为一件事：在同一台设备、同一段素材上取到可对比的
/// 性能数字与像素输出。它带着改造前的两个已知缺陷（虚拟背景输出缓冲不可绑 Metal 纹理、
/// 处理不可用时重发上一帧导致对端定格），**那是它本来的样子，不是回退开关**——
/// 不要用它判断新链路的冻结问题，也不要带着它发版。
public enum VideoPipelineMode: String, Sendable {
    /// 纹理链路（改造后，默认）。
    case texture
    /// Buffer 链路（改造前的实现，仅供对比测量）。
    case buffer
}

/// 链路开关。进程级，两个宿主（美颜编辑器、音视频）共用。
///
/// ## 为什么切换要摘绑定
///
/// 两条链路都要占用 gpupixel 的同一个输出回调槽 `FiterHandle.handleBuffer`。
/// 两个同时挂着，「这一帧的输出会进哪个闭包」就不再能从代码读出。
/// 所以切换不只是改一个布尔值，还要**把即将失效的那一侧摘干净**。
///
/// ## 生效时机
///
/// `setMode` 只改状态，摘绑定与释放 GPU 资源推迟到下一帧、在处理队列上做
/// （`reconcileIfNeeded`）。切换因而不占主线程，代价是重建落在切换后的第一帧上，
/// 那一帧会偏慢——预览停着时切就完全看不出来。
public enum VideoPipeline {

    private static let storageKey = "com.lanvize.video.pipelineMode"
    private static let lock = NSLock()
    /// 只保护「已生效的链路」这一个字段，与 `lock` 分开：`reconcileIfNeeded` 判定完就放锁，
    /// 之后的摘绑定在锁外做，故不会与处理链的锁形成环。
    private static let reconcileLock = NSLock()
    /// 绑定当前已按哪条链路摆好。`nil` 表示还没摆过（进程首帧）。
    private static var appliedMode: VideoPipelineMode?
    private static var cached: VideoPipelineMode = {
        guard let raw = UserDefaults.standard.string(forKey: storageKey),
              let mode = VideoPipelineMode(rawValue: raw) else {
            return .texture
        }
        return mode
    }()

    /// 当前链路。在逐帧热路径上被读，故走内存缓存而不是每帧问 `UserDefaults`。
    public static var mode: VideoPipelineMode {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    /// 切换链路并持久化。**只改状态，不碰 GPU**，因此可在主线程上随手调用。
    ///
    /// 摘绑定推迟到下一帧真正走处理链时（`reconcileIfNeeded`）。放在这里做过，症状是
    /// 开关按下去半天不动，两个成因叠加：
    ///
    /// - `GLBeautyPipeline.teardown()` 要拿处理链的锁，而 `run` 持有它**整帧**
    ///   （含同步阻塞的 GL 渲染与 `waitUntilCompleted`），于是最少要等一帧；
    /// - 释放 `GLBeautyProcessor` 会清掉 `handleBuffer`，并可能触到 gpupixel 的懒创建，
    ///   把整条滤镜链的构造（`warmup()` 特意后台做的那份）拖到主线程。
    public static func setMode(_ newMode: VideoPipelineMode) {
        lock.lock()
        let changed = cached != newMode
        cached = newMode
        lock.unlock()

        guard changed else { return }
        UserDefaults.standard.set(newMode.rawValue, forKey: storageKey)
    }

    /// 让 gpupixel 的回调绑定与当前链路一致。由两条链路各自的入口在**处理队列上**调用。
    ///
    /// 必须在调用方取自己的锁**之前**调：本方法会去拿另一条链路的锁，
    /// 嵌在自己的锁里面就是一个跨两把锁的反序等待。稳态下开销是一次加锁加一次比较。
    static func reconcileIfNeeded() {
        let target = mode

        reconcileLock.lock()
        guard appliedMode != target else {
            reconcileLock.unlock()
            return
        }
        appliedMode = target
        reconcileLock.unlock()

        switch target {
        case .buffer:
            // teardown 释放 `GLBeautyProcessor`，其 deinit 清空 `handleBuffer`。
            // 那正是 buffer 链路要用的槽，但不必在这里补绑——`LegacyBufferBeauty.run` 每帧重绑。
            GLBeautyPipeline.shared.teardown()
        case .texture:
            LegacyBufferBeauty.shared.unbind()
        }
    }
}
