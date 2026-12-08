import AVFoundation
import CoreVideo
import CoreImage
internal import gpupixel

/// Error types for video asset writing
enum VideoAssetWriterError: Error, LocalizedError {
    case writerCreationFailed(Error?)
    case inputCreationFailed(String)
    case writingFailed(Error?)
    case notReady
    case finishedWithError(Error?)
    case cancelled
    case bufferSizeMismatch(expected: CGSize, actual: CGSize)
    case invalidTimestamp(message: String)

    var errorDescription: String? {
        switch self {
        case .writerCreationFailed(let error):
            return "Failed to create writer: \(error?.localizedDescription ?? "Unknown")"
        case .inputCreationFailed(let type):
            return "Failed to create \(type) input"
        case .writingFailed(let error):
            return "Writing failed: \(error?.localizedDescription ?? "Unknown")"
        case .notReady:
            return "Writer input not ready for more data"
        case .finishedWithError(let error):
            return "Writer finished with error: \(error?.localizedDescription ?? "Unknown")"
        case .cancelled:
            return "Writing was cancelled"
        case .bufferSizeMismatch(let expected, let actual):
            return "Buffer size mismatch: expected \(expected), got \(actual)"
        case .invalidTimestamp(let message):
            return "Invalid timestamp: \(message)"
        }
    }
}

/// Writes processed video frames and audio to an output file
final class VideoAssetWriter {

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?

    private let outputURL: URL
    private let quality: VideoExportQuality
    private let sourceVideoSize: CGSize
    private let outputSize: CGSize
    /// Display rotation — the single source of truth, matching the preview and the photo
    /// export (WYSIWYG). It is `_currentRotation`, which is *seeded* from the source video's
    /// `preferredTransform` on load (D9/A) and then composed with any user rotations, so the
    /// source orientation is honored without re-reading `preferredTransform` here.
    private let rotation: FilterVideoRotation
    /// User horizontal flip (顶栏「翻转」). Carried in the container transform (composed with
    /// `rotation`), never baked into pixels — matching the preview layer (WYSIWYG).
    private let flipped: Bool

    private var isWritingStarted = false
    /// The writer session is started lazily using the first frame's real PTS.
    private var sessionStarted = false
    private var lastVideoTime: CMTime = .zero
    /// Guards against marking the audio input finished more than once.
    private var audioMarkedFinished = false

    /// Renders each processed frame into a private encoder buffer (D16). Color management is
    /// disabled (working color space = nil) so the copy/scale is a byte-faithful passthrough
    /// and does not shift colors relative to the preview.
    private lazy var ciContext = CIContext(options: [.workingColorSpace: NSNull()])

    /// Initialize writer with output URL and quality settings
    init(
        outputURL: URL,
        quality: VideoExportQuality,
        sourceVideoSize: CGSize,
        rotation: FilterVideoRotation = .rotation0,
        flipped: Bool = false,
        includeAudio: Bool
    ) async throws {
        self.outputURL = outputURL
        self.quality = quality
        self.sourceVideoSize = sourceVideoSize
        self.outputSize = VideoAssetWriter.calculateOutputSize(source: sourceVideoSize, quality: quality)
        self.rotation = rotation
        self.flipped = flipped

        // Remove existing file if needed
        try? FileManager.default.removeItem(at: outputURL)

        // Create writer
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        self.assetWriter = writer

        // Configure video input
        try await configureVideoInput()

        // D19: the export pipeline is now two-phase and ALWAYS passes `includeAudio == false`
        // here — phase 1 is a single-track video writer and audio is muxed back in phase 2 via
        // an AVMutableComposition remux (see `VideoExportManager.remuxAudio`). The audio-input
        // path below (and `appendAudio`/`canAcceptAudio`/`markAudioFinished`) is therefore dead
        // code on the export path; it is retained only for potential single-pass reuse. Adding
        // an audio input that never receives interleaved samples is exactly what caused the
        // ~12% A/V interleave deadlock (superseded D15).
        if includeAudio {
            try configureAudioInput()
        }
    }

    private func configureVideoInput() async throws {
        guard let writer = assetWriter else { return }

        // Build compression properties
        var compressionProperties: [String: Any] = [
            AVVideoAverageBitRateKey: quality.bitrate,
            AVVideoExpectedSourceFrameRateKey: 30,
            AVVideoMaxKeyFrameIntervalKey: 30,
            AVVideoAllowFrameReorderingKey: false
        ]

        // Only set H264 profile level (HEVC uses default)
        if quality.codec == .h264 {
            compressionProperties[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        // Video settings
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: quality.codec,
            AVVideoWidthKey: Int(outputSize.width),
            AVVideoHeightKey: Int(outputSize.height),
            AVVideoCompressionPropertiesKey: compressionProperties,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = false

        // Rotation is carried by the container transform (not baked into pixels) and driven
        // by `_currentRotation`, matching the preview layer. `_currentRotation` is seeded
        // from the source's `preferredTransform` on load (D9/A), so this single transform
        // already reflects both the source orientation and any user rotation.
        // Compose rotation with the user flip in one container transform. Set whenever
        // either is non-identity (a flip at rotation0 still needs the mirror transform).
        if rotation != .rotation0 || flipped {
            input.transform = rotation.exportTransform(flipped: flipped)
        }

        // Create pixel buffer adaptor with CORRECT size (outputSize, not sourceVideoSize)
        let sourcePixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(outputSize.width),
            kCVPixelBufferHeightKey as String: Int(outputSize.height),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: sourcePixelBufferAttributes
        )

        if writer.canAdd(input) {
            writer.add(input)
            self.videoInput = input
            self.pixelBufferAdaptor = adaptor
        } else {
            throw VideoAssetWriterError.inputCreationFailed("video")
        }
    }

    private func configureAudioInput() throws {
        guard let writer = assetWriter else { return }

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 2,
            AVSampleRateKey: 44100,
            AVEncoderBitRateKey: 128000
        ]

        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        input.expectsMediaDataInRealTime = false

        if writer.canAdd(input) {
            writer.add(input)
            self.audioInput = input
        }
    }

    /// Calculate output size based on source size and quality.
    ///
    /// `sourceVideoSize` is the natural (encoded) size; rotation is handled separately
    /// via `input.transform`, so aspect-fit here preserves the source aspect ratio and
    /// never distorts. Dimensions are rounded to even numbers (H.264 requirement).
    ///
    /// - Note: This is a static method because it needs to be called during init
    ///   before all stored properties are initialized
    private static func calculateOutputSize(source sourceVideoSize: CGSize, quality: VideoExportQuality) -> CGSize {
        // For original quality, use source size
        if quality == .original {
            return roundedToEven(sourceVideoSize)
        }

        // Aspect-fit the natural size into the quality's bounding box (orientation-agnostic).
        let targetLong = CGFloat(max(quality.width, quality.height))
        let targetShort = CGFloat(min(quality.width, quality.height))

        let srcLong = max(sourceVideoSize.width, sourceVideoSize.height)
        let srcShort = min(sourceVideoSize.width, sourceVideoSize.height)

        // Only downscale; never upscale beyond the source.
        let scale = min(1.0, min(targetLong / srcLong, targetShort / srcShort))

        let fitted = CGSize(width: sourceVideoSize.width * scale,
                            height: sourceVideoSize.height * scale)
        return roundedToEven(fitted)
    }

    /// Round a size up/down to the nearest even integers (required by H.264 encoders).
    private static func roundedToEven(_ size: CGSize) -> CGSize {
        func even(_ v: CGFloat) -> CGFloat {
            let n = Int(v.rounded())
            return CGFloat(n - (n % 2))
        }
        return CGSize(width: max(2, even(size.width)), height: max(2, even(size.height)))
    }

    /// Start writing session
    func startWriting() throws {
        guard let writer = assetWriter else {
            throw VideoAssetWriterError.writerCreationFailed(nil)
        }

        guard writer.startWriting() else {
            throw VideoAssetWriterError.writingFailed(writer.error)
        }

        // Session is started lazily on the first appended frame using its real PTS,
        // so a non-zero start time in the source does not drop the leading frames.
        isWritingStarted = true
    }

    /// Expected output size
    var expectedBufferSize: CGSize {
        return outputSize
    }

    /// Whether the video input can currently accept another frame without blocking.
    ///
    /// The event-driven pump checks this before calling `appendVideoFrame`; when it is
    /// false the pump defers and retries instead of busy-waiting on the calling thread.
    var canAcceptVideoFrame: Bool {
        guard let input = videoInput, let writer = assetWriter else { return false }
        if writer.status == .failed { return false }
        return input.isReadyForMoreMediaData
    }

    /// Whether this writer has an audio track that needs interleaved samples.
    var hasAudioInput: Bool { audioInput != nil }

    /// Whether the audio input can currently accept another sample without blocking.
    /// Returns false when there is no audio input.
    var canAcceptAudio: Bool {
        guard let input = audioInput, let writer = assetWriter else { return false }
        if writer.status == .failed { return false }
        return input.isReadyForMoreMediaData
    }

    /// Append one passthrough audio sample (non-blocking).
    ///
    /// D15/A: audio is interleaved with video on the pump queue (single-threaded reads of
    /// the shared `AVAssetReader`, no cross-thread race) so neither track ever gets far
    /// enough ahead of the other to trigger the muxer backpressure deadlock. The caller is
    /// expected to have checked `canAcceptAudio`; a momentary not-ready throws `.notReady`
    /// so the pump can retry rather than block.
    func appendAudio(_ sample: CMSampleBuffer) throws {
        guard let input = audioInput, let writer = assetWriter else {
            throw VideoAssetWriterError.inputCreationFailed("audio")
        }
        if writer.status == .failed {
            throw VideoAssetWriterError.writingFailed(writer.error)
        }
        // Safety: if no video frame started the session yet, start from this audio PTS.
        if !sessionStarted {
            writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sample))
            sessionStarted = true
        }
        guard input.isReadyForMoreMediaData else {
            throw VideoAssetWriterError.notReady
        }
        guard input.append(sample) else {
            throw VideoAssetWriterError.writingFailed(writer.error)
        }
    }

    /// Mark the audio input finished as soon as its source is exhausted. Critical when the
    /// audio track is shorter than the video: an un-finished but starved audio input would
    /// otherwise re-introduce the muxer backpressure deadlock once video runs past it.
    func markAudioFinished() {
        guard let input = audioInput, !audioMarkedFinished else { return }
        audioMarkedFinished = true
        input.markAsFinished()
    }

    /// Append a processed video frame (non-blocking).
    ///
    /// The event-driven pump guarantees at most one frame in flight, so presentation
    /// times are already monotonic — no de-dup/nudge correction is needed. The caller is
    /// expected to have checked `canAcceptVideoFrame`; if the input is momentarily not
    /// ready this throws `.notReady` so the pump can retry rather than block here.
    func appendVideoFrame(_ pixelBuffer: CVPixelBuffer, at presentationTime: CMTime) throws {
        guard let input = videoInput, let adaptor = pixelBufferAdaptor, let writer = assetWriter else {
            throw VideoAssetWriterError.inputCreationFailed("video")
        }
        if writer.status == .failed {
            throw VideoAssetWriterError.writingFailed(writer.error)
        }

        // Start the session lazily at the first frame's real PTS so a non-zero source
        // start time does not drop the leading frames. Done before the copy below so the
        // adaptor's pixel buffer pool (populated on session start) is available from frame 0.
        if !sessionStarted {
            writer.startSession(atSourceTime: presentationTime)
            sessionStarted = true
        }

        // D16: ALWAYS copy the processed frame into a private, encoder-owned buffer.
        // GPUPixel recycles a small pool of output IOSurfaces (the same `surf` backs a run
        // of consecutive frames), and `adaptor.append` consumes the buffer asynchronously —
        // so handing GPUPixel's buffer directly lets a later frame overwrite the pixels
        // before the encoder reads them, producing duplicated/juddering frames. A private
        // copy gives the encoder stable, unique pixels per frame.
        let finalBuffer = copiedForEncoding(pixelBuffer)

        guard input.isReadyForMoreMediaData else {
            throw VideoAssetWriterError.notReady
        }
        guard adaptor.append(finalBuffer, withPresentationTime: presentationTime) else {
            throw VideoAssetWriterError.writingFailed(writer.error)
        }

        lastVideoTime = presentationTime
    }

    /// Copy the processed frame into a private buffer at `outputSize` that the encoder
    /// exclusively owns (D16). Prefers the adaptor's pixel buffer pool (encoder-friendly);
    /// falls back to a standalone IOSurface-backed buffer.
    ///
    /// The copy is done via CoreImage (GPU) rather than a CPU `memcpy`. GPUPixel calls its
    /// `handleBuffer` right after *enqueuing* its render, so the surface may not be finished
    /// when we receive it; a CPU `memcpy` (even under `CVPixelBufferLockBaseAddress`) can race
    /// the GPU and read a half-rendered surface — the "花屏 + 纯黑" corruption. `ciContext.render`
    /// consumes the surface on the GPU timeline, ordered after GPUPixel's work, so it always
    /// sees complete pixels. Same-size frames are an identity render; differing sizes scale.
    ///
    /// Rotation is carried by `input.transform` and `outputSize` preserves the source aspect
    /// ratio, so any scale here is uniform and does not distort.
    private func copiedForEncoding(_ src: CVPixelBuffer) -> CVPixelBuffer {
        let srcW = CVPixelBufferGetWidth(src)
        let srcH = CVPixelBufferGetHeight(src)
        let outW = Int(outputSize.width)
        let outH = Int(outputSize.height)

        guard let dst = makeEncodingBuffer() else {
            // Allocation failed: fall back to the source. May judder, but never crashes.
            return src
        }

        var image = CIImage(cvPixelBuffer: src)
        if srcW != outW || srcH != outH {
            image = image.transformed(
                by: CGAffineTransform(scaleX: CGFloat(outW) / CGFloat(srcW),
                                      y: CGFloat(outH) / CGFloat(srcH))
            )
        }
        // `ciContext` disables color management (working color space = nil) and we pass a nil
        // output color space, making this a byte-faithful passthrough (no color shift).
        ciContext.render(
            image,
            to: dst,
            bounds: CGRect(x: 0, y: 0, width: outW, height: outH),
            colorSpace: nil
        )
        return dst
    }

    /// Allocate a destination buffer at `outputSize`, preferring the adaptor's pool.
    private func makeEncodingBuffer() -> CVPixelBuffer? {
        if let pool = pixelBufferAdaptor?.pixelBufferPool {
            var buf: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buf) == kCVReturnSuccess {
                return buf
            }
        }
        var buf: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(outputSize.width),
            kCVPixelBufferHeightKey as String: Int(outputSize.height),
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(outputSize.width),
            Int(outputSize.height),
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &buf
        )
        return buf
    }

    /// Finish writing and return the output URL
    /// - Marks inputs as finished
    /// - Waits for writing to complete
    func finishWriting() async throws -> URL {
        guard let writer = assetWriter else {
            throw VideoAssetWriterError.writerCreationFailed(nil)
        }

        // The video pump feeds one frame at a time and the audio drain (`writeAudio`)
        // already marked the audio input finished, so all queued data has been handed to
        // the writer — no busy-wait is needed before finalizing.
        videoInput?.markAsFinished()
        if let audioInput, !audioMarkedFinished {
            audioMarkedFinished = true
            audioInput.markAsFinished()
        }

        await writer.finishWriting()

        switch writer.status {
        case .completed:
            return outputURL
        case .failed:
            throw VideoAssetWriterError.finishedWithError(writer.error)
        case .cancelled:
            throw VideoAssetWriterError.cancelled
        default:
            throw VideoAssetWriterError.writingFailed(nil)
        }
    }

    /// Cancel writing
    func cancelWriting() {
        assetWriter?.cancelWriting()
        try? FileManager.default.removeItem(at: outputURL)
    }
}
