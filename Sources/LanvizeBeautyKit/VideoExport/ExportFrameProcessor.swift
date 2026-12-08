import CoreVideo
import Foundation
import LanvizeVideoCore
import LanvizeGLBeauty
internal import gpupixel

/// Offline, single-frame-in-flight filter kernel shared by video export (per decoded
/// frame) and photo export (once).
///
/// 导出与预览走同一条链，恒以自然朝向（`.rotation0`）处理，两者一致是构造保证的：
///
/// - `.texture`（默认）：`GLBeautyPipeline`，顺序**美颜 → 虚拟背景**
/// - `.buffer`：`LegacyBufferBeauty` + CoreImage，顺序**虚拟背景 → 美颜**
///
/// 顺序按各自链路的原样保留而不统一。`.buffer` 的存在意义是取改造前的基线，
/// 对齐顺序取到的就不是基线了。
///
/// Threading contract:
/// - `begin`/`end`/`process` are all called from the caller's `deliveryQueue`
///   (the pump queue for video, the main queue for photo).
/// - The completion is ALWAYS delivered asynchronously on `deliveryQueue`, so the
///   caller can re-drive without risking recursion, regardless of which branch ran.
/// - 整条链在主线程上跑一次（GPUPixel context affinity），同步返回。
///
/// depth = 1: the caller MUST NOT submit another frame until the previous completion
/// fires. There is never more than one frame in flight.
final class ExportFrameProcessor {

    private let deliveryQueue: DispatchQueue

    /// Snapshotted once via `begin` (preview is paused during export, so stable).
    private var vbEnabled = false
    private var beautyEnabled = false

    init(deliveryQueue: DispatchQueue) {
        self.deliveryQueue = deliveryQueue
    }

    /// Snapshot the filter state. Call once before the first `process`.
    ///
    /// 以前这里还要接管全局 `handleBuffer` 并在 `end()` 里还原：美颜结果只能从那个
    /// 全局回调里拿到，导出期间必须把预览的那份换下来。`GLBeautyPipeline.run` 同步
    /// 返回输出帧后，这套接管/还原、以及它带来的一串时序约束（D12/D14）都不再需要。
    func begin(vbEnabled: Bool, beautyEnabled: Bool) {
        self.vbEnabled = vbEnabled
        self.beautyEnabled = beautyEnabled
    }

    /// 保留为对称的收尾钩子。当前无事可做——已无全局状态需要还原。
    func end() {}

    /// 处理一帧。`completion` 异步在 `deliveryQueue` 上以自然朝向的处理结果触发。depth = 1。
    ///
    /// 纹理链路下顺序为**美颜 → VB**（由 `GLBeautyPipeline` 内部保证），不可颠倒：
    /// VB 先跑时美颜链拿到的是已合成帧，磨皮/锐化会作用在用户选的背景图上，并把 mask
    /// 边缘一起磨糊（见 tasks 8.6）。这正是改造前 buffer 链路的行为，`.buffer` 分支
    /// 如实保留了它。无论走哪条，导出与预览必须同序，否则「所见非所得」。
    ///
    /// - Parameter mediaTime: the frame's presentation time in seconds (its PTS). It is
    ///   forwarded to GPUPixel so time-based effects and animated stickers advance by the
    ///   content timeline rather than the wall clock — otherwise a non-realtime export bakes
    ///   those effects in slow motion (see D17). Pass a negative value to keep the wall clock.
    func process(_ src: CVPixelBuffer, mediaTime: Double, completion: @escaping (CVPixelBuffer) -> Void) {
        guard beautyEnabled || vbEnabled else {
            VideoExportManager.elog("    · no-effect passthrough")
            deliveryQueue.async { completion(src) }
            return
        }
        switch VideoPipeline.mode {
        case .texture:
            runTexturePipeline(src, mediaTime: mediaTime, completion: completion)
        case .buffer:
            runLegacyPipeline(src, mediaTime: mediaTime, completion: completion)
        }
    }

    private func runTexturePipeline(_ src: CVPixelBuffer,
                                    mediaTime: Double,
                                    completion: @escaping (CVPixelBuffer) -> Void) {
        // 沿用既有的主线程调用点。预览路径已证明这条链可以 off-main
        // （`SyncRunWithContext` 自行派到 gpupixel 的线程），但导出是逐帧同步驱动的批处理，
        // 改线程会牵动整条泵的时序，不在本次改动内一并动。
        VideoExportManager.elog("    · pipeline.run() dispatch →main")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            VideoExportManager.elog("    · pipeline.run() CALL (on main)")
            let metadata = VideoFrameMetadata(timestamp: .invalid,
                                              colorSpace: .read(from: src))
            let frame = GLBeautyPipeline.shared.run(on: src,
                                                    metadata: metadata,
                                                    beauty: self.beautyEnabled,
                                                    virtualBackground: self.vbEnabled,
                                                    mediaTime: mediaTime)
            VideoExportManager.elog("    · pipeline.run() ← (nil=\(frame == nil))")
            self.deliveryQueue.async {
                // 产不出就回退到输入帧：导出不能丢帧，丢一帧就是成片少一帧。
                withExtendedLifetime(frame) { completion(frame?.pixelBuffer ?? src) }
            }
        }
    }

    /// 改造前的导出链：**虚拟背景 → 美颜**，与预览的 buffer 分支同序。
    ///
    /// 这里不再接管/还原全局 `handleBuffer`：改造前必须那样做，是因为预览常驻占着那个槽，
    /// 而结果只能从槽里拿。现在两条路径都经 `LegacyBufferBeauty` 这一个持有者，
    /// 谁也不用把谁换下来——被测的像素路径与耗时不受影响，消失的只是那套所有权交接。
    private func runLegacyPipeline(_ src: CVPixelBuffer,
                                   mediaTime: Double,
                                   completion: @escaping (CVPixelBuffer) -> Void) {
        let runBeauty: (CVPixelBuffer) -> Void = { [weak self] input in
            guard let self else { return }
            guard self.beautyEnabled else {
                VideoExportManager.elog("    · legacy no-beauty passthrough")
                self.deliveryQueue.async { completion(input) }
                return
            }
            VideoExportManager.elog("    · legacy beauty dispatch →main")
            DispatchQueue.main.async {
                let produced = LegacyBufferBeauty.shared.run(on: input, mediaTime: mediaTime)
                VideoExportManager.elog("    · legacy beauty ← (nil=\(produced == nil))")
                self.deliveryQueue.async { completion(produced ?? input) }
            }
        }

        guard vbEnabled, let legacy = LegacyVirtualBackground.existing else {
            runBeauty(src)
            return
        }
        VideoExportManager.elog("    · legacy VB.process() →")
        legacy.process(buffer: src) { composed in
            VideoExportManager.elog("    · legacy VB.process() ← (nil=\(composed == nil))")
            runBeauty(composed ?? src)
        }
    }
}
