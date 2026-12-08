import CoreVideo
import Foundation
import QuartzCore
import gpupixel

/// 改造前的 GL 美颜出口：让 SDK 把结果**回读**成 NV12，从 `handleBuffer` 交回。
///
/// 与 `GLBeautyProcessor` 是同一条 GL 链的两个出口，差别只在这一段：
///
/// ```
///   GLBeautyProcessor    滤镜链渲进 SDK 环形池 → handleBuffer 交回 → 拷进调用方的 BGRA 帧
///
///   LegacyBufferBeauty   同一条回读 → handleBuffer 交回 NV12，调用方自己持有
/// ```
///
/// 保留它只为取改造前的基线数字。它不是回退路径，别拿它当降级方案用。
///
/// ## 交回的缓冲有持有窗口
///
/// 那块 NV12 来自 SDK 内部深度 3 的环形池，按帧轮转。`run` 返回的引用只保住内存不被释放，
/// **挡不住 SDK 在第 3 帧后往同一块里重新渲染**。调用方要么在本帧内消费完，要么自己拷一份。
/// 这条约束正是纹理链路改用「调用方提供输出帧」要消除的东西——测量时它也是被测对象的一部分。
public final class LegacyBufferBeauty {

    public static let shared = LegacyBufferBeauty()

    /// 串行化整个「设槽 → process → 取结果」。GL 上下文只有一个，并发调用不会更快，
    /// 只会让「哪一帧的结果落进了 `pendingOutput`」不再可推断。
    private let lock = NSLock()
    /// 回调在 gpupixel 的工作队列上 fire，`run` 在调用方线程上读。时序上不会真的并发
    /// （`process` 同步阻塞到回调之后才返回），但无锁读仍是数据竞争。
    private let outputLock = NSLock()
    private var pendingOutput: CVPixelBuffer?

    private init() {}

    private var handle: FiterHandle { FilterEngine.engine.filterHandle }

    /// 同步跑一遍 GL 链，取回 SDK 回读出的 NV12 缓冲。
    ///
    /// - Parameter mediaTime: 驱动动图贴纸的媒体时刻，秒。离线导出传真实 PTS，
    ///   实时预览传 `nil`（引擎改用墙钟）。
    /// - Returns: `nil` 表示这一帧没能产出——授权未过，或 App 在后台
    ///   （`SyncRunWithContext` 在后台直接返回且不回调）。调用方应回退到输入帧继续出画。
    public func run(on buffer: CVPixelBuffer, mediaTime: Double? = nil) -> CVPixelBuffer? {
        // 在取锁之前：链路刚被切过来时要先释放纹理链路的处理器（它占着零拷贝那个槽，
        // 不摘掉 `handleBuffer` 就永远不回调），而那要拿处理链的锁。
        VideoPipeline.reconcileIfNeeded()

        // 与纹理链路同口径：起点在 reconcile 之后，终点在解锁之后（defer 后进先出）。
        // 两条链的这个数才可以直接对比——前提是虚拟背景关着，见 `PerformanceReading`。
        let startedAt = CACurrentMediaTime()
        defer {
            PerformanceSampler.shared.recordChainDuration(
                milliseconds: (CACurrentMediaTime() - startedAt) * 1000)
        }

        lock.lock()
        defer { lock.unlock() }

        bind()

        outputLock.lock()
        pendingOutput = nil
        outputLock.unlock()

        if let mediaTime {
            handle.process(buffer: buffer, rotaion: .rotation0, mediaTime: mediaTime)
        } else {
            handle.process(buffer: buffer, rotaion: .rotation0)
        }

        outputLock.lock()
        let produced = pendingOutput
        pendingOutput = nil
        outputLock.unlock()
        return produced
    }

    /// 摘掉回调，把槽位还给纹理链路。
    public func unbind() {
        lock.lock()
        defer { lock.unlock() }
        handle.handleBuffer = nil
        outputLock.lock()
        pendingOutput = nil
        outputLock.unlock()
    }

    /// 每帧无条件重绑，而不是记一个「已绑定」标志。
    ///
    /// `handleBuffer` 是进程内唯一的槽，宿主的任何一处代码都能随手覆盖它
    /// （「宿主自行处理帧」本就是 SDK 支持的集成方式之一）。而闭包不可比较，
    /// 标志位没有办法察觉自己已经过期：槽一旦被换走，`pendingOutput` 就永远是 nil，
    /// `run` 每帧返回 nil，表现为美颜静默失效且只有重启进程才恢复。
    ///
    /// 代价是一次闭包赋值，相对于紧随其后的整趟 GL 渲染可以忽略。
    private func bind() {
        handle.handleBuffer = sink
    }

    /// 只建一次，`bind` 每帧复用同一个引用——重绑因而不含堆分配。
    private lazy var sink: ((CVPixelBuffer, FilterVideoRotation)) -> Void = { [weak self] payload in
        guard let self else { return }
        // 必须在这里持有：gpupixel 在回调返回后立刻 CVPixelBufferRelease，
        // 存进 Swift 属性会 CF-retain，出了回调仍然有效。
        self.outputLock.lock()
        self.pendingOutput = payload.0
        self.outputLock.unlock()
    }
}
