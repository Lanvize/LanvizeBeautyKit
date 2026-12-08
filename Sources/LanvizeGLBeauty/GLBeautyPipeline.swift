import CoreGraphics
import CoreVideo
import Foundation
import LanvizeVideoCore
import Metal
import MetalKit
import QuartzCore
import UIKit
import gpupixel

/// 虚拟背景的背景形态。
///
/// 与内核 `VirtualBackgroundFeature.Background` 的区别是这里收 `CGImage` 而非
/// `MTLTexture`：宿主拿到的是相册/资源里的图，纹理上传该由持有 device 的一方做。
public enum VirtualBackgroundStyle {
    /// 背景 = 模糊后的原帧。
    case blur
    /// 背景 = 指定图，按 aspect-fill 采样。
    case image(CGImage)
}

public enum GLBeautyPipelineError: Error, CustomStringConvertible {
    case readinessEventUnavailable

    public var description: String {
        switch self {
        case .readinessEventUnavailable:
            return """
            无法创建 MTLEvent，异步交付所需的就绪信号不可用。\
            这只在 device 已失效时发生（App 被抢占 GPU、或 device 被销毁），\
            调用方应回退到输入帧继续出画。
            """
        }
    }
}

/// 逐帧 GPU 处理链在 Kit 侧的唯一持有者：美颜 → 虚拟背景 → 出口格式适配。
///
/// ## 为什么是共享单例
///
/// `GLBeautyProcessor` 占用 gpupixel 全局唯一的输出回调槽，进程内只能存在一个实例
/// （第二个构造会抛 `callbackSlotAlreadyBound`）。预览与导出因而必须借用同一份，
/// 而不是各建一个。把这条约束收在这里，调用方就不必各自处理「谁先构造」的时序。
///
/// 预览与导出在时间上互斥（导出期间 `LBMediaController.isExportPaused` 让预览整条早退），
/// 所以共用一份不会互相抢帧。
///
/// > 类名里的 "GLBeauty" 指的是**造成这条单例约束的那一环**，而不是它能做的全部事情。
/// > GL 美颜是链上唯一带进程级全局状态的阶段；虚拟背景与格式转换都是纯 Metal、
/// > 本可以多实例，是被前者拖成单例的。等美颜迁到 Metal，这个类就该拆开。
///
/// ## 它做的事
///
/// 按需串起三个阶段，全部编进**同一个命令缓冲**，只提交一次：
///
/// ```
///   输入（BGRA / NV12 / I420）
///     └─ 非 BGRA 时先归一化（InputNormalizer，GPU）
///        └─ 美颜（GL，直接渲染进本类帧池的帧）
///           └─ 虚拟背景（Metal compute 合成）
///              └─ 出口格式适配（按 Sink 声明，如 BGRA→NV12）
/// ```
///
/// NV12 输入 + 美颜 + 关键点由调用方供时走**直入**：跳过归一化，Y/UV 直接绑成 GL 纹理
/// 交给 SDK 的双平面 shader。这样每帧跨 Metal↔GL 边界的次数从 2 次降到 1 次，
/// 而那两次跨界中间那一次只能靠 CPU 阻塞排序（iOS 没有 GL↔Metal fence）。
/// 判据是 HUD 上的 `xapi` 行：走直入时它应当消失。
///
/// 每一级都可跳过。输出帧一律来自本类的 `FramePool`，回收时机是纯 ARC——消费者
/// （预览层、编码器）想持有多久都可以，不受 SDK 内部环形池「持有不得超过 2 帧」的约束。
///
/// ## 线程
///
/// `run` 全程持锁：`FiterHandle.process` 同步阻塞直到 GL 渲染完成，而 GL 上下文本就
/// 只有一个，并发调用不会更快，只会让「哪一帧渲染进了哪块缓冲」不再可推断。
/// 调用方须在自己的工作队列上调用，不要在主线程——单帧重贴纸的渲染会冻住 UI。
public final class GLBeautyPipeline {

    /// 产物何时算交付。
    public enum Delivery {
        /// 返回前阻塞至 GPU 写完。调用方拿到帧即可直接读像素。
        ///
        /// 离线导出用这个：它是逐帧同步驱动的批处理，单帧在飞、保序天然成立，
        /// 阻塞不损失任何并行度，换来的是调用点不必理解 readiness。
        case blocking
        /// 立即返回，就绪信号挂在 `VideoFrame.readiness` 上。
        ///
        /// **调用方必须在读像素之前等它**：Metal 侧消费者用 `encodeWait(into:)`
        /// 在 GPU 上等（零 CPU 开销），交给第三方编码器这类无法表达依赖的消费者
        /// 则用 `waitCPU()`。不等就是读一块正在被写的 IOSurface，症状是横向撕裂。
        ///
        /// 换来的是那次等待挪到了 `run` 的锁**之外**：本帧的格式转换可以与下一帧的
        /// GL 美颜重叠，而不是像此前那样整条链严格串行。
        case deferred
    }

    public static let shared = GLBeautyPipeline()

    private let lock = NSLock()
    private var context: GPUContext?
    private var processor: GLBeautyProcessor?
    /// 尺寸相关的资源按尺寸缓存，而不是「单槽 + 尺寸比对，不符就重建」。
    ///
    /// 促成这件事的是预览的运动自适应分辨率：静止走全分辨率、运动把长边压到 1280，
    /// 于是每次用户拿起或放下手机都会换一次尺寸。单槽意味着每次切换都重建帧池，
    /// 而 `FramePool.init` 会 `prewarm` 出整池 IOSurface——1080p 下是同步分配 6 块、
    /// 约 50 MB。那正是 `prewarm` 存在要避免的冷启动抖动，单槽只是把它挪到了运动切换那一刻。
    ///
    /// 容量取 2 而非更大：值得缓存的是**在两个尺寸之间来回切**（静止/运动就是这个形状）。
    /// 单调变化（如 WebRTC 降级 720→540→360）永远不会切回来，缓存再大也只是攥着死内存。
    private var pools = BoundedCache<FrameSize, FramePool>(capacity: sizeCacheCapacity)
    private var normalizers = BoundedCache<FrameSize, InputNormalizer>(capacity: sizeCacheCapacity)
    private var adapters = BoundedCache<AdapterKey, SinkFormatAdapter>(capacity: sizeCacheCapacity)
    private var virtualBackgroundFeature: VirtualBackgroundFeature?
    private var virtualBackgroundStyle: VirtualBackgroundStyle?
    private var backgroundImage: CGImage?
    private var backgroundTexture: MTLTexture?
    /// 已报告过的错误描述。同一种失败每帧都会复现，不去重会淹掉日志。
    private var reportedFailures = Set<String>()
    /// 距上次发布帧池占用的帧数。见 `publishFramePoolFootprintIfDue`。
    ///
    /// 从 0 起而不是从「间隔值」或 `Int.max` 起：后两者是为了让第一帧就发布一次，
    /// 但那个立即发布拿不到任何东西——发布点在 `resolvePool` 之前，首帧时池还是空的。
    /// 而 `Int.max` 更是直接的缺陷：下一句 `+= 1` 会算术溢出，Swift 在 Release 下
    /// 同样陷阱，表现为纹理链路第一帧必崩。
    private var framesSinceFootprintReport = 0
    /// `.deferred` 交付的信号事件与其单调递增的值。见 `resolveReadinessEvent`。
    private var readinessEvent: MTLEvent?
    private var readinessValue: UInt64 = 0
    private init() {
        // 在此之前，`teardown()` 全工程只有一个调用方——切到 buffer 链路。也就是说
        // 内存告警来了没有任何人放掉这几十兆帧池，只能等 Jetsam。
        //
        // 响应方式是**收缩而非拆链**：告警时链路多半正在出画，拆掉 GL 上下文与
        // `GLBeautyProcessor` 会让用户看见一段黑帧，而告警本身并不保证接下来一定被杀。
        // 收缩只放掉多余尺寸那几份（720p 一整套约 37MB、1080p 约 85MB），
        // 当前尺寸原样留着，画面不受影响。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            // 派到后台：`shrinkUnderMemoryPressure` 要拿 `lock`，而 `run` 整帧持有它。
            // 通知在主线程投递，就地拿锁等于让一次内存告警卡住 UI 一帧。
            DispatchQueue.global(qos: .utility).async {
                self?.shrinkUnderMemoryPressure()
            }
        }
    }

    /// 内存告警时放掉非当前尺寸的缓存，并让各池归还超出初始池深的缓冲。
    ///
    /// 与 `teardown()` 的分工：这里保住出画能力，`teardown()` 用于确实不再需要这条链
    /// （切到 buffer 链路）。两者都不去动 `GLBeautyProcessor`——它占着 gpupixel 的
    /// 全局回调槽，重建有进程级副作用，不该由一次告警触发。
    public func shrinkUnderMemoryPressure() {
        lock.lock()
        defer { lock.unlock() }

        pools.shrinkToMostRecent()
        normalizers.shrinkToMostRecent()
        adapters.shrinkToMostRecent()

        // 留下的那份也可能因为扩容长过了初始池深。`CVPixelBufferPoolFlush` 只回收空闲的，
        // 在用的帧不受影响。
        for pool in pools.values {
            pool.flushExcessBuffers()
        }

        // 立刻重发一次：份数刚变过，等下一个 30 帧周期会让 HUD 在告警后仍显示旧值，
        // 而告警前后的对比正是这个数最有用的时刻。
        publishFramePoolFootprint()
    }

    // MARK: - 虚拟背景配置

    /// 设置虚拟背景形态。传 `nil` 关闭。
    ///
    /// 与 `run(virtualBackground:)` 分开：形态由 UI 驱动、极少变化，而开关是逐帧的。
    /// 把图片上传绑在形态变更上，逐帧路径上就不会出现纹理上传。
    ///
    /// 关闭时**不**销毁 `VirtualBackgroundFeature`，只重置它：用户在开关之间来回切是常态，
    /// 每次都重建 compute pipeline 会在切换瞬间掉帧。
    public func setVirtualBackground(_ style: VirtualBackgroundStyle?) {
        lock.lock()
        defer { lock.unlock() }

        virtualBackgroundStyle = style
        switch style {
        case .image(let image):
            // 同一张图重复设置（UI 重建面板时会发生）不重传纹理。
            if backgroundImage !== image {
                backgroundImage = image
                backgroundTexture = nil
            }
        case .blur, .none:
            backgroundImage = nil
            backgroundTexture = nil
        }
        if style == nil {
            virtualBackgroundFeature?.reset()
        }
    }

    /// 跑一趟处理链。
    ///
    /// - Parameter beauty: 是否跑 GL 美颜。为 `false` 时**不会构造** `GLBeautyProcessor`，
    ///   因而也不会翻转 gpupixel 的进程级零拷贝开关——纯虚拟背景场景不该有这个副作用。
    /// - Parameter virtualBackground: 本帧是否合成虚拟背景。形态由 `setVirtualBackground`
    ///   给定；未设置形态时本参数被忽略（不会凭空模糊）。
    /// - Parameter mediaTime: 驱动时间相关特效的媒体时刻，秒。离线导出传真实 PTS，
    ///   实时预览传 `nil`（引擎改用墙钟）。
    /// - Parameter requirement: 消费方要求的出口格式。`nil` 或已是 BGRA 时不发生转换。
    ///   要 NV12（如喂 VideoToolbox / WebRTC）时，转换由一次 GPU dispatch 完成。
    /// - Returns: 输出帧。`nil` 表示这一帧没能产出——授权未过、App 在后台
    ///   （gpupixel 的 `SyncRunWithContext` 在后台直接返回且不回调）、帧池触顶背压，
    ///   或 GPU 资源构建失败。调用方应回退到输入帧继续出画，**不要停在这里**，
    ///   停下来就是画面冻结。
    /// - Parameter delivery: 产物何时算交付。默认阻塞——让调用方**显式**选择异步，
    ///   而不是让既有调用点在某次改动后悄悄开始读未写完的内存。
    public func run(on buffer: CVPixelBuffer,
                    metadata: VideoFrameMetadata,
                    beauty: Bool = true,
                    virtualBackground: Bool = false,
                    mediaTime: Double? = nil,
                    deliveringAs requirement: SinkRequirement? = nil,
                    delivery: Delivery = .blocking) -> VideoFrame? {
        // 在取锁之前：链路刚被切过来时要先把 buffer 链路的回调摘掉，而那要拿它的锁。
        VideoPipeline.reconcileIfNeeded()

        // 计时起点在 reconcile 之后：切链路那一次的资源重建不属于链路的稳态成本，
        // 算进去只会在 HUD 上留一个与两条链优劣无关的尖峰。defer 先注册后执行，
        // 故本块在解锁之后才跑，覆盖包括锁等待在内的全程。
        let startedAt = CACurrentMediaTime()
        defer {
            PerformanceSampler.shared.recordChainDuration(
                milliseconds: (CACurrentMediaTime() - startedAt) * 1000)
        }

        lock.lock()
        defer { lock.unlock() }

        // 放在锁内、借用已经持有的这把锁。若让 HUD 自己来取这个数，它就得在主线程上
        // 等一次完整的 `run`（约 7ms，1080p 更久）——一个观测叠加层不该能卡住 UI。
        runPeriodicMaintenance(at: startedAt)

        do {
            let size = FrameSize(width: CVPixelBufferGetWidth(buffer),
                                 height: CVPixelBufferGetHeight(buffer))
            let context = try resolveContext()
            let pool = try resolvePool(context: context, size: size, at: startedAt)

            var commandBuffer = try context.makeCommandBuffer()
            var current = try context.makeFrame(pixelBuffer: buffer, metadata: metadata)
            // 每一级的产物都是下一级的输入，必须活到命令缓冲执行完毕。只留 `current`
            // 会让上一级的帧在重新赋值时归还帧池，而 GPU 还在读它——下一次 acquire
            // 就可能拿到同一块，表现为自己覆盖自己的输入。
            var intermediates: [VideoFrame] = []

            // ① 入口归一化。已是 BGRA 时 `normalize` 原样返回入参，不分配也不碰 GPU。
            // GL 美颜只收 BGRA。NV12 / I420 先转过来。
            if current.format != .bgra {
                let normalizer = resolveNormalizer(context: context, size: size, at: startedAt)
                guard let normalized = try normalizer.normalize(current, into: commandBuffer) else {
                    return nil
                }
                intermediates.append(current)
                current = normalized
                if beauty {
                    // 归一化在 Metal 上，美颜在 GL 上。iOS 上这两套驱动之间没有可表达的
                    // GPU 侧依赖，同一块 IOSurface 必须先等 Metal 写完，GL 才能读。
                    guard waitForGLVisibility(of: commandBuffer) else { return nil }
                    commandBuffer = try context.makeCommandBuffer()
                }
            }

            // ② 美颜。SDK 同步自检，结果回读后拷进 `output`。
            if beauty {
                let processor = try resolveProcessor(context: context)
                // 触顶即丢帧，是预期内的稳态背压，不是错误——池已自行打点。
                guard let output = try pool.acquire(metadata: metadata) else { return nil }
                try processor.encode(into: commandBuffer,
                                     input: current,
                                     output: output,
                                     mediaTime: mediaTime)
                intermediates.append(current)
                current = output
            }

            // ③ 虚拟背景。与美颜、格式转换编在同一个命令缓冲，整条链只提交一次。
            if virtualBackground, let background = try resolveBackground(context: context) {
                let feature = try resolveVirtualBackgroundFeature(context: context)
                feature.background = background
                guard let output = try pool.acquire(metadata: metadata) else { return nil }
                try feature.encode(into: commandBuffer, input: current, output: output)
                intermediates.append(current)
                current = output
            }

            // ④ 出口格式适配。格式已匹配时适配器原样返回入参。
            if let requirement {
                let adapter = resolveAdapter(context: context,
                                             requirement: requirement,
                                             size: size,
                                             at: startedAt)
                guard let adapted = try adapter.adapt(current, into: commandBuffer) else {
                    return nil
                }
                if adapted !== current {
                    intermediates.append(current)
                    current = adapted
                }
            }

            // 美颜的回读拷贝在 `encode` 里已经等完。下面这次等待只覆盖虚拟背景和出口格式。
            switch delivery {
            case .blocking:
                commandBuffer.commit()
                commandBuffer.waitUntilCompleted()
                // 到这里 GPU 已读完所有中间帧，可以放它们回池。
                return withExtendedLifetime(intermediates) { current }

            case .deferred:
                let token = MetalReadinessToken(event: try resolveReadinessEvent(context: context),
                                                value: nextReadinessValue(),
                                                producer: commandBuffer)
                current.readiness = .metalEvent(token)
                // 中间帧改由完成回调持有。少了这一句，`intermediates` 会在本函数返回时
                // 释放、帧归还池中，而 GPU 仍在读它们——下一次 acquire 就可能拿到同一块，
                // 表现为某一帧自己覆盖自己的输入。
                commandBuffer.addCompletedHandler { _ in
                    withExtendedLifetime(intermediates) {}
                }
                commandBuffer.commit()
                return current
            }
        } catch {
            report(error)
            return nil
        }
    }

    /// 释放 GPU 资源。分辨率长期不变时无需调用；内存告警或退出美颜场景时调用。
    public func teardown() {
        lock.lock()
        defer { lock.unlock() }
        processor = nil
        pools.removeAll()
        normalizers.removeAll()
        adapters.removeAll()
        virtualBackgroundFeature = nil
        backgroundTexture = nil
        context?.invalidate()
        context = nil
        // 池已经没了，必须显式归零：切到 buffer 链路走的就是这条路，而那之后不再有
        // `run` 来刷新这个数——不归零的话 HUD 会一直挂着纹理链路最后那一次的占用，
        // 看起来像是 buffer 链路也在吃这些内存。
        framesSinceFootprintReport = 0
        PerformanceSampler.shared.recordFramePoolFootprint(.zero)
    }

    // MARK: - 懒构建

    private func resolveContext() throws -> GPUContext {
        if let context { return context }
        let created = try GPUContext()
        context = created
        return created
    }

    private func resolveProcessor(context: GPUContext) throws -> GLBeautyProcessor {
        if let processor { return processor }
        let created = try GLBeautyProcessor(context: context,
                                            handle: FilterEngine.engine.filterHandle)
        processor = created
        return created
    }

    private func resolvePool(context: GPUContext,
                             size: FrameSize,
                             at now: CFTimeInterval) throws -> FramePool {
        if let pool = pools.value(forKey: size, at: now) { return pool }

        // 声明的持有帧数覆盖最坏情形：预览层一帧 + 编码器在途一帧 + 拍照留存一帧。
        let declaration = SinkFrameDeclaration(name: "gl-pipeline-output", maximumHeldFrames: 3)
        // 在途 2 级：美颜产物 + 虚拟背景产物，两者在同一次 `run` 里同时存活。
        // 恒按 2 算而不随虚拟背景开关变化——按开关变意味着每次开关都要重建池，
        // 而重建发生在用户点开关的那一刻，正是最不该掉帧的时候。代价是常驻多一帧。
        let budget = FramePoolBudget(format: .bgra,
                                     width: size.width,
                                     height: size.height,
                                     sinkDeclarations: [declaration],
                                     inFlightProcessingFrames: 2)
        let created = try FramePool(context: context,
                                    format: .bgra,
                                    width: size.width,
                                    height: size.height,
                                    budget: budget)
        pools.insert(created, forKey: size, at: now)
        return created
    }

    /// 归一化器按尺寸缓存：内部帧池是定尺寸的，换尺寸只能换一个归一化器。
    private func resolveNormalizer(context: GPUContext,
                                   size: FrameSize,
                                   at now: CFTimeInterval) -> InputNormalizer {
        if let normalizer = normalizers.value(forKey: size, at: now) { return normalizer }
        let created = InputNormalizer(context: context,
                                      width: size.width,
                                      height: size.height)
        normalizers.insert(created, forKey: size, at: now)
        return created
    }

    private func resolveVirtualBackgroundFeature(context: GPUContext) throws
        -> VirtualBackgroundFeature {
        if let virtualBackgroundFeature { return virtualBackgroundFeature }
        let created = try VirtualBackgroundFeature(
            context: context,
            provider: VisionSegmentationProvider(context: context)
        )
        virtualBackgroundFeature = created
        return created
    }

    /// 把配置的形态解析成内核要的 `Background`。未配置形态时返回 `nil`（本帧跳过合成）。
    ///
    /// 图片上传失败时**退到模糊**而非跳过合成：用户选背景图的意图里包含「不要露出我的房间」，
    /// 跳过就是把房间露出来。模糊在效果上不是用户要的，但至少守住了那个意图。
    private func resolveBackground(context: GPUContext) throws
        -> VirtualBackgroundFeature.Background? {
        switch virtualBackgroundStyle {
        case .none:
            return nil
        case .blur:
            return .blur
        case .image(let image):
            if let backgroundTexture { return .image(backgroundTexture) }
            do {
                let loader = MTKTextureLoader(device: context.device)
                let texture = try loader.newTexture(
                    cgImage: image,
                    options: [.SRGB: false, .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue)]
                )
                backgroundTexture = texture
                return .image(texture)
            } catch {
                report(error)
                return .blur
            }
        }
    }

    /// 适配器按「要求 + 尺寸」缓存。它内部自带帧池与 compute pipeline，逐帧重建会把
    /// 转换的开销从一次 dispatch 变成一次 dispatch 加一轮资源分配。
    private func resolveAdapter(context: GPUContext,
                                requirement: SinkRequirement,
                                size: FrameSize,
                                at now: CFTimeInterval) -> SinkFormatAdapter {
        let key = AdapterKey(requirement: requirement, size: size)
        if let adapter = adapters.value(forKey: key, at: now) { return adapter }
        let created = SinkFormatAdapter(context: context,
                                        requirement: requirement,
                                        width: size.width,
                                        height: size.height)
        adapters.insert(created, forKey: key, at: now)
        return created
    }

    // MARK: - 周期维护

    /// 每 30 帧（约 1 秒）跑一次：淘汰闲置缓存项，然后发布帧池占用。
    ///
    /// 逐帧做没有意义：常驻字节只在池被构造或淘汰时变，而那由分辨率切换驱动、以秒计。
    /// 唯一逐帧变的是在用帧数，而它在 HUD 上的作用是「有没有接近池深」，一秒一次够了。
    ///
    /// 淘汰放在发布之前，这样 HUD 读到的份数已经是淘汰后的——否则会稳定地多显示一份，
    /// 而那一份恰恰是想通过这个数看见的东西。
    ///
    /// - Important: 须在持有 `lock` 时调用。
    private func runPeriodicMaintenance(at now: CFTimeInterval) {
        framesSinceFootprintReport += 1
        guard framesSinceFootprintReport >= 30 else { return }
        framesSinceFootprintReport = 0

        let deadline = now - cacheEntryIdleTimeout
        pools.evictIdle(before: deadline)
        normalizers.evictIdle(before: deadline)
        adapters.evictIdle(before: deadline)

        publishFramePoolFootprint()
    }

    /// 把三类池的占用合计发给 HUD。
    ///
    /// 缺一类这个数就不能用来对账：主输出池是大头（BGRA，池深 6），归一化与出口适配
    /// 只在 QuickVO 上非零，但那正是它们值得单独可见的理由——蓝京读到不含入口池
    /// 就直接证明了入口没在转格式。三者相加的算术由
    /// `FramePoolTests.testQuickVOSceneFootprintSumsAllThreePoolKinds` 钉住。
    ///
    /// - Important: 须在持有 `lock` 时调用。
    private func publishFramePoolFootprint() {
        var total = FramePoolFootprint.zero
        for pool in pools.values {
            total = total + pool.footprint
        }
        for normalizer in normalizers.values {
            total = total + normalizer.framePoolFootprint
        }
        for adapter in adapters.values {
            total = total + adapter.framePoolFootprint
        }
        PerformanceSampler.shared.recordFramePoolFootprint(total)
    }

    // MARK: - 跨 API 可见性

    /// `.deferred` 交付用的信号事件。
    ///
    /// 用 `MTLEvent` 而非 `MTLSharedEvent`：后者的能力差别只在跨进程共享，
    /// 而我们的消费者全在进程内。CPU 侧等待由 `MetalReadinessToken` 自带的闩锁提供。
    private func resolveReadinessEvent(context: GPUContext) throws -> MTLEvent {
        if let readinessEvent { return readinessEvent }
        guard let created = context.device.makeEvent() else {
            throw GLBeautyPipelineError.readinessEventUnavailable
        }
        readinessEvent = created
        return created
    }

    /// 事件值须严格递增，否则先提交的那次 signal 会被后来的较小值判为已满足。
    /// 本函数只在持 `lock` 时调用，无需再同步。
    private func nextReadinessValue() -> UInt64 {
        readinessValue &+= 1
        return readinessValue
    }

    /// 提交命令缓冲并阻塞至其产物对 GL 可见，同时把这次停顿计入诊断。
    ///
    /// 超时按丢帧处理而不是硬等下去：一次归一化 blit 一秒没完成意味着设备已经卡死，
    /// 继续往下走只会把未写完的内存当成有效像素喂给美颜链。调用方拿到 `nil` 会回退到
    /// 输入帧，画面失去效果但不失去连续性。
    ///
    /// - Returns: 产物是否确已可见。
    private func waitForGLVisibility(of commandBuffer: MTLCommandBuffer) -> Bool {
        let token = GLReadinessToken()
        commandBuffer.addCompletedHandler { _ in token.markFlushed() }
        commandBuffer.commit()
        guard FrameReadiness.glFlushed(token).waitCPU() else {
            PipelineDiagnostics.shared.recordBackendDroppedFrame(reason: "gl-visibility-timeout")
            return false
        }
        return true
    }

    /// 同一种失败只报一次。每帧都报会把日志淹掉，而这类失败一旦发生就是持续性的。
    private func report(_ error: Error) {
        PipelineDiagnostics.shared.recordBackendDroppedFrame(reason: "gl-pipeline-error")
        let key = String(describing: error)
        guard reportedFailures.insert(key).inserted else { return }
        print("⚠️ [GLBeautyPipeline] 美颜链失败，本帧及后续同类帧将回退到原始输入：\(key)")
    }
}

// MARK: - 尺寸相关资源的缓存

/// 尺寸缓存容量。见 `pools` 的说明：值得缓存的是两个尺寸之间的来回切换。
private let sizeCacheCapacity = 2

private struct FrameSize: Hashable {
    let width: Int
    let height: Int
}

private struct AdapterKey: Hashable {
    let requirement: SinkRequirement
    let size: FrameSize
}

/// 缓存项闲置多久后淘汰。
///
/// 容量为 2 的 LRU 分不出两种访问形态，而它们对「留着第二份」的答案相反：
///
/// ```
/// 振荡  静止 ⇄ 运动，两个尺寸真的来回切
///       → 该留。重建一次是 6 块 IOSurface 的同步分配，1080p 下约 48MB
///
/// 迁移  音视频场景 → 美颜场景，旧尺寸不会再回来
///       → 该扔。攥着的是另一个场景的死内存，720p 一整套约 37MB、1080p 约 85MB
/// ```
///
/// 区分它们的只有时间：振荡的两个尺寸持续都在用，迁移走掉的那个从此没人碰。
/// 30 秒取自两侧的代价不对称——振荡侧误淘汰的代价是一次可见的重建卡顿，
/// 迁移侧不淘汰的代价是长期多占几十兆并抬高 Jetsam 概率。手持设备的微动会让
/// 运动自适应在秒级来回切，30 秒内两份都会被摸到，因此振荡侧几乎不会误伤。
private let cacheEntryIdleTimeout: CFTimeInterval = 30

// `BoundedCache` 在 `LanvizeVideoCore/Support` 里。它是纯数据结构，放在本模块就只能上真机
// 才跑得到——而 LRU + 闲置淘汰 + 收缩这三段逻辑恰恰是最该用单测钉住的那类。
