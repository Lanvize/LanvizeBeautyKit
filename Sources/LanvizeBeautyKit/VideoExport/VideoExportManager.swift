import AVFoundation
import Photos
import SVProgressHUD
import CoreImage
import gpupixel

/// Export state
enum VideoExportState: Equatable {
    case idle
    case preparing
    case exporting(progress: Double)
    case finished(URL)
    case failed(String)
    case cancelled
}

/// Export configuration
struct VideoExportConfig {
    let quality: VideoExportQuality
    let preserveAudio: Bool

    init(quality: VideoExportQuality = .high, preserveAudio: Bool = true) {
        self.quality = quality
        self.preserveAudio = preserveAudio
    }
}

/// Error types for video export
enum VideoExportError: Error, LocalizedError {
    case readerInitFailed(Error)
    case writerInitFailed(Error)
    case readerStartFailed(Error)
    case writerStartFailed(Error)
    case exportFailed(Error)
    case photoLibrarySaveFailed(Error)
    case cancelled
    case noSourceVideo
    case frameProcessingTimeout
    case writerTimeout

    var errorDescription: String? {
        switch self {
        case .readerInitFailed(let error):
            return "Failed to initialize reader: \(error.localizedDescription)"
        case .writerInitFailed(let error):
            return "Failed to initialize writer: \(error.localizedDescription)"
        case .readerStartFailed(let error):
            return "Failed to start reading: \(error.localizedDescription)"
        case .writerStartFailed(let error):
            return "Failed to start writing: \(error.localizedDescription)"
        case .exportFailed(let error):
            return "Export failed: \(error.localizedDescription)"
        case .photoLibrarySaveFailed(let error):
            return "Failed to save to photo library: \(error.localizedDescription)"
        case .cancelled:
            return "Export was cancelled"
        case .noSourceVideo:
            return "No source video available"
        case .frameProcessingTimeout:
            return "Frame processing timeout - video may be corrupted"
        case .writerTimeout:
            return "Writer timeout - unable to write frames"
        }
    }
}

/// Manages video export with beauty filter processing.
///
/// The heavy pull-based pipeline (read → filter → write) runs on a dedicated
/// background serial queue. Only progress / HUD / state updates hop back to the
/// main thread. This avoids blocking the main thread or starving the Swift
/// concurrency cooperative pool.
final class VideoExportManager: ObservableObject {

    @Published private(set) var state: VideoExportState = .idle
    @Published private(set) var progress: Double = 0

    var exportTask: Task<URL, Error>?

    // MARK: - Cancellation (thread-safe)

    private let cancelLock = NSLock()
    private var _isCancelled = false
    private var isCancelled: Bool {
        get { cancelLock.lock(); defer { cancelLock.unlock() }; return _isCancelled }
        set { cancelLock.lock(); _isCancelled = newValue; cancelLock.unlock() }
    }

    /// Active reader/writer, exposed to `cancel()` so it can stop them immediately.
    private var activeReader: VideoAssetReader?
    private var activeWriter: VideoAssetWriter?
    /// Active phase-2 remux session (D19), exposed to `cancel()` so it stops promptly.
    private var activeExportSession: AVAssetExportSession?

    /// Progress mapping so the phase-1 video pump and the phase-2 audio remux publish into
    /// disjoint ranges of a single 0…1 HUD (D19). Phase 1 → [0, 0.95], phase 2 → [0.95, 1].
    private var progressBase: Double = 0
    private var progressSpan: Double = 1

    // MARK: - Queues & timeouts

    /// Dedicated serial queue that drives the event-driven pump. All pump state below is
    /// mutated only on this queue (the GPUPixel callback and per-frame timeout hop back
    /// here), so it needs no additional locking.
    private let pumpQueue = DispatchQueue(label: "com.lanjing.videoExport.pump", qos: .userInitiated)

    // MARK: - Pump state (touched only on `pumpQueue`)

    /// Continuation for the in-flight `runPump` call; resolving it ends the video pass.
    private var pumpContinuation: CheckedContinuation<Void, Error>?
    private var pumpReader: VideoAssetReader?
    private var pumpWriter: VideoAssetWriter?
    private var pumpOnProgress: ((Double) -> Void)?
    /// A processed frame waiting to be written (present ⇒ needs `append`).
    private var pumpPending: (buffer: CVPixelBuffer, pts: CMTime)?

    /// The in-flight source frame + its retry metadata, tracked as pump state rather than
    /// captured by the timeout closure. This is what lets the (large, ~11MB) source buffer
    /// be released the instant the frame completes instead of being pinned for the whole
    /// `frameTimeout` window. A faster-than-realtime export would otherwise accumulate up to
    /// `frameTimeout`×fps frames of pinned buffers (~2GB) and OOM mid-export. Touched only on
    /// `pumpQueue`.
    private var pumpInFlightBuffer: CVPixelBuffer?
    private var pumpInFlightPts: CMTime = .zero
    private var pumpInFlightAttempt: Int = 0
    /// Cancellable per-frame timeout, cancelled as soon as the frame's result arrives.
    private var pumpTimeoutWorkItem: DispatchWorkItem?

    // MARK: Video EOF state (touched only on `pumpQueue`)

    /// True once the video stream reached EOF; the pump then finishes.
    /// D19: audio is no longer interleaved in the pump — it is muxed in a separate phase-2
    /// `AVMutableComposition` remux — so the pump is a pure video pass (single-track writer).
    private var pumpVideoEOF = false
    /// True while a frame has been submitted to the processor and its callback is pending.
    private var pumpInFlight = false
    /// Monotonic per-frame token used to invalidate stale per-frame timeouts.
    private var pumpFrameToken = 0
    /// Wall-clock time the current in-flight frame was submitted (DEBUG timing only).
    private var pumpSubmitTime: CFAbsoluteTime = 0
    private var pumpProcessedFrames: Int64 = 0
    private var pumpTotalFrames: Int64 = 1
    /// Shared offline filter kernel (VB → beauty). Reproduces the preview chain so the
    /// export matches what the preview shows. Runs on `pumpQueue` (its delivery queue).
    private var frameProcessor: ExportFrameProcessor?

    /// Watchdog that aborts the export if no progress is made for too long.
    private let watchdogQueue = DispatchQueue(label: "com.lanjing.videoExport.watchdog")
    private var watchdogTimer: DispatchSourceTimer?
    private let progressLock = NSLock()
    private var lastProgressAt = Date()

    /// Single frame processing timeout in seconds.
    private let frameTimeout: TimeInterval = 3.0

    /// D13: GPUPixel occasionally drops a single `handleBuffer` callback. Rather than
    /// aborting the whole export on one missed frame, re-submit the same frame up to this
    /// many times before giving up. Total attempts per frame = maxFrameRetries + 1.
    private let maxFrameRetries = 2

    /// Abort export if no progress advances within this many seconds.
    private let watchdogTimeout: TimeInterval = 15.0

    // MARK: - Public API

    /// Export video with applied beauty filters.
    func export(
        sourceURL: URL,
        config: VideoExportConfig = VideoExportConfig(),
        rotation: FilterVideoRotation = .rotation0,
        flipped: Bool = false,
        virtualBackground: VirtualBackgroundFeature,
        onProgress: @escaping (Double) -> Void
    ) async throws -> URL {
        isCancelled = false
        await setState(.preparing)
        await setProgress(0)
        await MainActor.run { SVProgressHUD.showProgress(0, status: "正在准备...") }

        // D19: two-phase export. Phase 1 runs the proven single-track video pump (no audio
        // ⇒ no A/V interleave deadlock) into a temp video file. Phase 2 muxes the original
        // audio back in via an AVMutableComposition + AVAssetExportSession passthrough remux.
        var tempVideoURL: URL?
        var remuxURL: URL?
        func cleanupTemps() {
            if let u = tempVideoURL { try? FileManager.default.removeItem(at: u) }
            if let u = remuxURL { try? FileManager.default.removeItem(at: u) }
        }

        do {
            // Create reader (async: loads track properties)
            let reader: VideoAssetReader
            do {
                reader = try await VideoAssetReader(sourceURL: sourceURL)
            } catch {
                throw VideoExportError.readerInitFailed(error)
            }

            // ── Phase 1: video-only pump ───────────────────────────────────────────────
            let videoURL = generateTempURL()
            tempVideoURL = videoURL
            let writer: VideoAssetWriter
            do {
                // includeAudio == false always: phase 1 is a single-track video writer.
                writer = try await VideoAssetWriter(
                    outputURL: videoURL,
                    quality: config.quality,
                    sourceVideoSize: reader.videoSize,
                    rotation: rotation,
                    flipped: flipped,
                    includeAudio: false
                )
            } catch {
                throw VideoExportError.writerInitFailed(error)
            }

            setActive(reader: reader, writer: writer)
            defer { setActive(reader: nil, writer: nil) }

            await setState(.exporting(progress: 0))
            await MainActor.run { SVProgressHUD.showProgress(0, status: "导出中 0%") }

            // Whether phase 2 needs to mux audio at all.
            let needsAudio = config.preserveAudio && reader.hasAudio

            // Phase-1 progress maps into [0, 0.95] when a phase-2 remux will follow, else full.
            progressBase = 0
            progressSpan = needsAudio ? 0.95 : 1.0

            // Run the event-driven video pump (read → filter → write, no blocking waits).
            try await runPump(reader: reader, writer: writer, config: config, virtualBackground: virtualBackground, onProgress: onProgress)

            // Finish writing the processed video (async).
            let processedVideoURL: URL
            do {
                processedVideoURL = try await writer.finishWriting()
            } catch {
                throw VideoExportError.exportFailed(error)
            }
            setActive(reader: nil, writer: nil)

            // ── Phase 2: mux original audio back in (remux, no beauty re-encode) ────────
            let finalURL: URL
            if needsAudio {
                let outURL = generateTempURL()
                remuxURL = outURL
                progressBase = 0.95
                progressSpan = 0.05
                await MainActor.run { SVProgressHUD.showProgress(0.95, status: "合成音频...") }
                try await remuxAudio(processedVideoURL: processedVideoURL, sourceURL: sourceURL, outputURL: outURL, onProgress: onProgress)
                finalURL = outURL
            } else {
                finalURL = processedVideoURL
            }

            // Save to photo library.
            await MainActor.run { SVProgressHUD.showProgress(1.0, status: "正在保存...") }
            try await saveToPhotoLibrary(finalURL)

            // Clean up temp files (both phase-1 and phase-2 outputs).
            cleanupTemps()

            await setState(.finished(finalURL))
            await MainActor.run { SVProgressHUD.showSuccess(withStatus: "导出成功") }

            return finalURL

        } catch {
            cleanupTemps()
            await presentFailure(error)
            throw error
        }
    }

    /// Cancel the export.
    func cancel() {
        #if DEBUG
        let caller = Thread.callStackSymbols.dropFirst().prefix(6).joined(separator: "\n    ")
        Self.elog("🛑 cancel() CALLED. call stack:\n    \(caller)")
        #endif
        isCancelled = true
        exportTask?.cancel()

        // Stop the underlying reader/writer/remux immediately so any in-flight pass returns.
        cancelLock.lock()
        let reader = activeReader
        let writer = activeWriter
        let exportSession = activeExportSession
        cancelLock.unlock()
        reader?.cancelReading()
        writer?.cancelWriting()
        exportSession?.cancelExport()

        // Resolve the pump promptly if it is idle-waiting on an in-flight frame; any late
        // GPUPixel callback or per-frame timeout is ignored via `pumpInFlight`/token guards.
        pumpQueue.async { [weak self] in
            guard let self, self.pumpContinuation != nil else { return }
            self.finishPump(throwing: VideoExportError.cancelled)
        }

        Task { @MainActor in
            self.state = .cancelled
            await SVProgressHUD.dismiss()
        }
    }

    /// Reset to idle state.
    func reset() {
        isCancelled = false
        Task { @MainActor in
            self.state = .idle
            self.progress = 0
        }
    }

    // MARK: - Event-driven pump (single dedicated serial queue, no blocking waits)

    /// Drive the video pass: read → filter → write, advanced by the GPUPixel completion
    /// callback rather than by any blocking wait. At most one frame is ever in flight, so
    /// there is no priority inversion and no semaphore. Runs the state machine on
    /// `pumpQueue`; only `process()` hops to the main thread (GPUPixel context affinity).
    private func runPump(
        reader: VideoAssetReader,
        writer: VideoAssetWriter,
        config: VideoExportConfig,
        virtualBackground: VirtualBackgroundFeature,
        onProgress: @escaping (Double) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pumpQueue.async { [weak self] in
                guard let self else { continuation.resume(); return }

                self.pumpContinuation = continuation
                self.pumpReader = reader
                self.pumpWriter = writer
                self.pumpOnProgress = onProgress
                self.pumpPending = nil
                self.pumpInFlight = false
                self.pumpTimeoutWorkItem?.cancel()
                self.pumpTimeoutWorkItem = nil
                self.pumpInFlightBuffer = nil
                self.pumpFrameToken = 0
                self.pumpProcessedFrames = 0
                self.pumpTotalFrames = max(reader.totalFrameCount, 1)
                self.pumpVideoEOF = false

                // Snapshot filter state once (preview is paused, so it is stable) and
                // hand it to the shared kernel. Mirrors `getCaputureBuffer`'s gating.
                let beautyEnabled = FilterEngine.engine.filter.enable
                let vbEnabled: Bool = {
                    guard FilterEngine.engine.filter.virtualBackground.enable else { return false }
                    switch FilterEngine.engine.filter.virtualBackground.value {
                    case .none: return false
                    default:    return true
                    }
                }()
                Self.elog("═══ START total=\(self.pumpTotalFrames) beauty=\(beautyEnabled) vb=\(vbEnabled) audio=false(phase1) quality=\(config.quality) ═══")
                let processor = ExportFrameProcessor(virtualBackground: virtualBackground, deliveryQueue: self.pumpQueue)
                processor.begin(vbEnabled: vbEnabled, beautyEnabled: beautyEnabled)
                self.frameProcessor = processor

                do {
                    try reader.startReading()
                } catch {
                    self.pumpContinuation = nil
                    processor.end()
                    self.frameProcessor = nil
                    continuation.resume(throwing: VideoExportError.readerStartFailed(error))
                    return
                }
                do {
                    try writer.startWriting()
                } catch {
                    self.pumpContinuation = nil
                    processor.end()
                    self.frameProcessor = nil
                    continuation.resume(throwing: VideoExportError.writerStartFailed(error))
                    return
                }

                self.startWatchdog(reader: reader, writer: writer)
                self.bumpProgress()
                self.pumpDrive()
            }
        }
        stopWatchdog()
    }

    /// One step of the state machine. Always runs on `pumpQueue`, never blocks.
    private func pumpDrive() {
        if isCancelled {
            Self.elog("✋ pumpDrive: isCancelled==true → abort")
            finishPump(throwing: VideoExportError.cancelled)
            return
        }
        guard let reader = pumpReader, let writer = pumpWriter else {
            Self.elog("✋ pumpDrive: reader/writer became nil → abort")
            finishPump(throwing: VideoExportError.cancelled)
            return
        }

        // 1. Flush a processed frame to the writer if one is pending. D19: the writer is
        //    single-track (video only) — audio is muxed in phase 2 — so there is no A/V
        //    interleave backpressure here.
        if let pending = pumpPending {
            guard writer.canAcceptVideoFrame else {
                // Writer momentarily busy: yield and retry shortly (no busy-wait).
                pumpQueue.asyncAfter(deadline: .now() + 0.002) { [weak self] in self?.pumpDrive() }
                return
            }
            do {
                try writer.appendVideoFrame(pending.buffer, at: pending.pts)
            } catch VideoAssetWriterError.notReady {
                pumpQueue.asyncAfter(deadline: .now() + 0.002) { [weak self] in self?.pumpDrive() }
                return
            } catch {
                finishPump(throwing: VideoExportError.exportFailed(error))
                return
            }
            pumpPending = nil
            pumpProcessedFrames += 1
            bumpProgress()
            let progress = min(1.0, Double(pumpProcessedFrames) / Double(pumpTotalFrames))
            publishProgress(progress, pumpOnProgress ?? { _ in })
            Self.elog("✓ WROTE   #\(pumpProcessedFrames - 1) → \(String(format: "%.1f%%", progress * 100))")
        }

        // 2. If the video stream is exhausted, finish.
        if pumpVideoEOF {
            finishPump(throwing: nil)
            return
        }

        // 3. Nothing pending and nothing in flight → read and submit the next frame.
        if pumpPending == nil && !pumpInFlight {
            let next: (CVPixelBuffer, CMTime)?
            do {
                next = try autoreleasepool { try reader.readVideoFrameSync() }
            } catch {
                finishPump(throwing: VideoExportError.exportFailed(error))
                return
            }
            guard let (buffer, pts) = next else {
                // End of video stream: finish (re-enter).
                Self.elog("▷ VIDEO EOF at #\(pumpProcessedFrames)")
                pumpVideoEOF = true
                pumpDrive()
                return
            }
            pumpInFlight = true
            submitFrame(buffer, pts: pts)
        }
    }

    /// Submit one frame to the shared kernel (VB → beauty). On `pumpQueue`. The kernel
    /// always delivers its completion asynchronously on `pumpQueue`, so re-driving from
    /// the completion never recurses regardless of which branch (VB/beauty/none) ran.
    private func submitFrame(_ buffer: CVPixelBuffer, pts: CMTime, attempt: Int = 0) {
        pumpFrameToken &+= 1
        let token = pumpFrameToken
        let frameIndex = pumpProcessedFrames
        pumpSubmitTime = CFAbsoluteTimeGetCurrent()
        Self.elog("▶ SUBMIT  #\(frameIndex) try=\(attempt) size=\(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer)) pts=\(String(format: "%.3f", pts.seconds))")

        // Track the in-flight frame as pump state so the timeout closure below does NOT
        // strongly capture the (large) source buffer. Otherwise a faster-than-realtime
        // export pins `frameTimeout`×fps buffers (~2GB) before the first timeout ever fires
        // and OOMs mid-export. Cleared in the completion below the instant the result lands.
        pumpInFlightBuffer = buffer
        pumpInFlightPts = pts
        pumpInFlightAttempt = attempt

        // Arm a single per-frame timeout covering both the VB and beauty stages. If no
        // result arrives for this frame within `frameTimeout`, D13: re-submit the SAME
        // frame (a fresh token invalidates the stale in-flight callback) up to
        // `maxFrameRetries` times before aborting. This self-heals GPUPixel's occasional
        // dropped `handleBuffer` callback instead of killing the whole export. The timeout
        // is a cancellable `DispatchWorkItem` so a completed frame cancels it immediately,
        // and it reads the retry source from `pumpInFlightBuffer` instead of capturing it.
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.pumpInFlight, self.pumpFrameToken == token,
                  let inflight = self.pumpInFlightBuffer else { return }
            let inflightPts = self.pumpInFlightPts
            let inflightAttempt = self.pumpInFlightAttempt
            if inflightAttempt < self.maxFrameRetries {
                Self.elog("⏰ TIMEOUT #\(frameIndex) try=\(inflightAttempt) (\(String(format: "%.1f", self.frameTimeout))s, no callback) → RETRY")
                self.submitFrame(inflight, pts: inflightPts, attempt: inflightAttempt + 1)
            } else {
                Self.elog("⏰ TIMEOUT #\(frameIndex) try=\(inflightAttempt) → ABORT (exhausted \(self.maxFrameRetries) retries)")
                self.finishPump(throwing: VideoExportError.frameProcessingTimeout)
            }
        }
        pumpTimeoutWorkItem = timeout
        pumpQueue.asyncAfter(deadline: .now() + frameTimeout, execute: timeout)

        // D17: drive time-based effects/animated stickers by the frame PTS so their
        // animation matches the content timeline instead of the (faster-than-realtime)
        // export wall clock — otherwise the baked effects play in slow motion.
        frameProcessor?.process(buffer, mediaTime: pts.seconds) { [weak self] processed in
            guard let self else { return }
            // Ignore stale callbacks (cancel/timeout/retry already advanced the token).
            guard self.pumpInFlight, self.pumpFrameToken == token else {
                Self.elog("◀ result  #\(frameIndex) DROPPED (stale token)")
                return
            }
            // Frame completed: cancel this frame's timeout and release the source buffer NOW
            // so memory stays at ~1 frame in flight regardless of export speed.
            self.pumpTimeoutWorkItem?.cancel()
            self.pumpTimeoutWorkItem = nil
            self.pumpInFlightBuffer = nil
            let dt = (CFAbsoluteTimeGetCurrent() - self.pumpSubmitTime) * 1000
            Self.elog("◀ RESULT  #\(frameIndex) Δ=\(Int(dt))ms black=\(VideoExportManager.isLikelyBlack(processed)) \(VideoExportManager.bufferTag(processed))")
            self.pumpPending = (processed, pts)
            self.pumpInFlight = false
            self.pumpDrive()
        }
    }

    /// Resolve the pump exactly once, restore the preview callback, and (on error) stop
    /// reader/writer. Always runs on `pumpQueue`.
    private func finishPump(throwing error: Error?) {
        guard let continuation = pumpContinuation else { return }
        Self.elog("■ FINISH reason=\(error.map { "\($0)" } ?? "success") frames=\(pumpProcessedFrames)/\(pumpTotalFrames)")
        pumpContinuation = nil
        pumpInFlight = false
        // Invalidate any armed per-frame timeout and release the in-flight source buffer.
        pumpFrameToken &+= 1
        pumpTimeoutWorkItem?.cancel()
        pumpTimeoutWorkItem = nil
        pumpInFlightBuffer = nil

        // Restore the preview's global callback (kernel dispatches to the main thread).
        frameProcessor?.end()
        frameProcessor = nil

        if let error {
            pumpReader?.cancelReading()
            pumpWriter?.cancelWriting()
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    // MARK: - Phase 2: audio remux (D19)

    /// Mux the original source audio back onto the phase-1 processed (video-only) file via an
    /// `AVMutableComposition` + `AVAssetExportSession` passthrough remux. This keeps audio out
    /// of the per-frame pump entirely (no A/V interleave deadlock) and does NOT re-encode the
    /// beauty-processed video. Rotation is carried by transplanting the processed track's
    /// `preferredTransform` onto the composition's video track.
    private func remuxAudio(
        processedVideoURL: URL,
        sourceURL: URL,
        outputURL: URL,
        onProgress: @escaping (Double) -> Void
    ) async throws {
        let videoAsset = AVURLAsset(url: processedVideoURL)
        let sourceAsset = AVURLAsset(url: sourceURL)

        guard let srcVideoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else {
            throw VideoExportError.exportFailed(NSError(
                domain: "VideoExportManager", code: -10,
                userInfo: [NSLocalizedDescriptionKey: "Processed video has no video track"]))
        }
        let videoDuration = try await videoAsset.load(.duration)

        let composition = AVMutableComposition()
        guard let compVideoTrack = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw VideoExportError.exportFailed(NSError(
                domain: "VideoExportManager", code: -11,
                userInfo: [NSLocalizedDescriptionKey: "Failed to add composition video track"]))
        }
        try compVideoTrack.insertTimeRange(
            CMTimeRange(start: .zero, duration: videoDuration), of: srcVideoTrack, at: .zero)
        // Transplant rotation: the phase-1 writer wrote it into the track's preferredTransform.
        compVideoTrack.preferredTransform = try await srcVideoTrack.load(.preferredTransform)

        // Add audio only when the source actually has an audio track. Range is clamped to the
        // shorter of video/audio so a longer audio tail cannot hang the muxer past video end.
        if let srcAudioTrack = try await sourceAsset.loadTracks(withMediaType: .audio).first,
           let compAudioTrack = composition.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let audioDuration = try await sourceAsset.load(.duration)
            let dur = CMTimeMinimum(videoDuration, audioDuration)
            try? compAudioTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: dur), of: srcAudioTrack, at: .zero)
        }

        try await exportComposition(composition, to: outputURL,
                                    preset: AVAssetExportPresetPassthrough, onProgress: onProgress)
    }

    /// Run an `AVAssetExportSession` for `composition` to `outputURL`. On passthrough failure
    /// (some transformed compositions reject passthrough) it retries once with a re-encoding
    /// preset. Progress is polled and published into the phase-2 range via `publishProgress`.
    private func exportComposition(
        _ composition: AVMutableComposition,
        to outputURL: URL,
        preset: String,
        onProgress: @escaping (Double) -> Void
    ) async throws {
        try? FileManager.default.removeItem(at: outputURL)

        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw VideoExportError.exportFailed(NSError(
                domain: "VideoExportManager", code: -12,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create export session (\(preset))"]))
        }
        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        cancelLock.lock(); activeExportSession = session; cancelLock.unlock()
        defer { cancelLock.lock(); activeExportSession = nil; cancelLock.unlock() }

        if isCancelled { throw VideoExportError.cancelled }

        // Poll progress on a background task while the session runs (0.95…1.0 range).
        let progressTask = Task { [weak self] in
            while !Task.isCancelled {
                let p = session.progress
                self?.publishProgress(Double(p), onProgress)
                if p >= 1.0 { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { continuation.resume() }
        }
        progressTask.cancel()

        switch session.status {
        case .completed:
            Self.elog("■ REMUX done (\(preset)) → \(outputURL.lastPathComponent)")
            return
        case .cancelled:
            throw VideoExportError.cancelled
        default:
            let err = session.error
            Self.elog("■ REMUX failed (\(preset)): \(err?.localizedDescription ?? "unknown")")
            if isCancelled { throw VideoExportError.cancelled }
            // Fallback: passthrough can reject some transformed compositions — re-encode once.
            if preset != AVAssetExportPresetHighestQuality {
                Self.elog("↻ REMUX retry with HighestQuality")
                try await exportComposition(composition, to: outputURL,
                                            preset: AVAssetExportPresetHighestQuality, onProgress: onProgress)
                return
            }
            throw VideoExportError.exportFailed(err ?? NSError(
                domain: "VideoExportManager", code: -13,
                userInfo: [NSLocalizedDescriptionKey: "Audio remux failed"]))
        }
    }

    // MARK: - Debug logging (DEBUG only)

    /// Prominent `[Export]` diagnostic log. The message autoclosure is only evaluated in
    /// DEBUG builds, so there is zero cost in Release. Prefixed with a wall-clock timestamp
    /// so inter-frame gaps (e.g. a watchdog-triggering stall) are visible.
    #if DEBUG
    private static let elogFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
    #endif

    static func elog(_ msg: @autoclosure () -> String) {
        #if DEBUG
        print("[Export \(elogFormatter.string(from: Date()))] \(msg())")
        #endif
    }

    /// Identity tag for a pixel buffer: the CVPixelBuffer object pointer + its backing
    /// memory (base address) + IOSurface pointer. If GPUPixel reuses one output buffer,
    /// these repeat across frames — the signature of the "encoder reads an overwritten
    /// buffer" frame-duplication bug.
    static func bufferTag(_ buffer: CVPixelBuffer) -> String {
        #if DEBUG
        let obj = Unmanaged.passUnretained(buffer).toOpaque()
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        let base = CVPixelBufferGetBaseAddress(buffer)
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        let surface = CVPixelBufferGetIOSurface(buffer)?.toOpaque()
        return "obj=\(obj) mem=\(base.map { "\($0)" } ?? "nil") surf=\(surface.map { "\($0)" } ?? "nil")"
        #else
        return ""
        #endif
    }

    /// Cheap heuristic: sample a few points of a BGRA buffer and report if it looks all
    /// black. Used to distinguish "callback never came" from "callback delivered a black
    /// frame" at the stall point. Returns false for non-BGRA buffers (can't sample safely).
    static func isLikelyBlack(_ buffer: CVPixelBuffer) -> Bool {
        #if DEBUG
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return false }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        guard w > 4, h > 4 else { return false }
        let bpr = CVPixelBufferGetBytesPerRow(buffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let points = [(w / 2, h / 2), (w / 4, h / 4), (3 * w / 4, 3 * h / 4)]
        var maxSum = 0
        for (x, y) in points {
            let off = y * bpr + x * 4
            let sum = Int(ptr[off]) + Int(ptr[off + 1]) + Int(ptr[off + 2])
            maxSum = max(maxSum, sum)
        }
        return maxSum < 12
        #else
        return false
        #endif
    }

    // MARK: - Watchdog

    private func startWatchdog(reader: VideoAssetReader, writer: VideoAssetWriter) {
        progressLock.lock(); lastProgressAt = Date(); progressLock.unlock()

        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + watchdogTimeout, repeating: watchdogTimeout / 2)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.progressLock.lock()
            let last = self.lastProgressAt
            self.progressLock.unlock()
            let idle = Date().timeIntervalSince(last)
            if idle > self.watchdogTimeout {
                // No progress for too long: abort to guarantee we never hang forever.
                Self.elog("🐕 WATCHDOG FIRED idle=\(String(format: "%.1f", idle))s > \(String(format: "%.1f", self.watchdogTimeout))s → CANCEL")
                self.isCancelled = true
                reader.cancelReading()
                writer.cancelWriting()
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func bumpProgress() {
      progressLock.withLock {
        lastProgressAt = Date()
      }
    }

    // MARK: - Photo library

    private func saveToPhotoLibrary(_ videoURL: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    continuation.resume(throwing: VideoExportError.photoLibrarySaveFailed(
                        NSError(domain: "VideoExportManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Photo library access denied"])
                    ))
                    return
                }

                PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: videoURL)
                } completionHandler: { success, error in
                    if success {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: VideoExportError.photoLibrarySaveFailed(
                            error ?? NSError(domain: "VideoExportManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unknown error"])
                        ))
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func setActive(reader: VideoAssetReader?, writer: VideoAssetWriter?) {
        cancelLock.lock()
        activeReader = reader
        activeWriter = writer
        cancelLock.unlock()
    }

    @MainActor private func setState(_ newState: VideoExportState) {
        state = newState
    }

    @MainActor private func setProgress(_ value: Double) {
        progress = value
    }

    private func publishProgress(_ value: Double, _ onProgress: @escaping (Double) -> Void) {
        // D19: map the caller's local 0…1 into the current phase's slice of the overall HUD
        // (phase 1 → [0, 0.95], phase 2 → [0.95, 1]) so the two passes form one smooth bar.
        let scaled = min(1.0, max(0.0, progressBase + value * progressSpan))
        DispatchQueue.main.async {
            self.progress = scaled
            onProgress(scaled)
            SVProgressHUD.showProgress(
                Float(scaled),
                status: String(format: "导出中 %d%%", Int(scaled * 100))
            )
        }
    }

    private func presentFailure(_ error: Error) async {
        await MainActor.run {
            if case VideoExportError.cancelled = error {
                self.state = .cancelled
                SVProgressHUD.dismiss()
            } else if case VideoExportError.frameProcessingTimeout = error {
                self.state = .failed(error.localizedDescription)
                SVProgressHUD.showError(withStatus: "处理超时，请重试")
            } else if case VideoExportError.writerTimeout = error {
                self.state = .failed(error.localizedDescription)
                SVProgressHUD.showError(withStatus: "写入超时，请重试")
            } else {
                self.state = .failed(error.localizedDescription)
                SVProgressHUD.showError(withStatus: "导出失败: \(error.localizedDescription)")
            }
        }
    }

    /// Generate a temporary URL for the output file.
    private func generateTempURL() -> URL {
        let tempDir = FileManager.default.temporaryDirectory
        let fileName = UUID().uuidString + ".mp4"
        return tempDir.appendingPathComponent(fileName)
    }
}
