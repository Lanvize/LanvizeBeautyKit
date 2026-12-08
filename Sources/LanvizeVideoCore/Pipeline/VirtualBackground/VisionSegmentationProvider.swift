import CoreMedia
import CoreVideo
import Foundation
import Vision

/// `SegmentationProvider` 的默认实现：Vision 的人像分割。
///
/// ## 只用 `VNGeneratePersonSegmentationRequest`
///
/// 原实现在 iOS 17+ 走 `VNGeneratePersonInstanceMaskRequest`，17 以下才走分割请求。
/// 这里统一为后者，是因为前者的产物不是 mask 而是**已抠好的图**
/// （`generateMaskedImage`）——想拿它做合成，就只能回到 CoreImage 里把图叠起来，
/// 而这正是 8.4 要移除的那条路径。分割请求直接给出单通道 mask，
/// 能以 `.r8Unorm` 进合成 kernel。
///
/// 代价是失去了实例级分割（多人时无法只保留某一个人）。当前产品没有这个需求；
/// 若将来需要，正确做法是让实例掩码请求也产出 mask 纹理，而不是回退到 CoreImage 合成。
///
/// ## 无人判定
///
/// 连续 `absentFrameThreshold` 帧无前景后进入「无人」态，此后按
/// `absentRecheckInterval` 的间隔抽帧复查。分割是这条链上最贵的一步，
/// 确定无人时持续满帧率跑它没有意义。
public final class VisionSegmentationProvider: SegmentationProvider {

    private enum PresenceState {
        case unknown
        case present
        case absent
    }

    private let context: GPUContext
    private let queue: DispatchQueue
    private let request: VNGeneratePersonSegmentationRequest
    private let sequenceHandler = VNSequenceRequestHandler()

    private let stateLock = createLock()
    private var isProcessing = false
    private var state: SegmentationState = .pending
    private var presence: PresenceState = .unknown
    private var absentStreak = 0
    private var frameCounter: UInt64 = 0
    private var lastRequestFrameIndex: UInt64 = 0

    /// 判定为「无人」所需的连续空帧数。
    public var absentFrameThreshold = 10
    /// 无人态下的复查间隔（帧）。
    public var absentRecheckInterval = 15

    public init(context: GPUContext,
                qualityLevel: VNGeneratePersonSegmentationRequest.QualityLevel = .balanced) {
        self.context = context
        self.queue = DispatchQueue(label: "com.lanvize.videocore.segmentation",
                                   qos: .userInitiated)
        self.request = VNGeneratePersonSegmentationRequest()
        // Vision 只支持这三种输出格式；单通道是我们唯一能以 .r8Unorm 绑定的一种。
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        request.qualityLevel = qualityLevel
    }

    public func submit(_ frame: VideoFrame) {
        let pixelBuffer = frame.pixelBuffer
        let timestamp = frame.metadata.timestamp

        let shouldRun = stateLock.sync { () -> Bool in
            frameCounter += 1
            // 在途去重：分割慢于帧率时丢弃新提交，而不是排队。排队会让队列无界增长，
            // 且算完时结果早已过期——两头都输。
            guard !isProcessing else { return false }

            if presence == .absent,
               frameCounter &- lastRequestFrameIndex < UInt64(absentRecheckInterval) {
                return false
            }
            lastRequestFrameIndex = frameCounter
            isProcessing = true
            return true
        }
        guard shouldRun else { return }

        queue.async { [weak self] in
            self?.performSegmentation(pixelBuffer: pixelBuffer, timestamp: timestamp)
        }
    }

    public func currentState() -> SegmentationState {
        stateLock.sync { state }
    }

    public func reset() {
        stateLock.sync {
            state = .pending
            presence = .unknown
            absentStreak = 0
        }
    }

    private func performSegmentation(pixelBuffer: CVPixelBuffer, timestamp: CMTime) {
        autoreleasepool {
            defer { stateLock.sync { isProcessing = false } }

            let maskBuffer: CVPixelBuffer?
            do {
                try sequenceHandler.perform([request], on: pixelBuffer)
                maskBuffer = request.results?.first?.pixelBuffer
            } catch {
                PipelineDiagnostics.shared.recordDroppedFrame(reason: "segmentation-failed")
                maskBuffer = nil
            }

            guard let maskBuffer else {
                markAbsent()
                return
            }

            do {
                let mask = try context.makeMask(pixelBuffer: maskBuffer, timestamp: timestamp)
                stateLock.sync {
                    state = .foreground(mask)
                    presence = .present
                    absentStreak = 0
                }
            } catch {
                // 绑定失败意味着这张 mask 进不了 GPU。退回 pending 而非 absent：
                // 这是我们这侧的故障，不是「画面里没人」，不该据此对整帧施加背景效果。
                PipelineDiagnostics.shared.recordDroppedFrame(reason: "mask-binding-failed")
                stateLock.sync { state = .pending }
            }
        }
    }

    /// Vision 跑完但没给出 mask。
    ///
    /// 单帧没检出不立刻判定无人——分割在快速运动或遮挡时会偶发漏检，
    /// 逐帧翻转到「整帧模糊」会表现为闪烁。连续 `absentFrameThreshold` 帧才确认。
    private func markAbsent() {
        stateLock.sync {
            absentStreak += 1
            if absentStreak >= absentFrameThreshold {
                presence = .absent
                state = .absent
            } else {
                // 还在观察期：既不能继续用上一张 mask（人已离开会在背景上残留人形），
                // 也不能就此断言无人。透传。
                state = .pending
            }
        }
    }
}
