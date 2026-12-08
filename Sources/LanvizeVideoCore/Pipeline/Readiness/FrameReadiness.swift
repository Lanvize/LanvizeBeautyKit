import Foundation
import Metal

/// 帧内容何时可被安全读取。
///
/// 这是一个不透明令牌：消费者只表达「我要等这帧就绪」，不关心生产它的后端是 Metal 还是 GL。
/// 迁移期两个后端给出的保证强度不同，差异被封在各自的令牌实现里。
public enum FrameReadiness {
    /// 内容已在 CPU 侧写入完成，或本就无需等待（如相机直出帧）。等待是零成本空操作。
    case ready
    /// 由 Metal 命令缓冲产出，可在 GPU 侧表达依赖，无需 CPU 参与。
    case metalEvent(MetalReadinessToken)
    /// 由 GL 后端产出。GL 与 Metal 之间无法表达 GPU 侧依赖，等待必然退化为 CPU 阻塞。
    case glFlushed(GLReadinessToken)

    /// 在命令缓冲中登记对本帧的依赖。
    ///
    /// - Note: `.metalEvent` 走 GPU 侧等待，不阻塞 CPU。`.glFlushed` 无法做到这一点，
    ///   会阻塞当前线程并记录一次降级。
    @inline(__always)
    public func encodeWait(into commandBuffer: MTLCommandBuffer) {
        switch self {
        case .ready:
            return
        case .metalEvent(let token):
            commandBuffer.encodeWaitForEvent(token.event, value: token.value)
        case .glFlushed(let token):
            token.blockUntilFlushed()
        }
    }

    /// 阻塞当前线程直至帧就绪。仅用于必须 CPU 读像素的场合。
    @inline(__always)
    @discardableResult
    public func waitCPU(timeout: TimeInterval = 1.0) -> Bool {
        switch self {
        case .ready:
            return true
        case .metalEvent(let token):
            return token.waitCPU(timeout: timeout)
        case .glFlushed(let token):
            return token.blockUntilFlushed(timeout: timeout)
        }
    }

    /// 是否无需任何等待。用于断言热路径没有引入同步开销。
    public var isImmediate: Bool {
        if case .ready = self { return true }
        return false
    }
}

/// Metal 后端的就绪令牌。
///
/// 同时持有 `MTLEvent` 与一个完成闩锁，因为二者覆盖的场景不同：`MTLEvent` 只能被 GPU 等待
/// （CPU 侧 wait 是 `MTLSharedEvent` 才有的能力，而跨进程共享是我们不需要的开销），
/// 而偶发的 CPU 读像素需要一个 CPU 可等的信号。闩锁由生产者命令缓冲的完成回调触发。
public final class MetalReadinessToken {
    let event: MTLEvent
    let value: UInt64
    private let latch = CompletionLatch()

    /// 在生产者命令缓冲上登记信号与完成回调。
    ///
    /// - Important: 须在 `commit()` 之前、且当前没有活跃编码器时调用。
    public init(event: MTLEvent, value: UInt64, producer commandBuffer: MTLCommandBuffer) {
        self.event = event
        self.value = value
        commandBuffer.encodeSignalEvent(event, value: value)
        let latch = self.latch
        commandBuffer.addCompletedHandler { _ in latch.signal() }
    }

    @discardableResult
    func waitCPU(timeout: TimeInterval) -> Bool {
        latch.wait(timeout: timeout)
    }
}

/// GL 后端的就绪令牌。
///
/// GL 与 Metal 共享同一块 IOSurface 时，两套驱动之间没有自动的执行顺序保证，
/// 也没有可跨 API 表达的 GPU 侧同步原语。因此 GL 产出的帧只能靠 CPU 屏障来保证可见性。
/// 这是迁移期的既有成本，不是设计选择——所以每次等待都会计入降级统计，
/// 用来量化「还剩多少帧走在 GL 路径上」。
public final class GLReadinessToken {
    private let latch = CompletionLatch()

    public init() {}

    /// 由 GL 工作线程在 `glFlush`/`glFinish` 返回后调用。
    public func markFlushed() {
        latch.signal()
    }

    /// 每次调用都计入统计，即便实际等待时长为零。
    ///
    /// 计数回答「还有多少帧走在 GL 路径上」，累计时长回答「为此损失了多少」。
    /// 只在真的阻塞了才记录，会让迁移进度失去度量。
    @discardableResult
    func blockUntilFlushed(timeout: TimeInterval = 1.0) -> Bool {
        let start = CFAbsoluteTimeGetCurrent()
        let completed = latch.wait(timeout: timeout)
        PipelineDiagnostics.shared.recordGLReadinessStall(
            seconds: CFAbsoluteTimeGetCurrent() - start
        )
        return completed
    }
}
