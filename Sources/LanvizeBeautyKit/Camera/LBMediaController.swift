import UIKit
import AVFoundation
import Photos
import CoreVideo
import QuartzCore
import gpupixel
import Combine
import SVProgressHUD

// MARK: - Media Source Enum

enum MediaSource {
    case camera
    case photo
    case video
}

// MARK: - Media State (for lifecycle management)

enum MediaState: Equatable {
    case idle
    case camera
    case photo
    case video
    
    static func == (lhs: MediaState, rhs: MediaState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.camera, .camera), (.photo, .photo), (.video, .video):
            return true
        default:
            return false
        }
    }
}

// MARK: - LBMediaController

/// Unified media controller that manages both camera and photo rendering.
/// Consolidates FilterMTKView management for efficient resource usage.
@MainActor
final class LBMediaController: NSObject, ObservableObject {
  
  // MARK: - Published Properties
  
  @Published var isFlashOn: Bool = false
  @Published var cameraPosition: AVCaptureDevice.Position = .front
  @Published var capturedImage: UIImage?
  @Published var isCapturing: Bool = false
  @Published var captureError: String?
  @Published var isPreviewActive: Bool = false
  @Published var currentSource: MediaSource = .camera
  
  // MARK: - FilterPreviewView (统一管理)
  
  private(set) var filterMTKView: FilterPreviewView?
  
  // MARK: - Camera 特有
  
  private var previewView: LBCameraSource?
  
  // MARK: - Photo 特有

  private var currentImage: UIImage?
  private var previewImage: UIImage?
  private var photoDisplayLinkController: DisplayLinkController?
  private var _currentRotation: FilterVideoRotation = .rotation0

  private(set) var isFlipped: Bool = false

  // MARK: - Video 特有

  private var currentVideoURL: URL?
  private var videoPlayerPreview: VideoPlayerPreview?
  private var loadVideoTask: Task<Void, Never>?

  /// While true, preview frames are NOT fed into the shared filter engine so the
  /// video export can exclusively own `FilterEngine.filterHandle`.
  private var isExportPaused: Bool = false
  
  var currentRotation: FilterVideoRotation {
    _currentRotation
  }

  /// The virtual background feature instance, exposed so the video export can run the
  /// same VB stage the preview uses (kept consistent by reusing the configured instance).
  var exportVirtualBackground: VirtualBackgroundFeature {
    virtualBackgroundFeature
  }
  
  // MARK: - Private Properties
  
  private var savePhotoOnNextFrame: Bool = false
  /// Orientation to bake into the photo being captured (from `_currentRotation`).
  private var pendingCaptureOrientation: UIImage.Orientation = .up
  /// Full-resolution source buffer being fed through the warm pipeline for `.original`.
  private var fullResCaptureBuffer: CVPixelBuffer?
  /// Warm-up frames to discard after switching the pipeline input to full resolution
  /// (the native filter may reconfigure for the new size and emit a black frame or two).
  private var fullResPrimeRemaining = 0
  private var cancellables = Set<AnyCancellable>()
  private let virtualBackgroundFeature = VirtualBackgroundFeature()

  // MARK: - Preview Frame Processing (off-main)

  /// Dedicated serial queue that drives the blocking `FilterEngine.filterHandle.process`
  /// off the main thread. The SDK's `process()` synchronously blocks its caller until the
  /// GL render finishes (see `SyncRunWithContext` / `future.wait()` in gpupixel); running
  /// it on the main actor froze the UI whenever a heavy (animated/gif) sticker pushed a
  /// single frame's render past the frame budget.
  private let processQueue = DispatchQueue(label: "com.lanjingbeauty.preview.process",
                                           qos: .userInitiated)

  /// Single-frame-in-flight flag (main-actor isolated). While a frame is still being
  /// processed, a newly arriving frame is coalesced into `pendingBuffer` (latest-wins)
  /// instead of being dropped outright, so the GL worker never idles waiting for the next
  /// camera tick — this raises effective throughput to ~1/processTime.
  private var isProcessingFrame: Bool = false

  /// The most recent frame that arrived while a previous one was still processing.
  /// Latest-wins: only the newest pending frame is kept; it is submitted the instant the
  /// in-flight frame completes (see `finishProcessing`).
  private var pendingBuffer: CVPixelBuffer?

  // Preview processing-time instrumentation (averaged log every N frames).
  private var processMsAccum: Double = 0
  private var processFrameCount: Int = 0
  
  // MARK: - Camera Flip State Machine

  /// Serializes front/back flips so app state can't desync from the SDK's actual camera.
  private enum FlipState {
    case idle
    /// A flip is in flight; `target` is the camera we expect once it completes.
    case switching(target: AVCaptureDevice.Position, startedAt: CFTimeInterval)
  }
  private var flipState: FlipState = .idle
  /// Monotonic timestamp of the most recent camera capture frame; used to detect the
  /// capture-stream gap that marks a completed camera switch.
  private var lastFrameTime: CFTimeInterval = 0

  // MARK: - State Management
  
  private var _mediaState: MediaState = .idle
  private var isTransitioning: Bool = false
  
  /// Performs atomic state transition with proper cleanup.
  /// Ensures previous state's resources are fully released before entering new state.
  func transition(to newState: MediaState) async {
    guard !isTransitioning else { return }
    isTransitioning = true
    defer { isTransitioning = false }
    
    // Exit current state
    switch _mediaState {
    case .idle:
      break
    case .camera:
      previewView?.stop()
    case .photo:
      stopPhotoMode()
    case .video:
      loadVideoTask?.cancel()
      videoPlayerPreview?.stopSync()
    }
    
    // Cleanup shared resources
    FilterMTKViewManager.shared.forceCleanup()
    
    // Enter new state
    _mediaState = newState
  }
  
  // MARK: - Constants
  
  private static let maxPreviewDimension: CGFloat = 1080
  private static let targetFrameRate: Int = 30
  /// Number of warm-up frames to discard for full-resolution capture (see `fullResPrimeRemaining`).
  private static let fullResPrimeFrames: Int = 2
  /// Minimum capture-stream gap (seconds) that signals the new camera's frames have
  /// resumed after a switch. Tuned for the ~200–500ms AVCaptureSession reconfigure.
  private static let frameGapThreshold: CFTimeInterval = 0.2
  /// Upper bound (seconds) after which a flip is force-completed even if no frame gap
  /// was detected, so the state machine can never get stuck in `.switching`.
  private static let switchTimeout: CFTimeInterval = 1.0
  
  // MARK: - Delegate Callbacks
  
  var onFrameCaptured: ((CVPixelBuffer) -> Void)?
  
  // MARK: - Initialization

  override init() {
    super.init()
    videoPlayerPreview = VideoPlayerPreview()
    videoPlayerPreview?.delegate = self
    videoPlayerPreview?.isLooping = true
  }
  
  // MARK: - FilterMTKView Management
  
  func attachFilterMTKView(_ mtkView: FilterPreviewView) {
    self.filterMTKView = mtkView

    // Resume rendering in case view was paused from previous cleanup
    mtkView.resume()
    // Reflect the current source-of-truth rotation onto the preview layer.
    mtkView.setRotation(_currentRotation)

    // Camera source shows the raw sensor frame as-is (no geometric mirror). QuickVO's
    // `LocalPreviewView` delivers the front frame un-mirrored (true view), so we do NOT add a
    // mirror — front and back both preview un-mirrored, and the preview then matches the saved
    // photo/export (which use the same raw pixels). The 特效「镜像」stays available on top.
    mtkView.setMirrored(false)

    setupHandleBufferCallback()
  }
  
  // MARK: - Preview Control (Camera Mode)
  
  func attachToPreview(_ previewView: LBCameraSource) {
    self.previewView = previewView
    previewView.delegate = self
    previewView.videoContentMode = .scaleAspectFill
    setupHandleBufferCallback()
  }
  
  func startCameraPreview() {
    // Stop photo mode if active
    stopPhotoMode()
    
    // Resume rendering in case view was paused from previous cleanup
    print("[LBMediaController] startCameraPreview() called, filterMTKView: \(filterMTKView != nil)")
    filterMTKView?.resume()
    // Camera preview fills the screen (immersive). Set explicitly to avoid sticky fill.
    filterMTKView?.fillMode = .aspectFill
    
    currentSource = .camera
    // D21: camera baseline is natural orientation; don't inherit a prior video's seed.
    updateRotation(.rotation0)

    // Re-assert un-mirrored on every camera entry: `forceCleanup()` resets the layer's mirror
    // flag, and camera preview shows the raw frame as-is (no geometric mirror, so preview ==
    // saved photo). Front is delivered un-mirrored by QuickVO; the 特效「镜像」stacks on top.
    filterMTKView?.setMirrored(false)
    isProcessingFrame = false
    pendingBuffer = nil
    previewView?.start()
    isPreviewActive = true
    
  }
  
    func stopPreview() {
    virtualBackgroundFeature.cleanup()

    // Stop photo display link if active
    stopPhotoMode()

    // Stop video mode if active
    if currentSource == .video {
      loadVideoTask?.cancel()
      videoPlayerPreview?.stopSync()
    }

    // Cleanup filterMTKView but don't remove from superview
    FilterMTKViewManager.shared.forceCleanup()

    previewView?.stop()
    isPreviewActive = false
    isProcessingFrame = false
    pendingBuffer = nil
  }
  
  func switchCamera() {
    // Serialize flips. `LocalPreviewView.switchCamera()` is an async, parameterless
    // toggle with no completion callback and no way to query the true camera position,
    // so issuing a second toggle while the first is still reconfiguring the capture
    // session lets the SDK drop it — permanently desyncing `cameraPosition` (and thus
    // the mirror flag) from the actual camera. Ignoring in-flight requests guarantees at
    // most one toggle per completed switch, keeping `cameraPosition` parity == SDK parity.
    guard case .idle = flipState, let previewView else { return }

    let target: AVCaptureDevice.Position = (cameraPosition == .front) ? .back : .front
    flipState = .switching(target: target, startedAt: CACurrentMediaTime())
    previewView.switchCamera()

    #if DEBUG
    print("[LBMediaController] switchCamera() → initiated, target: \(target == .front ? "front" : "back")")
    #endif
  }

  /// Completes an in-flight flip once the new camera's capture stream has resumed
  /// (detected via a frame-stream gap) or a timeout elapses. Called from the camera
  /// frame callback. Flips `cameraPosition` when the new camera's frames arrive; the
  /// preview stays un-mirrored for both cameras.
  private func completeFlipIfReady(now: CFTimeInterval) {
    guard case .switching(let target, let startedAt) = flipState else { return }

    let gapResumed = (now - lastFrameTime) > Self.frameGapThreshold
    let timedOut = (now - startedAt) > Self.switchTimeout
    guard gapResumed || timedOut else { return }

    cameraPosition = target
    // Neither camera is geometrically mirrored — both preview the raw frame as-is.
    filterMTKView?.setMirrored(false)
    flipState = .idle

    #if DEBUG
    print("[LBMediaController] flip complete → cameraPosition: \(cameraPosition == .front ? "front" : "back"), mirrored: \(cameraPosition == .front), via: \(gapResumed ? "gap" : "timeout")")
    #endif
  }
  
  // MARK: - Photo Mode
  
  func loadPhoto(_ image: UIImage) {
    // Stop video mode resources first to prevent simultaneous render loops
    stopVideoMode()
    stopPhotoMode()

    // Stop camera preview if active (redundant with stopVideoMode but safe)
    previewView?.stop()
    
    // Resume rendering in case view was paused from previous cleanup
    filterMTKView?.resume()
    
    currentImage = image
    previewImage = downsampleImage(image, maxDimension: Self.maxPreviewDimension)
    currentSource = .photo

    // D21: establish this source's own rotation baseline. `_currentRotation` is shared across
    // camera/photo/video; a portrait video seeds it to .rotation90, which must NOT leak into
    // photos (UIImage is already upright). User rotations apply on top of this baseline.
    updateRotation(.rotation0)

    // D21: reset the user flip baseline alongside rotation so a prior source's flip
    // does not leak into this photo.
    isFlipped = false
    filterMTKView?.setMirrored(false)
    // Imported photos show the whole image (long/wide included). Set explicitly.
    filterMTKView?.fillMode = .aspectFit
    
    // Start photo render loop
    startPhotoRenderLoop()
  }
  
  func stopPhotoMode() {
    photoDisplayLinkController?.stop()
    photoDisplayLinkController = nil
    currentImage = nil
    previewImage = nil
  }

  // MARK: - Video Mode

  func loadVideo(_ url: URL) {
    previewView?.stop()
    stopPhotoMode()

    // Resume rendering in case view was paused from previous cleanup
    filterMTKView?.resume()

    currentVideoURL = url
    currentSource = .video

    // Reset the user flip baseline alongside rotation for the new source.
    isFlipped = false
    filterMTKView?.setMirrored(false)

    filterMTKView?.fillMode = .aspectFit

    loadVideoTask?.cancel()

    videoPlayerPreview?.stopSync()

    loadVideoTask = Task { [weak self] in
      do {
        try await self?.videoPlayerPreview?.load(url: url)
        guard !Task.isCancelled else { return }
        // D9/A: seed the display rotation from the source's preferredTransform so
        // phone-recorded portrait clips preview upright (and, since export reads the
        // same `_currentRotation`, export upright too). User rotations compose on top.
        if let transform = self?.videoPlayerPreview?.preferredTransform {
          self?.updateRotation(FilterVideoRotation(preferredTransform: transform))
        }
        try self?.videoPlayerPreview?.start()
        guard !Task.isCancelled else { return }
        self?.isPreviewActive = true
      } catch {
        guard !Task.isCancelled else { return }
      }
    }
  }

  /// Pause the live preview during export so it stops feeding the shared filter engine.
  /// Covers BOTH the video player and the photo render loop: the export kernel must own
  /// the global `handleBuffer` exclusively (`getCaputureBuffer` also early-returns while
  /// `isExportPaused`, but stopping the photo DisplayLink avoids wasted per-tick work).
  func pauseForExport() {
    isExportPaused = true
    videoPlayerPreview?.pause()
    photoDisplayLinkController?.stop()
    photoDisplayLinkController = nil
  }

  /// Resume the live preview after export finishes (success, failure or cancel).
  func resumeAfterExport() {
    isExportPaused = false
    isProcessingFrame = false
    pendingBuffer = nil
    videoPlayerPreview?.resume()
    if currentSource == .photo {
      startPhotoRenderLoop()
    }
  }

  func stopVideoMode() {
    loadVideoTask?.cancel()
    videoPlayerPreview?.stopSync()
    currentVideoURL = nil
    currentSource = .camera
    isPreviewActive = false
  }
  
  // MARK: - Photo Render Loop
  
  private func startPhotoRenderLoop() {
    guard photoDisplayLinkController == nil else { return }
    
    let controller = DisplayLinkController(target: self, selector: #selector(photoFrameTick))
    controller.start()
    photoDisplayLinkController = controller
  }
  
  @objc private func photoFrameTick() {
    autoreleasepool {
      guard currentSource == .photo else { return }
      guard let image = previewImage ?? currentImage else { return }

      guard let pixelBuffer = createPixelBuffer(from: image) else { return }

#if DEBUG
//    pixelBuffer.logBufferFormat()
#else

#endif

      getCaputureBuffer(buffer: pixelBuffer, rotation: _currentRotation)
    }
  }
  
  // MARK: - Rotation Control

  func updateRotation(_ rotation: FilterVideoRotation) {
    _currentRotation = rotation
    filterMTKView?.setRotation(_currentRotation)
  }

  func rotatePreview() {
    _currentRotation = _currentRotation.next()
    // Preview rotation is geometric (layer transform), decoupled from gpupixel.
    filterMTKView?.setRotation(_currentRotation)
  }

  /// Toggle the horizontal flip (顶栏「翻转」) for photo/video sources. Purely geometric —
  /// applied instantly on the preview layer (no camera-switch state machine, so no ~1s
  /// delay) and independent of the effect engine, so it never clobbers a selected 特效.
  func toggleFlip() {
    isFlipped.toggle()
    filterMTKView?.setMirrored(isFlipped)
  }

  func rotateTo(_ rotation: FilterVideoRotation) {
    _currentRotation = rotation
    filterMTKView?.setRotation(_currentRotation)
  }

  
  // MARK: - Virtual Background
  
  func configureVirtualBackground(mode: VirtualBackgroundMode) {
    virtualBackgroundFeature.configure(mode: mode)
  }
  
  // MARK: - Photo Capture
  
  /// Capture the current photo through the SAME warm preview pipeline the user is looking
  /// at (VB → beauty), baking the user rotation into the saved image as orientation
  /// metadata. Reuses `getCaputureBuffer` rather than spinning up a separate cold filter
  /// pass — a cold single-shot returns a black frame, which is exactly what we avoid here.
  ///
  /// - `.p1080`: the preview loop is already feeding the ≤1080 `previewImage` through the
  ///   warm pipeline, so we simply grab the next processed frame. No extra processing.
  /// - `.original`: feed the full-resolution `currentImage` through the same warm pipeline
  ///   once (discarding a couple of size-change warm-up frames), then save at full size.
  func capturePhoto(resolution: PhotoExportResolution = .original) {
    guard !isCapturing else { return }

    // Live camera has no `currentImage` (frames stream in from `LocalPreviewView`), so the
    // `currentImage`-based full-res / warm-frame paths don't apply. Grab the next already-
    // processed preview frame instead. `resolution` is meaningless for a single-size camera
    // frame and is ignored here.
    if currentSource == .camera {
      isCapturing = true
      pendingCaptureOrientation = _currentRotation.imageOrientation(flipped: isFlipped)
      fullResCaptureBuffer = nil
      fullResPrimeRemaining = 0
      savePhotoOnNextFrame = true
      return
    }

    guard currentImage != nil else {
      captureError = "Failed to prepare image for capture"
      SVProgressHUD.showError(withStatus: "保存失败")
      return
    }
    isCapturing = true
    // Bake rotation + user flip into the saved photo's orientation metadata (no pixel
    // re-render), matching the preview layer (WYSIWYG).
    pendingCaptureOrientation = _currentRotation.imageOrientation(flipped: isFlipped)

    switch resolution {
    case .p1080:
      // Grab the next frame the warm preview loop already produces.
      fullResCaptureBuffer = nil
      fullResPrimeRemaining = 0
      savePhotoOnNextFrame = true
    case .original:
      captureFullResolution()
    }
  }

  /// Feed the full-resolution source image through the warm pipeline for `.original`.
  private func captureFullResolution() {
    guard let full = currentImage, let src = createPixelBuffer(from: full) else {
      isCapturing = false
      captureError = "Failed to prepare image for capture"
      SVProgressHUD.showError(withStatus: "保存失败")
      return
    }
    // Stop the ≤1080 preview loop so its frames stop interleaving on the shared engine.
    photoDisplayLinkController?.stop()
    photoDisplayLinkController = nil

    fullResCaptureBuffer = src
    fullResPrimeRemaining = Self.fullResPrimeFrames
    savePhotoOnNextFrame = true
    feedFullResFrame()
  }

  private func feedFullResFrame() {
    guard let src = fullResCaptureBuffer else { return }
    getCaputureBuffer(buffer: src, rotation: _currentRotation)
  }

  /// Build a `UIImage` from a processed buffer, baking rotation as orientation metadata
  /// (no pixel re-render). Matches the preview layer's rotation convention.
  private func makeImage(from pixelBuffer: CVPixelBuffer, orientation: UIImage.Orientation) -> UIImage? {
    let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
    let context = CIContext()
    guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return nil }
    return UIImage(cgImage: cgImage, scale: 1.0, orientation: orientation)
  }

  /// Called on the main actor from `updateMetalShowFrame` for every processed preview
  /// frame. When a capture is armed, discards full-resolution warm-up frames, then saves.
  private func processCapturedFrame(buffer: CVPixelBuffer) {
    guard savePhotoOnNextFrame else { return }

    // Full-resolution path: drop warm-up frames emitted right after the input-size change.
    if fullResPrimeRemaining > 0 {
      fullResPrimeRemaining -= 1
      feedFullResFrame()
      return
    }

    savePhotoOnNextFrame = false
    let wasFullRes = fullResCaptureBuffer != nil
    fullResCaptureBuffer = nil
    let orientation = pendingCaptureOrientation

    defer {
      // Restart the preview loop we stopped for the full-resolution single feed.
      if wasFullRes { startPhotoRenderLoop() }
    }

    guard let image = makeImage(from: buffer, orientation: orientation) else {
      captureError = "Failed to create image from buffer"
      isCapturing = false
      SVProgressHUD.showError(withStatus: "保存失败")
      return
    }

    capturedImage = image
    saveToPhotoLibrary(image)
    onFrameCaptured?(buffer)
    isCapturing = false
  }
  
  // MARK: - Image Conversion
  
  private func createImage(from pixelBuffer: CVPixelBuffer) -> UIImage? {
    let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
    let context = CIContext()
    guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return nil }
    
    return UIImage(cgImage: cgImage)
  }
  
  // MARK: - Image Downsampling
  
  private func downsampleImage(_ image: UIImage, maxDimension: CGFloat) -> UIImage? {
    let size = image.size
    
    // Skip downsampling if image is already small enough
    if size.width <= maxDimension && size.height <= maxDimension {
      return image
    }
    
    let scale = min(maxDimension / size.width, maxDimension / size.height)
    let newSize = CGSize(width: size.width * scale, height: size.height * scale)
    
    UIGraphicsBeginImageContextWithOptions(newSize, true, image.scale)
    image.draw(in: CGRect(origin: .zero, size: newSize))
    let resizedImage = UIGraphicsGetImageFromCurrentImageContext()
    UIGraphicsEndImageContext()
    
    return resizedImage
  }
  
  // MARK: - UIImage to CVPixelBuffer Conversion
  
  private lazy var ciContext = CIContext()

  private func createPixelBuffer(from image: UIImage) -> CVPixelBuffer? {
      guard let cgImage = image.cgImage else { return nil }
      
      // 和 RoomVirtualBackground 一致：用 CIImage
      let ciImage = CIImage(cgImage: cgImage)
      
      var pixelBuffer: CVPixelBuffer?
      let attrs: [String: Any] = [
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
          kCVPixelBufferWidthKey as String: Int(ciImage.extent.width),
          kCVPixelBufferHeightKey as String: Int(ciImage.extent.height),
          kCVPixelBufferMetalCompatibilityKey as String: true
      ]
      
      CVPixelBufferCreate(kCFAllocatorDefault,
                          Int(ciImage.extent.width),
                          Int(ciImage.extent.height),
                          kCVPixelFormatType_32BGRA,
                          attrs as CFDictionary,
                          &pixelBuffer)
      
      guard let buffer = pixelBuffer else { return nil }
      
      // 和 RoomVirtualBackground 一致：用 ciContext.render
      ciContext.render(ciImage, to: buffer)
      return buffer
  }
  
  // MARK: - Unified handleBuffer Callback
  
  private func setupHandleBufferCallback() {
    FilterEngine.engine.filterHandle.handleBuffer = { [weak self] tuple in
      let (buffer, _) = tuple
      
      // Rotation is owned by `_currentRotation` (driven by user rotation) and applied
      // geometrically on the preview layer. Do NOT let the engine echo overwrite it.
      Task { @MainActor in
        self?.updateMetalShowFrame(buffer: buffer)
      }
    }
  }
  
  // MARK: - Photo Library
  
  private func saveToPhotoLibrary(_ image: UIImage) {
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
      guard status == .authorized || status == .limited else {
        Task { @MainActor [weak self] in
          self?.captureError = "Photo library access denied"
          SVProgressHUD.showError(withStatus: "保存失败")
        }
        return
      }
      
      PHPhotoLibrary.shared().performChanges {
        PHAssetChangeRequest.creationRequestForAsset(from: image)
      } completionHandler: { success, error in
        Task { @MainActor [weak self] in
          if success {
            SVProgressHUD.showSuccess(withStatus: "保存成功")
          } else {
            self?.captureError = error?.localizedDescription ?? "Failed to save photo"
            SVProgressHUD.showError(withStatus: "保存失败")
          }
        }
      }
    }
  }
  
  // MARK: - Cleanup

  func cleanup() {
    photoDisplayLinkController?.stop()
    photoDisplayLinkController = nil

    virtualBackgroundFeature.cleanup()
    FilterMTKViewManager.shared.forceCleanup()

    loadVideoTask?.cancel()
    videoPlayerPreview?.stopSync()

    previewView?.stop()
    previewView = nil

    currentImage = nil
    previewImage = nil
    currentVideoURL = nil
    isPreviewActive = false
    currentSource = .camera
    isProcessingFrame = false
    pendingBuffer = nil
  }
  
  // MARK: - Reset
  
  func reset() {
    capturedImage = nil
    captureError = nil
    isCapturing = false
    savePhotoOnNextFrame = false
  }
}

// MARK: - BeautyPreviewBridge

extension LBMediaController: BeautyPreviewBridge {}

// MARK: - LBCameraSourceDelegate

extension LBMediaController: LBCameraSourceDelegate {
  
  nonisolated func getCaputureBuffer(buffer: CVPixelBuffer, rotation: FilterVideoRotation) {
    Task { @MainActor [weak self] in
      guard let self else { return }

      // Camera-switch completion detection. Evaluate the gap against the PREVIOUS frame's
      // timestamp BEFORE updating `lastFrameTime`, so a resumed stream (large gap) is not
      // misattributed to the outgoing camera's trailing frame.
      let now = CACurrentMediaTime()
      self.completeFlipIfReady(now: now)
      self.lastFrameTime = now

      // During export the export pipeline owns the filter engine exclusively.
      guard !self.isExportPaused else { return }

      // No effect stage active → display the raw frame directly. This is cheap and stays
      // on the main thread; no backpressure needed.
      guard self.isEffectStageActive() else {
        self.updateMetalShowFrame(buffer: buffer)
        return
      }

      // Backpressure with coalescing: while a previous frame is still being processed,
      // keep only the newest frame as `pendingBuffer` (latest-wins) and return. It is
      // submitted the instant the in-flight frame finishes, so the GL worker never idles.
      guard !self.isProcessingFrame else {
        self.pendingBuffer = buffer
        return
      }

      self.submitFrameForProcessing(buffer)
    }
  }

  /// Whether any effect stage (virtual background or beauty/sticker) is active and thus
  /// requires the frame to go through the (heavy) GL pipeline.
  @MainActor
  private func isEffectStageActive() -> Bool {
    let vbEnabled = FilterEngine.engine.filter.virtualBackground.enable
    let beautyEnabled = FilterEngine.engine.filter.enable
    let vbIsNone: Bool = {
      switch FilterEngine.engine.filter.virtualBackground.value {
      case .none: return true
      default:    return false
      }
    }()
    return (vbEnabled && !vbIsNone) || beautyEnabled
  }

  /// Submit one frame through the effect pipeline off the main thread. Effect flags are
  /// re-read here (not captured at arrival) so a frame drained from `pendingBuffer`
  /// reflects the current filter state. `isProcessingFrame` is set here and cleared in
  /// `finishProcessing` once the (synchronous, blocking) `process()` returns.
  @MainActor
  private func submitFrameForProcessing(_ buffer: CVPixelBuffer) {
    let vbEnabled = FilterEngine.engine.filter.virtualBackground.enable
    let beautyEnabled = FilterEngine.engine.filter.enable
    let vbIsNone: Bool = {
      switch FilterEngine.engine.filter.virtualBackground.value {
      case .none: return true
      default:    return false
      }
    }()
    let vbActive = vbEnabled && !vbIsNone

    // Effect turned off while this frame was pending → just display it and keep draining.
    guard vbActive || beautyEnabled else {
      self.updateMetalShowFrame(buffer: buffer)
      self.finishProcessing()
      return
    }

    self.isProcessingFrame = true

    // Capture main-actor collaborators into locals so the background closure never
    // touches main-isolated state directly (it hops back via `Task { @MainActor }`).
    let queue = self.processQueue
    let vbFeature = self.virtualBackgroundFeature

    // Rotation is handled geometrically by the preview layer, so pixels are always
    // processed in natural orientation (.rotation0). This decouples rotation from
    // gpupixel: rotating no longer forces a redundant process() pass.
    //
    // The heavy stage runs OFF the main thread. `FilterEngine.filterHandle.process` is
    // synchronous (it blocks the caller until the GL render completes), so running it
    // here keeps that blocking wait off the main thread. `buffer` is retained by this
    // closure for the whole call, so the SDK can safely read its pixels.
    queue.async { [weak self] in
      if vbActive {
        vbFeature.process(buffer: buffer) { processed in
          let afterVB = processed ?? buffer
          if beautyEnabled {
            let t0 = CACurrentMediaTime()
            FilterEngine.engine.filterHandle.process(buffer: afterVB, rotaion: .rotation0)
            self?.reportProcessDurationAndFinish(since: t0)
          } else {
            Task { @MainActor in
              self?.updateMetalShowFrame(buffer: afterVB)
              self?.finishProcessing()
            }
          }
        }
      } else {
        let t0 = CACurrentMediaTime()
        FilterEngine.engine.filterHandle.process(buffer: buffer, rotaion: .rotation0)
        self?.reportProcessDurationAndFinish(since: t0)
      }
    }
  }

  /// Called on the main actor when the in-flight frame completes. If a newer frame was
  /// coalesced meanwhile, submit it immediately (keeping the pipeline saturated);
  /// otherwise clear the in-flight flag.
  @MainActor
  private func finishProcessing() {
    if let next = pendingBuffer {
      pendingBuffer = nil
      submitFrameForProcessing(next)
    } else {
      isProcessingFrame = false
    }
  }

  /// Log the averaged blocking `process()` duration (the throughput ceiling ≈ 1000/avg
  /// fps) then hop to the main actor to drive the next frame.
  nonisolated private func reportProcessDurationAndFinish(since t0: CFTimeInterval) {
    let ms = (CACurrentMediaTime() - t0) * 1000.0
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.processMsAccum += ms
      self.processFrameCount += 1
      if self.processFrameCount >= 30 {
        let avg = self.processMsAccum / Double(self.processFrameCount)
        print(String(format: "[PreviewPerf] process avg=%.1fms over %d frames (~%.0f fps ceiling)",
                     avg, self.processFrameCount, 1000.0 / max(avg, 0.001)))
        self.processMsAccum = 0
        self.processFrameCount = 0
      }
      self.finishProcessing()
    }
  }
  
  func updateMetalShowFrame(buffer: CVPixelBuffer) -> Void {
    self.filterMTKView?.updateFrame(with: buffer)
    self.processCapturedFrame(buffer: buffer)
  }

}

// MARK: - VideoPlayerPreviewDelegate

extension LBMediaController: VideoPlayerPreviewDelegate {

  func videoPreviewReader(_ reader: VideoPlayerPreview, didOutputFrame buffer: CVPixelBuffer, at time: CMTime) {
    getCaputureBuffer(buffer: buffer, rotation: _currentRotation)
  }

  func videoPreviewReaderDidFinishPlaying(_ reader: VideoPlayerPreview) {
    print("[VideoDebug] Video playback finished")
  }

  func videoPreviewReader(_ reader: VideoPlayerPreview, didEncounterError error: Error) {
    print("[VideoDebug] VideoPlayerPreview error: \(error)")
  }
}
