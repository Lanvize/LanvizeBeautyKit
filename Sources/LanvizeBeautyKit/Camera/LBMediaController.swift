import UIKit
import AVFoundation
import Photos
import CoreMedia
import CoreVideo
import QuartzCore
internal import gpupixel
import Combine
import LanvizeVideoCore
import LanvizeGLBeauty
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
  
  // MARK: - MetalPreviewView (统一管理)
  
  private(set) var filterMTKView: MetalPreviewView?
  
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

  // MARK: - Private Properties
  
  private var savePhotoOnNextFrame: Bool = false
  /// Orientation to bake into the photo being captured (from `_currentRotation`).
  private var pendingCaptureOrientation: UIImage.Orientation = .up
  private var cancellables = Set<AnyCancellable>()
  /// 虚拟背景形态归 `GLBeautyPipeline` 持有（导出与预览共用同一条链，因而天然同步）。
  /// 本类只留「当前是否启用」，因为逐帧门控要读它，而读全局单例的锁会进热路径。
  private(set) var virtualBackgroundMode: VirtualBackgroundMode = .none

  // MARK: - Preview Frame Processing (off-main)

  /// Dedicated serial queue that drives the blocking `FilterEngine.filterHandle.process`
  /// off the main thread. The SDK's `process()` synchronously blocks its caller until the
  /// GL render finishes (see `SyncRunWithContext` / `future.wait()` in gpupixel); running
  /// it on the main actor froze the UI whenever a heavy (animated/gif) sticker pushed a
  /// single frame's render past the frame budget.
  private let processQueue = DispatchQueue(label: "com.lanjingbeauty.preview.process",
                                           qos: .userInitiated)

  /// 帧调度：单帧在途 + latest-wins 合并 + off-main 派发。
  ///
  /// 这套逻辑原先由本类的三个字段（在途标志、pending 帧、pending 帧的摄像头）手工维护。
  /// 移入 `FrameIngress` 的收益不只是行数：那三个字段必须两两保持一致，而「帧换了、
  /// 伴随信息没换」这类错配无法在真机之外复现，也就无法测试。现在帧与其伴随信息
  /// 一同被合并，错配在结构上不可能发生，且调度语义有独立测试覆盖。
  private lazy var frameIngress: FrameIngress = {
    let ingress = FrameIngress(processQueue: processQueue)
    ingress.stage = makePreviewStage()
    return ingress
  }()

  /// 随帧走的伴随信息。
  ///
  /// 效果开关在**提交时**（主线程）快照，而非在阶段里读取：阶段跑在 `processQueue` 上，
  /// 从那里读主线程隔离的 `FilterEngine` 状态是数据竞争。快照随帧被合并，
  /// 因此被留下的那帧用的一定是它自己的快照。
  private struct PreviewFrameContext {
    let framePosition: AVCaptureDevice.Position?
    let vbActive: Bool
    let beautyEnabled: Bool
    let mayDownscale: Bool
  }

  // Preview processing-time instrumentation (averaged log every N frames).
  private var processMsAccum: Double = 0
  private var processFrameCount: Int = 0

  // MARK: - Motion-Adaptive Preview Resolution

  /// Detects device motion to drive the adaptive-resolution decision (STILL → full-res,
  /// MOVING → downscaled). See `PreviewMotionAdaptiveResolution.swift`.
  private let motionController = PreviewMotionController(config: .default)
  /// Off-main BGRA downscaler (invoked on `processQueue`), recycling buffers via a pool.
  private let motionDownscaler = BGRADownscaler()
  /// Longest side (px) to cap MOVING frames to; mirrors `motionController.config`.
  private var motionMovingLongSide: Int { motionController.config.movingLongSide }
  /// Whether adaptive downscaling may apply to the frame about to be submitted: feature on,
  /// live camera source, and the device currently moving. The camera capture path is
  /// deliberately NOT special-cased here: for WYSIWYG we save exactly the frame on screen,
  /// so the armed-capture frame must follow the SAME motion-based downscale as the preview.
  /// Special-casing capture to full-res would switch the beauty engine's input resolution at
  /// the moment of capture (a size change that makes gpupixel re-lock the face and emit a
  /// near-passthrough frame → the saved photo loses all beauty). Photo/video sources are
  /// excluded by `currentSource == .camera` and always stay full-res.
  private var shouldDownscaleCurrentFrame: Bool {
    motionController.config.enabled
      && currentSource == .camera
      && motionController.isMoving
  }
  
  // MARK: - Camera Flip

  /// Debounce for the heavy `AVCaptureSession` reconfigure. Rapid taps can no longer
  /// desync app state from the real camera — the mirror now follows each *displayed*
  /// frame's true `cameraPosition` (see `applyCameraMirrorIfNeeded`), so ground truth is
  /// per-frame. This guard only avoids queuing wasteful back-to-back reconfigures.
  private var lastSwitchRequestTime: CFTimeInterval = 0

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
      motionController.stop()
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
  /// Debounce window (seconds) for front/back flips, sized to the ~200–500ms capture
  /// reconfigure so a second tap doesn't queue a redundant reconfigure.
  private static let switchDebounce: CFTimeInterval = 0.5
  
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
  
  func attachFilterMTKView(_ mtkView: MetalPreviewView) {
    self.filterMTKView = mtkView

    // Resume rendering in case view was paused from previous cleanup
    mtkView.resume()
    // Reflect the current source-of-truth rotation onto the preview layer.
    mtkView.setRotation(_currentRotation)

    // Front camera previews mirrored (selfie/mirror view, like the system camera); back camera
    // previews un-mirrored. The mirror is expressed geometrically (layer transform) and flows
    // through capture/export via `isFlipped` too, so preview == saved photo/export (WYSIWYG).
    // 走统一入口：同时同步显示镜像与贴纸补偿，`isFlipped` 保持为镜像单一真相源。
    isFlipped = baselineMirror(for: cameraPosition)
    applyEffectiveMirror(isFlipped)
  }
  
  // MARK: - Preview Control (Camera Mode)
  
  func attachToPreview(_ previewView: LBCameraSource) {
    self.previewView = previewView
    previewView.delegate = self
    previewView.videoContentMode = .scaleAspectFill
  }
  
  func startCameraPreview() {
    print("🔴[FLASH] ===== startCameraPreview() 起点 t=\(String(format: "%.3f", CACurrentMediaTime())) cameraPos=\(cameraPosition == .front ? "front" : "back")")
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

    // Re-assert the camera mirror baseline on every entry (`forceCleanup()` resets the layer's
    // mirror flag): front mirrors (selfie view), back doesn't. `isFlipped` is the single source
    // of truth that drives preview + photo (EXIF) + export (container transform) together, so
    // preview == saved photo/export (WYSIWYG). Mirror stays geometric (never baked into pixels).
    isFlipped = baselineMirror(for: cameraPosition)
    applyEffectiveMirror(isFlipped)
    reassertVirtualBackground()
    // 旧帧属于切换前的配置，处理完也不该出画。
    frameIngress.reset()
    previewView?.start()
    // Motion-adaptive preview resolution only applies to the live camera path.
    motionController.start()
    isPreviewActive = true
    
  }
  
    func stopPreview() {
    releaseVirtualBackground()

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
    motionController.stop()
    isPreviewActive = false
    frameIngress.reset()

    // 复位主贴纸镜像补偿：引擎为常驻单例、`disableSticker()` 不碰补偿标志，若留残 true 会串到
    // 同进程后续的实时音视频（QuickVO）主输出，使远端贴纸反向。退出预览必须显式清零。
    FilterEngine.engine.filterHandle.setStickerMirrorCompensation(false)
  }
  
  func switchCamera() {
    // No state machine needed for correctness anymore: the mirror follows each displayed
    // frame's true `cameraPosition` (delivered per-frame by `LBCameraSource`), so even a
    // dropped/duplicated toggle can never desync the mirror from the actual sensor. This
    // debounce only prevents queuing a wasteful second reconfigure on rapid taps.
    guard let previewView else { return }
    let now = CACurrentMediaTime()
    guard now - lastSwitchRequestTime > Self.switchDebounce else { return }
    lastSwitchRequestTime = now
    previewView.switchCamera()

    #if DEBUG
    print("[LBMediaController] switchCamera() → toggle requested")
    #endif
  }

  /// Re-applies the mirror baseline for a camera frame **at the moment it is displayed**,
  /// keyed on that frame's true source camera. Called from `updateMetalShowFrame` right
  /// before enqueue, so the geometric mirror flips on the exact same frame the sensor
  /// content changes — regardless of effect-pipeline latency — killing the "mirror first,
  /// camera switches later" artifact. No-ops on non-camera sources (`position == nil`) and
  /// when the position is unchanged (avoids spamming the layer transform every frame).
  private func applyCameraMirrorIfNeeded(for position: AVCaptureDevice.Position?) {
    guard let position, position != cameraPosition else { return }
    cameraPosition = position
    // Front previews mirrored (selfie view), back un-mirrored. `isFlipped` carries the same
    // mirror into capture/export so preview == saved photo/export (WYSIWYG).
    // 同一处同步显示镜像与贴纸补偿，避免切前后摄时二者错开 1 帧导致单帧文字反向。
    isFlipped = baselineMirror(for: position)
    applyEffectiveMirror(isFlipped)

    #if DEBUG
    print("[LBMediaController] mirror synced at display → cameraPosition: \(position == .front ? "front" : "back"), mirrored: \(isFlipped)")
    #endif
  }

  /// Mirror baseline for a camera position: the front camera previews mirrored (selfie/mirror
  /// view, matching the system camera) while the back camera previews un-mirrored (true view).
  /// The value feeds `isFlipped`, so the same mirror applies to preview, photo (EXIF) and video
  /// export (container transform) — keeping them WYSIWYG. Mirror is never baked into pixels.
  private func baselineMirror(for position: AVCaptureDevice.Position) -> Bool {
    position == .front
  }

  /// 统一镜像入口：显示层几何镜像与引擎贴纸「镜像补偿」恒定同步。
  ///
  /// 编辑器采用「变换式镜像（transform-based WYSIWYG）」——引擎始终产出未镜像像素，镜像仅由
  /// 显示层（`setMirrored`）、拍照（EXIF orientation）、导出（容器 transform）以几何变换表达，
  /// `isFlipped` 是三者的单一真相源。但贴纸精灵被引擎烘焙进「未镜像像素」，输出侧翻转整帧时精灵
  /// 文字随之反向。故对主贴纸做等量补偿（`setStickerMirrorCompensation`）：镜像态下预翻转精灵，
  /// 使输出层翻转后文字仍可读。二者必须由同一 `flipped` 驱动，否则会出现「显示翻了但精灵没补偿」
  /// （或反之）的错位。所有改变镜像态的点都走此入口。
  private func applyEffectiveMirror(_ flipped: Bool) {
    filterMTKView?.setMirrored(flipped)
    FilterEngine.engine.filterHandle.setStickerMirrorCompensation(flipped)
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
    applyEffectiveMirror(false)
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
    applyEffectiveMirror(false)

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
    // 导出期间引擎被独占，此刻残留的在途/pending 帧一概作废。
    frameIngress.reset()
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

      ingestBuffer(pixelBuffer, rotation: _currentRotation, framePosition: nil)
    }
  }
  
  // MARK: - Rotation Control

  /// The single entry point that mutates `_currentRotation`. ALL rotation changes
  /// (user rotate, programmatic `rotateTo`, source-orientation seed) funnel through here so
  /// the effect-mirror axis can never diverge from the rotation — the invariant that keeps
  /// export WYSIWYG (see fix-effect-mirror-rotation-axis).
  func updateRotation(_ rotation: FilterVideoRotation) {
    _currentRotation = rotation
    // Preview rotation is geometric (layer transform), decoupled from gpupixel.
    filterMTKView?.setRotation(_currentRotation)
    syncMirrorEffectAxisIfActive()
  }

  func rotatePreview() {
    updateRotation(_currentRotation.next())
  }

  /// Toggle the horizontal flip (顶栏「翻转」) for photo/video sources. Purely geometric —
  /// applied instantly on the preview layer (no camera-switch state machine, so no ~1s
  /// delay) and independent of the effect engine, so it never clobbers a selected 特效.
  func toggleFlip() {
    isFlipped.toggle()
    applyEffectiveMirror(isFlipped)
  }

  func rotateTo(_ rotation: FilterVideoRotation) {
    updateRotation(rotation)
  }

  /// Invariant: while the 特效「镜像」(SDK `.Flip`) effect is active, the engine's mirror axis
  /// flags MUST equal `f(_currentRotation)`. Called from the single rotation setter so every
  /// rotation change re-derives the axis — keeping the mirror horizontal on screen at all
  /// rotations and keeping export identical to preview. No-op when mirror is not active.
  private func syncMirrorEffectAxisIfActive() {
    guard FilterEngine.engine.filter.effect.value == .Flip else { return }
    let axis = _currentRotation.mirrorEffectAxisFlags
    FilterEngine.engine.filter.effect.setParam(key: .flipFlag, value: axis.flipX)
    FilterEngine.engine.filter.effect.setParam(key: .flipYFlag, value: axis.flipY)
  }

  
  // MARK: - Virtual Background
  
  func configureVirtualBackground(mode: VirtualBackgroundMode) {
    virtualBackgroundMode = mode
    // 两条链路各推一份，而不是按当前 `VideoPipeline.mode` 只推一边：开关可以在配置之后
    // 才被拨动，那时没有人会回来补推。`.none` 不会构造 CoreImage 那份实例。
    GLBeautyPipeline.shared.setVirtualBackground(mode.pipelineStyle)
    LegacyVirtualBackground.configure(mode: mode)
  }

  /// 入场时把虚拟背景压回本控制器自己的值，不指望上一个宿主清理。
  ///
  /// 形态在进程级的 `GLBeautyPipeline` 上，而逐帧门控读的是同样进程级的
  /// `FilterEngine.engine.filter.virtualBackground`。音视频侧那份
  /// `RoomVideoBufferProcessor` 由 `SharedMediaEngine` 建一次后永久缓存
  /// （`release()` 只 `stopCapture()`、不置 nil），它的 deinit 与进程同寿、
  /// 一次都不会跑——不在这里断言，编辑器就会带着上一通电话的背景出画。
  ///
  /// 本控制器已有选择时（如从视频源切到相机源）只重推自己的值，不清空，
  /// 否则会把用户当前的选择一并抹掉。
  private func reassertVirtualBackground() {
    guard virtualBackgroundMode == .none else {
      GLBeautyPipeline.shared.setVirtualBackground(virtualBackgroundMode.pipelineStyle)
      LegacyVirtualBackground.configure(mode: virtualBackgroundMode)
      return
    }
    // 虚拟背景不持久化（选择驱动，非开关驱动），故「本控制器为 .none」等价于
    // 「本会话尚未选过」，此时引擎侧的任何残留都是别人留下的。
    let engineConfig = FilterEngine.engine.filter.virtualBackground
    engineConfig.enable = false
    engineConfig.value = .none
    releaseVirtualBackground()
  }

  /// 退出预览/清理时释放虚拟背景。
  ///
  /// 只摘形态，不 `teardown()` 整条链：导出与预览共用同一个 `GLBeautyPipeline`，
  /// 而导出恰恰是在预览停下之后才开始的——在这里拆掉 GPU 上下文会让导出的第一帧
  /// 重建一遍全部资源。
  private func releaseVirtualBackground() {
    virtualBackgroundMode = .none
    GLBeautyPipeline.shared.setVirtualBackground(nil)
    LegacyVirtualBackground.release()
  }
  
  // MARK: - Photo Capture
  
  /// Capture the current photo through the SAME warm preview pipeline the user is looking
  /// at (VB → beauty), baking the user rotation into the saved image as orientation
  /// metadata. Reuses the already-processed preview frame rather than spinning up a separate
  /// cold filter pass — a cold single-shot returns a black frame, which we avoid here.
  ///
  /// WYSIWYG for every source: save the next processed preview frame exactly as shown. We
  /// deliberately never re-feed a different-resolution source (e.g. the full-resolution
  /// original image or a `forceStill` full-res camera frame). Switching the beauty engine's
  /// input size makes gpupixel rebuild textures and re-lock the face / rebind stickers &
  /// filters across the change; those effects only recover a few frames later, so a single
  /// grabbed frame right after a size change would lose them. Keeping the current preview
  /// resolution (camera: ≤1280 while moving / full while still; photo: the ≤1080
  /// `previewImage`) means no size change — the saved photo matches the preview
  /// effect-for-effect (beauty, sticker, filter).
  func capturePhoto() {
    guard !isCapturing else { return }

    // Imported photo needs a loaded source image; live camera streams frames in and has none.
    if currentSource == .photo, currentImage == nil {
      captureError = "Failed to prepare image for capture"
      SVProgressHUD.showError(withStatus: "保存失败")
      return
    }

    isCapturing = true
    // Bake rotation + user flip into the saved photo's orientation metadata (no pixel
    // re-render), matching the preview layer (WYSIWYG).
    pendingCaptureOrientation = _currentRotation.imageOrientation(flipped: isFlipped)
    savePhotoOnNextFrame = true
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
  /// frame. When a capture is armed, saves the next frame exactly as shown (WYSIWYG).
  private func processCapturedFrame(buffer: CVPixelBuffer) {
    guard savePhotoOnNextFrame else { return }

    savePhotoOnNextFrame = false
    let orientation = pendingCaptureOrientation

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
          kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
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

    releaseVirtualBackground()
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
    frameIngress.reset()

    // 见 stopPreview：清理编辑器资源时必须复位贴纸镜像补偿，杜绝串到实时音视频侧。
    FilterEngine.engine.filterHandle.setStickerMirrorCompensation(false)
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
  
  nonisolated func getCaputureBuffer(buffer: CVPixelBuffer, rotation: FilterVideoRotation, cameraPosition: AVCaptureDevice.Position) {
    ingestBuffer(buffer, rotation: rotation, framePosition: cameraPosition)
  }

  /// Shared ingestion for every preview source. `framePosition` carries the true source
  /// camera for LIVE camera frames (so the mirror can be re-applied on the exact frame that
  /// reaches the screen) and is `nil` for photo/video sources (mirror there is user-driven
  /// via `toggleFlip`, not camera-driven).
  nonisolated private func ingestBuffer(_ buffer: CVPixelBuffer,
                                        rotation: FilterVideoRotation,
                                        framePosition: AVCaptureDevice.Position?) {
    Task { @MainActor [weak self] in
      guard let self else { return }

      // During export the export pipeline owns the filter engine exclusively.
      guard !self.isExportPaused else { return }

      // Feed the optional frame-diff motion detector for the live camera path (no-op unless
      // enhancements are enabled). Runs before backpressure so motion tracks every frame.
      if self.currentSource == .camera {
        self.motionController.ingestFrameLuma(buffer)
      }

      // No effect stage active → display the raw frame directly. This is cheap and stays
      // on the main thread; no backpressure needed.
      guard self.isEffectStageActive() else {
        self.updateMetalShowFrame(buffer: buffer, framePosition: framePosition)
        return
      }

      self.frameIngress.submit(pixelBuffer: buffer,
                               metadata: self.makeIngestMetadata(),
                               context: self.makeFrameContext(framePosition: framePosition))
    }
  }

  /// 快照当前效果开关与降采样决定，连同来源摄像头一起随帧走。
  @MainActor
  private func makeFrameContext(framePosition: AVCaptureDevice.Position?) -> PreviewFrameContext {
    let vbEnabled = FilterEngine.engine.filter.virtualBackground.enable
    let vbIsNone: Bool = {
      switch FilterEngine.engine.filter.virtualBackground.value {
      case .none: return true
      default:    return false
      }
    }()
    return PreviewFrameContext(framePosition: framePosition,
                               vbActive: vbEnabled && !vbIsNone,
                               beautyEnabled: FilterEngine.engine.filter.enable,
                               mayDownscale: shouldDownscaleCurrentFrame)
  }

  /// 采集回调不提供 PTS，这里用宿主时钟作为**入口时刻**。
  ///
  /// 它不是采集时刻（两者差一个回调延迟），因此不可用于与采集对齐的音视频同步；
  /// 它的用途是端到端延迟测量的起点——那正需要「帧进入本管线的时刻」。
  private func makeIngestMetadata() -> VideoFrameMetadata {
    VideoFrameMetadata(timestamp: CMClockGetTime(CMClockGetHostTimeClock()),
                       colorSpace: VideoColorSpace(matrix: .bt709))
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

  /// 构造预览处理阶段。**只构造一次**，在主线程上完成。
  ///
  /// 闭包捕获的都是不可变引用（`let` 成员），因此可在 `processQueue` 上安全使用；
  /// 每帧变化的状态一律走 `PreviewFrameContext`，不从这里读主线程隔离的属性。
  @MainActor
  private func makePreviewStage() -> FrameIngress.Stage {
    let downscaler = motionDownscaler
    let longSide = motionMovingLongSide

    // 旋转由预览层几何处理，像素恒以自然朝向送入引擎（`.rotation0`）。这让旋转与
    // gpupixel 解耦：转屏不再触发一次多余的 process()。
    return { [weak self] frame, finish in
      guard let self, let context = frame.context as? PreviewFrameContext else {
        finish()
        return
      }

      // 效果在本帧排队期间被关闭 → 直接出画，不进重阶段。
      guard context.vbActive || context.beautyEnabled else {
        Task { @MainActor [weak self] in
          self?.updateMetalShowFrame(buffer: frame.pixelBuffer,
                                     framePosition: context.framePosition)
          finish()
        }
        return
      }

      // 仅在运动中降采样；失败或源已足够小时回退到原始缓冲。
      let feedBuffer = context.mayDownscale
        ? (downscaler.downscale(frame.pixelBuffer, longSide: longSide) ?? frame.pixelBuffer)
        : frame.pixelBuffer

      switch VideoPipeline.mode {
      case .texture:
        // 美颜与虚拟背景编在同一条命令缓冲里，顺序由 `GLBeautyPipeline` 固定为
        // **美颜 → VB**。反过来（VB 先跑）会让磨皮/锐化作用在用户选的背景图上，
        // 并把 mask 边缘一起磨糊——那是效果缺陷，与 GL/Metal 无关。
        let processed = self.runEffects(on: feedBuffer,
                                        beauty: context.beautyEnabled,
                                        virtualBackground: context.vbActive)
        // 产得出就交 VideoFrame 本身：它带着池租约，sink 扣到 GPU 画完才归还。
        // 只交 pixelBuffer 再包一层，新帧没有租约，原帧一释放缓冲就回池。
        if let processed {
          self.present(processed, context: context, finish: finish)
        } else {
          self.present(feedBuffer, context: context, finish: finish)
        }
      case .buffer:
        self.runLegacyEffects(on: feedBuffer, context: context, finish: finish)
      }
    }
  }

  /// 改造前的预览链：**虚拟背景 → 美颜**，与纹理链路的顺序相反。
  ///
  /// 顺序保持原样而不对齐新链路：这条分支的存在意义是取改造前的基线，改了顺序取到的
  /// 就不是基线了。两条链路的观感因此本就不同——虚拟背景开启时不能用逐像素判定差异
  /// （见 verification.md 的 G 节）。
  ///
  /// 虚拟背景是**异步**的（`RoomVirtualBackground` 派到自己的 Vision 队列），所以这里
  /// 是回调嵌套而非顺序代码。`finish()` 必须落在最内层：早于产出调用会让下一帧提前进来，
  /// 而 GL 上下文只有一个。
  nonisolated private func runLegacyEffects(on buffer: CVPixelBuffer,
                                            context: PreviewFrameContext,
                                            finish: @escaping () -> Void) {
    let runBeautyThenPresent: (CVPixelBuffer) -> Void = { [weak self] input in
      guard let self else {
        finish()
        return
      }
      guard context.beautyEnabled else {
        self.present(input, context: context, finish: finish)
        return
      }
      let t0 = CACurrentMediaTime()
      let produced = LegacyBufferBeauty.shared.run(on: input)
      self.reportProcessDuration(since: t0)
      // 交回的缓冲来自 SDK 深度 3 的环形池，隔两帧即被覆写。预览层会持有它到下一帧，
      // 正处在那个窗口的边缘——这是改造前就存在的风险，纹理链路改用调用方提供输出帧
      // 正是为了消除它。此处如实保留。
      self.present(produced ?? input, context: context, finish: finish)
    }

    guard context.vbActive, let legacy = LegacyVirtualBackground.existing else {
      runBeautyThenPresent(buffer)
      return
    }
    legacy.process(buffer: buffer) { composed in
      runBeautyThenPresent(composed ?? buffer)
    }
  }

  /// 跑一趟效果链（美颜 + 虚拟背景）。**同步阻塞**（内部 `SyncRunWithContext` →
  /// `future.wait()` 等 GL 渲染完成，其后还要等命令缓冲落地），因此必须在 `processQueue`
  /// 上调用——放在主线程会让任一重贴纸的单帧渲染直接冻住 UI。
  ///
  /// 输出帧由 `GLBeautyPipeline` 的池提供，GL 直接渲染进去，没有回读也没有拷贝。
  /// 帧的回收时机是纯 ARC，调用方想持有多久都可以。
  ///
  /// - Returns: 输出帧。`nil` 说明这一帧没能产出（授权未过、App 在后台、帧池触顶），
  ///   调用方应回退到输入帧而非停在这里——停下来就是画面冻结。
  nonisolated private func runEffects(on buffer: CVPixelBuffer,
                                      beauty: Bool,
                                      virtualBackground: Bool) -> VideoFrame? {
    let t0 = CACurrentMediaTime()
    defer { reportProcessDuration(since: t0) }
    return GLBeautyPipeline.shared.run(on: buffer,
                                       metadata: Self.previewMetadata(for: buffer),
                                       beauty: beauty,
                                       virtualBackground: virtualBackground)
  }

  /// 美颜输出帧的元数据。
  ///
  /// 时间戳留空（`.invalid`）：预览路径上它唯一的用途是端到端延迟测量的起点，
  /// 而那个起点已由 `makeIngestMetadata()` 记在输入帧上；在输出帧上再记一次宿主时钟
  /// 只会得到「处理完成时刻」，与该字段的既定语义不符。
  nonisolated private static func previewMetadata(for buffer: CVPixelBuffer) -> VideoFrameMetadata {
    VideoFrameMetadata(timestamp: .invalid, colorSpace: .read(from: buffer))
  }

  /// 出画并结束这一帧的调度。裸缓冲入口（无效果快路径、`.buffer` 回读）。
  nonisolated private func present(_ buffer: CVPixelBuffer,
                                   context: PreviewFrameContext,
                                   finish: @escaping () -> Void) {
    Task { @MainActor [weak self] in
      self?.updateMetalShowFrame(buffer: buffer, framePosition: context.framePosition)
      finish()
    }
  }

  /// 处理链产物入口：把带池租约的帧交给预览 sink。
  nonisolated private func present(_ frame: VideoFrame,
                                   context: PreviewFrameContext,
                                   finish: @escaping () -> Void) {
    Task { @MainActor [weak self] in
      self?.updateMetalShowFrame(frame: frame, framePosition: context.framePosition)
      finish()
    }
  }

  /// 记录阻塞 `process()` 的平均耗时（吞吐上限 ≈ 1000/avg fps）。
  nonisolated private func reportProcessDuration(since t0: CFTimeInterval) {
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
    }
  }
  
  func updateMetalShowFrame(buffer: CVPixelBuffer, framePosition: AVCaptureDevice.Position? = nil) {
    self.applyCameraMirrorIfNeeded(for: framePosition)
    PerformanceSampler.shared.recordDisplayedFrame(
      width: CVPixelBufferGetWidth(buffer),
      height: CVPixelBufferGetHeight(buffer),
      virtualBackground: virtualBackgroundMode != .none)
    self.filterMTKView?.updateFrame(with: buffer)
    self.processCapturedFrame(buffer: buffer)
  }

  func updateMetalShowFrame(frame: VideoFrame, framePosition: AVCaptureDevice.Position? = nil) {
    self.applyCameraMirrorIfNeeded(for: framePosition)
    PerformanceSampler.shared.recordDisplayedFrame(
      width: frame.width,
      height: frame.height,
      virtualBackground: virtualBackgroundMode != .none)
    self.filterMTKView?.updateFrame(frame)
    self.processCapturedFrame(buffer: frame.pixelBuffer)
  }

}

// MARK: - VideoPlayerPreviewDelegate

extension LBMediaController: VideoPlayerPreviewDelegate {

  func videoPreviewReader(_ reader: VideoPlayerPreview, didOutputFrame buffer: CVPixelBuffer, at time: CMTime) {
    ingestBuffer(buffer, rotation: _currentRotation, framePosition: nil)
  }

  func videoPreviewReaderDidFinishPlaying(_ reader: VideoPlayerPreview) {
    print("[VideoDebug] Video playback finished")
  }

  func videoPreviewReader(_ reader: VideoPlayerPreview, didEncounterError error: Error) {
    print("[VideoDebug] VideoPlayerPreview error: \(error)")
  }
}
