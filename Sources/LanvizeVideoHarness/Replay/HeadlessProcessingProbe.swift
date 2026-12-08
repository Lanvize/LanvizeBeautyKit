import CoreMedia
import CoreVideo
import Foundation
import LanvizeVideoCore
import Metal

/// 「仅处理、不渲染」的验证探针。
///
/// ## 为什么要硬阻塞主线程
///
/// 「不依赖主线程」这件事很难证伪，因为大多数测试环境的主线程 run loop 是在转的：
/// XCTest 等 expectation 时会泵 run loop，于是处理器内部任何 `DispatchQueue.main.async`
/// 都会被照常服务，测试通过，依赖却没被发现。
///
/// 所以这里在主线程上用信号量**硬阻塞**（`DispatchSemaphore.wait` 不泵 run loop）。
/// 处理器若需要主线程才能推进，这里就是超时——依赖变成了可观测的失败。
///
/// ## 「无视图、无窗口」
///
/// 由环境结构性保证而非断言：本探针不 import UIKit、不创建任何视图或窗口，
/// 而 SwiftPM 测试 bundle 也没有 UI 宿主。若处理器需要视图层级或窗口才能出帧，
/// 它在这里根本拿不到。
///
/// ## 用途
///
/// 在 CI 上以 Metal 处理器跑（守住契约层不回归）；在真机宿主里以 GL 后端跑
/// （那是 gpupixel 的主线程与上下文依赖真正会暴露的地方——它无法为模拟器构建）。
public struct HeadlessProcessingProbe {

    public struct Report {
        /// 处理实际发生在哪个线程的描述，用于确认不是主线程。
        public let processedOffMainThread: Bool
        /// 主线程硬阻塞期间是否完成了全部帧。
        public let completedWhileMainThreadBlocked: Bool
        public let framesProcessed: Int
        public let commandBufferFidelity: CommandBufferFidelity
        /// 处理过程中抛出的错误（若有）。
        public let failure: Error?

        /// 全部通过的判据。
        public var passed: Bool {
            processedOffMainThread
                && completedWhileMainThreadBlocked
                && failure == nil
                && framesProcessed > 0
        }
    }

    public enum ProbeError: Error, CustomStringConvertible {
        case mustBeInvokedFromMainThread
        case timedOutWithMainThreadBlocked(seconds: TimeInterval, framesCompleted: Int)

        public var description: String {
            switch self {
            case .mustBeInvokedFromMainThread:
                return """
                探针须从主线程调用。它的核心手段是把主线程阻塞住，\
                在别的线程上调用则什么也没验证到。
                """
            case .timedOutWithMainThreadBlocked(let seconds, let framesCompleted):
                return """
                主线程阻塞 \(seconds) 秒内未完成处理（已完成 \(framesCompleted) 帧）。\
                这说明处理器需要主线程才能推进——「仅处理不渲染」不成立。\
                已知成因：内部有 DispatchQueue.main 跳转，或依赖只在主 run loop 上派发的回调。
                """
            }
        }
    }

    public var timeout: TimeInterval

    public init(timeout: TimeInterval = 10) {
        self.timeout = timeout
    }

    /// 在主线程被硬阻塞的条件下，用 `processor` 处理 `frameCount` 帧。
    ///
    /// - Important: 必须从主线程调用。
    public func run(context: GPUContext,
                    processor: FrameProcessor,
                    source: FrameSequenceSource,
                    frameCount: Int,
                    width: Int,
                    height: Int,
                    colorSpace: VideoColorSpace = .init(matrix: .bt601)) throws -> Report {
        guard Thread.isMainThread else {
            throw ProbeError.mustBeInvokedFromMainThread
        }

        let budget = FramePoolBudget(
            format: .bgra, width: width, height: height,
            sinkDeclarations: [SinkFrameDeclaration(name: "headless-probe",
                                                    maximumHeldFrames: 2)]
        )
        let pool = try FramePool(context: context,
                                 format: .bgra,
                                 width: width, height: height,
                                 budget: budget)

        let done = DispatchSemaphore(value: 0)
        let state = ProbeState()

        DispatchQueue(label: "com.lanvize.harness.headless", qos: .userInitiated).async {
            state.setOffMain(!Thread.isMainThread)
            do {
                for _ in 0..<frameCount {
                    guard let next = try source.nextFrame() else { break }
                    let input = try context.makeFrame(
                        pixelBuffer: next.pixelBuffer,
                        metadata: VideoFrameMetadata(timestamp: next.timestamp,
                                                     colorSpace: colorSpace)
                    )
                    guard let output = try pool.acquire(metadata: input.metadata) else {
                        break
                    }
                    let commandBuffer = try context.makeCommandBuffer()
                    try processor.encode(into: commandBuffer, input: input, output: output)
                    commandBuffer.commit()
                    // 探针刻意等到完成：它要证明「一帧能走完」，不是「能提交」。
                    commandBuffer.waitUntilCompleted()
                    state.incrementFrames()
                }
            } catch {
                state.setFailure(error)
            }
            done.signal()
        }

        // 主线程在此硬阻塞。任何主线程依赖都会在这里超时。
        let outcome = done.wait(timeout: .now() + timeout)
        if outcome == .timedOut {
            throw ProbeError.timedOutWithMainThreadBlocked(
                seconds: timeout,
                framesCompleted: state.frames
            )
        }

        return Report(processedOffMainThread: state.offMain,
                      completedWhileMainThreadBlocked: true,
                      framesProcessed: state.frames,
                      commandBufferFidelity: processor.commandBufferFidelity,
                      failure: state.failure)
    }
}

/// 探针的跨线程状态。
private final class ProbeState {
    private let lock = NSLock()
    private var _frames = 0
    private var _offMain = false
    private var _failure: Error?

    var frames: Int { lock.lock(); defer { lock.unlock() }; return _frames }
    var offMain: Bool { lock.lock(); defer { lock.unlock() }; return _offMain }
    var failure: Error? { lock.lock(); defer { lock.unlock() }; return _failure }

    func incrementFrames() { lock.lock(); _frames += 1; lock.unlock() }
    func setOffMain(_ value: Bool) { lock.lock(); _offMain = value; lock.unlock() }
    func setFailure(_ error: Error) { lock.lock(); _failure = error; lock.unlock() }
}
