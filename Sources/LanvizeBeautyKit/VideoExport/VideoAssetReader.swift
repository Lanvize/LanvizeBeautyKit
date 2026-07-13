import AVFoundation
import CoreVideo

/// Error types for video asset reading
enum VideoAssetReaderError: Error, LocalizedError {
    case assetLoadFailed(Error?)
    case trackNotFound(String)
    case readerInitFailed(Error?)
    case readingFailed(Error?)
    case cancelled
    case alreadyReading
    case notReady

    var errorDescription: String? {
        switch self {
        case .assetLoadFailed(let error):
            return "Failed to load asset: \(error?.localizedDescription ?? "Unknown")"
        case .trackNotFound(let type):
            return "Track not found: \(type)"
        case .readerInitFailed(let error):
            return "Failed to initialize reader: \(error?.localizedDescription ?? "Unknown")"
        case .readingFailed(let error):
            return "Reading failed: \(error?.localizedDescription ?? "Unknown")"
        case .cancelled:
            return "Reading was cancelled"
        case .alreadyReading:
            return "Reader is already reading"
        case .notReady:
            return "Reader is not ready"
        }
    }
}

/// Reading state
enum VideoAssetReaderState {
    case idle
    case ready
    case reading
    case finished
    case cancelled
}

/// Reads video and audio frames from an AVAsset for export purposes.
/// Use VideoPlayerPreview for real-time preview; this class is for batch processing.
final class VideoAssetReader {

    // MARK: - Properties

    private(set) var totalFrameCount: Int64 = 0
    private(set) var videoSize: CGSize = .zero
    private(set) var frameRate: Float = 30.0
    private(set) var hasAudio: Bool = false
    private(set) var preferredTransform: CGAffineTransform = .identity

    /// Current reading state
    private(set) var state: VideoAssetReaderState = .idle

    // MARK: - Private Properties

    private let asset: AVAsset
    private var assetReader: AVAssetReader?
    /// Video output. Typed as the base `AVAssetReaderOutput` so it can hold either a plain
    /// `AVAssetReaderTrackOutput` (SDR source) or an `AVAssetReaderVideoCompositionOutput`
    /// (HDR source, carrying the SDR tone-mapping composition). Both expose the same
    /// `copyNextSampleBuffer()` / `alwaysCopiesSampleData` used below.
    private var videoOutput: AVAssetReaderOutput?
    private var audioOutput: AVAssetReaderTrackOutput?
    private var videoTrack: AVAssetTrack?
    private var audioTrack: AVAssetTrack?

    /// HDR 源的 SDR (BT.709) tone mapping composition，与预览一致。仅 HDR 源非 nil。
    private var sdrVideoComposition: AVMutableVideoComposition?

    // MARK: - Initialization

    /// Initialize reader with a video URL
    init(sourceURL: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        self.asset = asset

        // Load asset properties asynchronously
        try await loadAssetProperties()

        state = .ready
    }

    deinit {
        cancelReading()
    }

    private func loadAssetProperties() async throws {
        // Load tracks
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            throw VideoAssetReaderError.trackNotFound("video")
        }
        self.videoTrack = videoTrack

        // Get video properties
        let size = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)
        let nominalFrameRate = try await videoTrack.load(.nominalFrameRate)
        let assetDuration = try await asset.load(.duration)

        // Store the preferred transform for the writer.
        // Rotation is carried by the container via AVAssetWriterInput.transform,
        // NOT baked into the pixel buffers. Keep everything in natural orientation.
        self.preferredTransform = transform

        // Pixel buffers from AVAssetReaderTrackOutput are delivered in the encoded
        // (natural) orientation, so videoSize must be the natural size to avoid
        // double-applying the transform (which distorts portrait video).
        self.videoSize = CGSize(width: abs(size.width), height: abs(size.height))

        // For HDR sources, build the same SDR BT.709 tone-mapping composition used by the
        // preview so exported pixels are真正的 SDR (matching the writer's 709 metadata and
        // the on-screen preview). nil for SDR sources → keep the plain track-output path.
        self.sdrVideoComposition = await VideoColorNormalization.makeSDRVideoComposition(for: asset)

        // Calculate estimated frame count from duration and frame rate
        let durationSeconds = CMTimeGetSeconds(assetDuration)

        // Handle NaN/invalid duration gracefully
        guard durationSeconds.isFinite && durationSeconds > 0 else {
            self.totalFrameCount = 0
            self.frameRate = nominalFrameRate > 0 ? nominalFrameRate : 30.0
            return
        }

        let frameRateValue = nominalFrameRate > 0 ? nominalFrameRate : 30.0
        self.totalFrameCount = Int64(durationSeconds * Double(frameRateValue))
        self.frameRate = frameRateValue

        // Check for audio track
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        self.hasAudio = !audioTracks.isEmpty
        if hasAudio {
            self.audioTrack = audioTracks.first
        }
    }

    /// Start reading the asset
    func startReading() throws {
        guard state == .ready || state == .finished else {
            if state == .reading {
                throw VideoAssetReaderError.alreadyReading
            }
            throw VideoAssetReaderError.notReady
        }

        let reader = try AVAssetReader(asset: asset)

        // Configure video output
        let videoSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        // HDR source → composition output applies the SDR tone-mapping composition during
        // read (AVFoundation composites/tone-maps to BT.709). SDR source → plain track output
        // (unchanged behavior). Both are AVAssetReaderOutput and read identically below.
        let videoOutput: AVAssetReaderOutput
        if let sdrVideoComposition {
            let compositionOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [videoTrack!],
                videoSettings: videoSettings
            )
            compositionOutput.videoComposition = sdrVideoComposition
            videoOutput = compositionOutput
        } else {
            videoOutput = AVAssetReaderTrackOutput(track: videoTrack!, outputSettings: videoSettings)
        }
        // Copy sample data: frames are handed to the async GPUPixel filter and then to
        // the writer, so the reader must not recycle the underlying memory underneath us.
        videoOutput.alwaysCopiesSampleData = true

        if reader.canAdd(videoOutput) {
            reader.add(videoOutput)
        } else {
            throw VideoAssetReaderError.readerInitFailed(nil)
        }
        self.videoOutput = videoOutput

        // Configure audio output if available
        if hasAudio, let audioTrack = audioTrack {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 2
            ]
            let audioOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: audioSettings)
            audioOutput.alwaysCopiesSampleData = false

            if reader.canAdd(audioOutput) {
                reader.add(audioOutput)
            }
            self.audioOutput = audioOutput
        }

        self.assetReader = reader

        guard reader.startReading() else {
            throw VideoAssetReaderError.readerInitFailed(reader.error)
        }

        state = .reading
    }

    /// Read the next video frame synchronously.
    ///
    /// Intended to be called from a dedicated background serial queue (the export
    /// pipeline). `copyNextSampleBuffer()` is itself a blocking pull call, so no
    /// polling loop or artificial timeout is needed.
    ///
    /// - Returns: `(pixelBuffer, presentationTime)` for the next frame, or `nil`
    ///   when the end of the stream is reached (or reading was cancelled).
    /// - Throws: `VideoAssetReaderError.readingFailed` if the underlying reader failed.
    func readVideoFrameSync() throws -> (CVPixelBuffer, CMTime)? {
        guard state == .reading else { return nil }
        guard let output = videoOutput, let reader = assetReader else { return nil }

        while true {
            if let sampleBuffer = output.copyNextSampleBuffer() {
                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                    // Sample without an image buffer: skip and pull the next one.
                    continue
                }
                let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                guard presentationTime.isValid && !presentationTime.isIndefinite else {
                    continue
                }
                return (pixelBuffer, presentationTime)
            }

            // copyNextSampleBuffer() returned nil: decide by the reader's status.
            // This is the fix for the EOF hang — no infinite `while state == .reading`.
            // NOTE: do NOT flip `state` to `.finished` here — the audio track may still
            // have samples to read (reader stays `.reading` until ALL outputs drain).
            switch reader.status {
            case .failed:
                throw VideoAssetReaderError.readingFailed(reader.error)
            case .cancelled:
                state = .cancelled
                return nil
            default: // .completed, .reading, .unknown
                return nil
            }
        }
    }

    /// Read the next audio frame synchronously (passthrough).
    ///
    /// Returns `nil` at end of stream. Intended for the background export queue.
    /// Callable after video frames are exhausted (the shared reader stays `.reading`
    /// until every output has been drained).
    func readAudioFrameSync() -> CMSampleBuffer? {
        guard state != .cancelled, let output = audioOutput else { return nil }
        return output.copyNextSampleBuffer()
    }

    /// Cancel reading
    func cancelReading() {
        guard state != .cancelled else { return }

        assetReader?.cancelReading()
        assetReader = nil
        videoOutput = nil
        audioOutput = nil
        state = .cancelled
    }
}
