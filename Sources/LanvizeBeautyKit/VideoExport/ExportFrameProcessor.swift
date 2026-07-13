import CoreVideo
import Foundation
import gpupixel

/// Offline, callback-driven, single-frame-in-flight filter kernel shared by video
/// export (per decoded frame) and photo export (once). It is the ONLY place on the
/// export side that takes over the global GPUPixel `handleBuffer`.
///
/// It reproduces the preview's per-frame chain (`LBMediaController.getCaputureBuffer`):
/// virtual background (if enabled) → beauty (if enabled), always in natural orientation
/// (`.rotation0`). Because the chain lives here in one place, video/photo export and
/// preview stay consistent by construction rather than by hand-alignment.
///
/// Threading contract:
/// - `begin`/`end`/`process` are all called from the caller's `deliveryQueue`
///   (the pump queue for video, the main queue for photo).
/// - The completion is ALWAYS delivered asynchronously on `deliveryQueue`, so the
///   caller can re-drive without risking recursion, regardless of which branch ran.
/// - Only the beauty `process()` call hops to the main thread (GPUPixel context
///   affinity); the virtual background stage runs on its own internal queue.
///
/// depth = 1: the caller MUST NOT submit another frame until the previous completion
/// fires. There is never more than one frame in flight.
final class ExportFrameProcessor {

    private let virtualBackground: VirtualBackgroundFeature
    private let deliveryQueue: DispatchQueue

    /// Snapshotted once via `begin` (preview is paused during export, so stable).
    private var vbEnabled = false
    private var beautyEnabled = false

    /// Completion for the frame currently awaiting the beauty `handleBuffer` callback.
    /// Only touched on `deliveryQueue`.
    private var pendingCompletion: ((CVPixelBuffer) -> Void)?

    /// Restores the preview's global `handleBuffer`. Only touched on the main thread.
    private var restoreHandleBuffer: (() -> Void)?

    init(virtualBackground: VirtualBackgroundFeature, deliveryQueue: DispatchQueue) {
        self.virtualBackground = virtualBackground
        self.deliveryQueue = deliveryQueue
    }

    /// Snapshot the filter state and take over the global `handleBuffer`. The bool
    /// snapshot is set synchronously (read later on `deliveryQueue`); the callback
    /// swap is dispatched to the main thread. Call once before the first `process`.
    func begin(vbEnabled: Bool, beautyEnabled: Bool) {
        self.vbEnabled = vbEnabled
        self.beautyEnabled = beautyEnabled

        // D14: clear any leftover completion from a prior (aborted) cycle so a stale
        // callback can never be delivered against a fresh export's first frame. The
        // export closure below also only consumes a completion we actually set, so any
        // in-flight preview callback that arrives before frame 0 is submitted is dropped.
        deliveryQueue.async { [weak self] in
            self?.pendingCompletion = nil
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let original = FilterEngine.engine.filterHandle.handleBuffer
            self.restoreHandleBuffer = {
                FilterEngine.engine.filterHandle.handleBuffer = original
            }
            FilterEngine.engine.filterHandle.handleBuffer = { [weak self] tuple in
                guard let self else { return }
                let processed = tuple.0
                VideoExportManager.elog("    · engine.handleBuffer FIRED (\(CVPixelBufferGetWidth(processed))x\(CVPixelBufferGetHeight(processed)))")
                self.deliveryQueue.async {
                    guard let completion = self.pendingCompletion else {
                        VideoExportManager.elog("    · handleBuffer had NO pendingCompletion (dropped)")
                        return
                    }
                    self.pendingCompletion = nil
                    completion(processed)
                }
            }
        }
    }

    /// Restore the preview's global `handleBuffer`. Call once after the last frame.
    ///
    /// D12: the restore MUST run even though `finishPump` nils its only strong reference
    /// (`frameProcessor`) immediately after calling `end()`. So this one-shot block keeps
    /// `self` alive strongly (no `[weak self]`) until the restore executes — it can never
    /// leak because the block runs exactly once and then releases `self`. Serial-main-queue
    /// FIFO also guarantees this runs AFTER `begin`'s install, so `restoreHandleBuffer` is
    /// always set by the time we get here, even on the reader/writer start-failure paths.
    func end() {
        DispatchQueue.main.async {
            self.restoreHandleBuffer?()
            self.restoreHandleBuffer = nil
        }
        deliveryQueue.async { [weak self] in
            self?.pendingCompletion = nil
        }
    }

    /// Process one frame through VB → beauty. `completion` fires asynchronously on
    /// `deliveryQueue` with a natural-orientation processed buffer. depth = 1.
    ///
    /// - Parameter mediaTime: the frame's presentation time in seconds (its PTS). It is
    ///   forwarded to GPUPixel so time-based effects and animated stickers advance by the
    ///   content timeline rather than the wall clock — otherwise a non-realtime export bakes
    ///   those effects in slow motion (see D17). Pass a negative value to keep the wall clock.
    func process(_ src: CVPixelBuffer, mediaTime: Double, completion: @escaping (CVPixelBuffer) -> Void) {
        if vbEnabled {
            // Stage 1: virtual background (its callback fires on VB's own queue).
            VideoExportManager.elog("    · VB.process() →")
            virtualBackground.process(buffer: src) { [weak self] processed in
                guard let self else { return }
                VideoExportManager.elog("    · VB.process() ← (nil=\(processed == nil))")
                let afterVB = processed ?? src
                self.deliveryQueue.async {
                    self.beautyStage(afterVB, mediaTime: mediaTime, completion: completion)
                }
            }
        } else {
            deliveryQueue.async { [weak self] in
                self?.beautyStage(src, mediaTime: mediaTime, completion: completion)
            }
        }
    }

    /// Stage 2: beauty (if enabled). Runs on `deliveryQueue`.
    private func beautyStage(_ buffer: CVPixelBuffer, mediaTime: Double, completion: @escaping (CVPixelBuffer) -> Void) {
        if beautyEnabled {
            pendingCompletion = completion
            // GPUPixel context affinity: `process()` must run on the main thread.
            // Its result returns via the global `handleBuffer` installed in `begin`,
            // which hops back to `deliveryQueue` and invokes `pendingCompletion`.
            VideoExportManager.elog("    · engine.process() dispatch →main")
            DispatchQueue.main.async {
                VideoExportManager.elog("    · engine.process() CALL (on main)")
                FilterEngine.engine.filterHandle.process(buffer: buffer, rotaion: .rotation0, mediaTime: mediaTime)
            }
        } else {
            // No beauty: deliver the (VB-processed or original) buffer directly.
            VideoExportManager.elog("    · no-beauty passthrough")
            completion(buffer)
        }
    }
}
