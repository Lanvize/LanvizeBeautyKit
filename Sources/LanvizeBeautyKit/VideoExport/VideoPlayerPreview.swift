import AVFoundation
import CoreVideo
import QuartzCore

/// Delegate protocol for video preview frame output
/// Matches LocalPreviewViewDelegate interface for unified handling
protocol VideoPlayerPreviewDelegate: AnyObject {
    func videoPreviewReader(_ reader: VideoPlayerPreview, didOutputFrame buffer: CVPixelBuffer, at time: CMTime)
    func videoPreviewReaderDidFinishPlaying(_ reader: VideoPlayerPreview)
    func videoPreviewReader(_ reader: VideoPlayerPreview, didEncounterError error: Error)
}

/// Error types for video preview
enum VideoPlayerPreviewError: Error, LocalizedError {
    case assetLoadFailed(Error?)
    case outputInitFailed
    case alreadyRunning
    case notRunning
    case seekFailed(Error?)

    var errorDescription: String? {
        switch self {
        case .assetLoadFailed(let error):
            return "Failed to load asset: \(error?.localizedDescription ?? "Unknown")"
        case .outputInitFailed:
            return "Failed to initialize video output"
        case .alreadyRunning:
            return "Player is already running"
        case .notRunning:
            return "Player is not running"
        case .seekFailed(let error):
            return "Seek failed: \(error?.localizedDescription ?? "Unknown")"
        }
    }
}

/// Output settings for video frames (BGRA format, Metal compatible)
private let videoOutputSettings: [String: Any] = [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
    kCVPixelBufferMetalCompatibilityKey as String: true
]

/// Video playback using AVPlayer + AVPlayerItemVideoOutput for real-time preview.
/// Supports both looping and single-playback modes.
final class VideoPlayerPreview: NSObject {

    // MARK: - Properties

    weak var delegate: VideoPlayerPreviewDelegate?

    private(set) var videoSize: CGSize = .zero
    private(set) var duration: CMTime = .zero
    private(set) var isRunning: Bool = false

    /// The source video track's `preferredTransform`. Used to seed the initial display
    /// rotation (D9/A) so phone-recorded portrait clips preview and export upright.
    private(set) var preferredTransform: CGAffineTransform = .identity

    /// Whether the video should loop when finished
    var isLooping: Bool = true

    /// Current playback time
    private(set) var currentTime: CMTime = .zero

    // MARK: - Private Properties

    private var asset: AVAsset?
    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var videoOutput: AVPlayerItemVideoOutput?

    /// HDR 源的 SDR (BT.709) tone mapping composition。仅 HDR 源为非 nil；SDR 源保持裸解码。
    /// 在 `load(url:)` 期间计算，`start()` 时挂到 `AVPlayerItem`。
    private var sdrVideoComposition: AVMutableVideoComposition?

    private var displayLink: CADisplayLink?
    private var timeObserverToken: Any?

    /// Tracks whether we've notified about playback finished
    private var hasNotifiedFinished: Bool = false

    /// Last item time we successfully retrieved
    private var lastItemTime: CMTime = .negativeInfinity

    /// Counter for skipped frames (no new buffer available)
    private var skippedFrameCount: Int = 0
    private var totalTickCount: Int = 0

    /// Flag to prevent multiple seeks at the same time
    private var isSeeking: Bool = false

    /// Flag indicating if player observers are active
    private var observersActive: Bool = false

    // MARK: - Initialization

    override init() {}

    deinit {
        removePlayerObservers()
        stopSync()
    }

    // MARK: - Public Methods

    /// Load a video from URL
    func load(url: URL) async throws {
        let asset = AVURLAsset(url: url)

        // Load video track properties
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            throw VideoPlayerPreviewError.assetLoadFailed(nil)
        }

        let size = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)
        let duration = try await asset.load(.duration)

        // Apply transform to get correct size
        let transformedSize = size.applying(transform)
        self.videoSize = CGSize(width: abs(transformedSize.width), height: abs(transformedSize.height))

        // For HDR sources (HLG/PQ), build an SDR BT.709 tone-mapping composition so the
        // decoded frames are normalized to SDR — keeping preview, bypass and export
        // consistent (see VideoColorNormalization). Returns nil for SDR sources.
        self.sdrVideoComposition = await VideoColorNormalization.makeSDRVideoComposition(for: asset)

        // Store values for later use
        self.preferredTransform = transform
        self.asset = asset
        self.duration = duration
        self.hasNotifiedFinished = false
        self.currentTime = .zero
    }

    /// Start playback and frame output
    func start() throws {
        guard !isRunning else {
            throw VideoPlayerPreviewError.alreadyRunning
        }

        guard let asset = asset else {
            throw VideoPlayerPreviewError.assetLoadFailed(nil)
        }

        isRunning = true
        hasNotifiedFinished = false
        lastItemTime = .negativeInfinity
        skippedFrameCount = 0
        totalTickCount = 0
        isSeeking = false

        // Create player item with video output
        let item = AVPlayerItem(asset: asset)

        // HDR source → apply the SDR tone-mapping composition so decoded frames are BT.709.
        // SDR source → composition is nil, item keeps its raw decode path unchanged.
        if let sdrVideoComposition {
            item.videoComposition = sdrVideoComposition
        }

        // Create video output
        let output = AVPlayerItemVideoOutput(outputSettings: videoOutputSettings)
        item.add(output)
        self.playerItem = item
        self.videoOutput = output

        // Create player
        let p = AVPlayer(playerItem: item)
        p.actionAtItemEnd = .pause
        self.player = p

        // Observe player status
        setupPlayerObservers()

        // Start playback
        player?.play()

        // Start display link for frame output
        displayLink = CADisplayLink(target: self, selector: #selector(displayLinkTick))
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        displayLink?.add(to: .main, forMode: .common)
    }

    /// Stop playback and release resources asynchronously.
    /// Waits for brief delay to ensure AVPlayer releases underlying resources.
    func stop() async {
        isRunning = false

        displayLink?.invalidate()
        displayLink = nil

        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }

        removePlayerObservers()

        player?.pause()
        player?.replaceCurrentItem(with: nil)

        // Brief delay to allow AVPlayer to release decoders and buffers
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                continuation.resume()
            }
        }

        videoOutput = nil
        playerItem = nil
        player = nil
        asset = nil
        sdrVideoComposition = nil

        currentTime = .zero
        hasNotifiedFinished = false
        lastItemTime = .negativeInfinity
        skippedFrameCount = 0
        totalTickCount = 0
        isSeeking = false
    }

    /// Synchronous stop for backward compatibility.
    /// Prefer async stop() for proper resource cleanup.
    func stopSync() {
        isRunning = false

        displayLink?.invalidate()
        displayLink = nil

        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }

        removePlayerObservers()

        player?.pause()
        player?.replaceCurrentItem(with: nil)

        videoOutput = nil
        playerItem = nil
        player = nil
        asset = nil
        sdrVideoComposition = nil

        currentTime = .zero
        hasNotifiedFinished = false
        lastItemTime = .negativeInfinity
        skippedFrameCount = 0
        totalTickCount = 0
        isSeeking = false
    }

    /// Pause playback (keeps resources allocated).
    /// Also pauses the display link so it stops ticking (and stops feeding the shared
    /// filter engine) while paused, e.g. during video export.
    func pause() {
        displayLink?.isPaused = true
        player?.pause()
    }

    /// Resume playback and re-enable the display link.
    func resume() {
        displayLink?.isPaused = false
        player?.play()
    }

    /// Seek to a specific time
    func seek(to time: CMTime) async throws {
        guard let player = player else {
            throw VideoPlayerPreviewError.notRunning
        }

        hasNotifiedFinished = false
        lastItemTime = .negativeInfinity

        let tolerance = CMTime(seconds: 0.001, preferredTimescale: 600)
        try await player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance)
        currentTime = time
    }

    // MARK: - Private Methods

    private func setupPlayerObservers() {
        guard !observersActive else { return }
        observersActive = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(playerDidFinishPlaying),
            name: .AVPlayerItemDidPlayToEndTime,
            object: player?.currentItem
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(playerDidFail),
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: player?.currentItem
        )
    }

    private func removePlayerObservers() {
        guard observersActive else { return }
        observersActive = false

        NotificationCenter.default.removeObserver(
            self,
            name: .AVPlayerItemDidPlayToEndTime,
            object: player?.currentItem
        )

        NotificationCenter.default.removeObserver(
            self,
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: player?.currentItem
        )
    }

    @objc private func displayLinkTick() {
        totalTickCount += 1

        guard isRunning else { return }
        guard let player = player else { return }
        guard let output = videoOutput else { return }

        // Skip if we're currently seeking
        guard !isSeeking else { return }

        // Update current time
        currentTime = player.currentTime()

        // Log stats every 60 frames
//        if totalTickCount % 60 == 0 {
//            print("[VideoPlayerDebug] Stats: tick=\(totalTickCount), skipped=\(skippedFrameCount), currentTime=\(CMTimeGetSeconds(currentTime))")
//        }

        // Get current item time based on host time
        let hostTime = CACurrentMediaTime()
        let itemTime = output.itemTime(forHostTime: hostTime)

        // Skip if this time is not after the last processed time
        guard itemTime > lastItemTime else {
            return
        }

        // Check if there's a new frame available
        guard output.hasNewPixelBuffer(forItemTime: itemTime) else {
            return
        }

        // Copy the pixel buffer
        var itemTimeForDisplay: CMTime = .zero
        guard let pixelBuffer = output.copyPixelBuffer(
            forItemTime: itemTime,
            itemTimeForDisplay: &itemTimeForDisplay
        ) else {
            return
        }

        // Update last processed time
        lastItemTime = itemTime

        // Deliver frame to delegate
        delegate?.videoPreviewReader(self, didOutputFrame: pixelBuffer, at: itemTime)
    }

    @objc private func playerDidFinishPlaying(_ notification: Notification) {
        guard isRunning else { return }
        guard !hasNotifiedFinished else { return }

        if isLooping {
            // Loop: seek back to beginning
            hasNotifiedFinished = true
            isSeeking = true

            player?.seek(to: .zero) { [weak self] finished in
                guard let self = self, finished else { return }
                self.hasNotifiedFinished = false
                self.lastItemTime = .negativeInfinity
                self.isSeeking = false
                self.player?.play()
            }
        } else {
            // Non-looping: notify finished
            hasNotifiedFinished = true
            delegate?.videoPreviewReaderDidFinishPlaying(self)
        }
    }

    @objc private func playerDidFail(_ notification: Notification) {
        guard let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error else {
            return
        }
        delegate?.videoPreviewReader(self, didEncounterError: error)
    }
}
