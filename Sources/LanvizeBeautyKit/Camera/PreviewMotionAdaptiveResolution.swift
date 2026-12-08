import Foundation
import CoreVideo
import CoreMotion
import Accelerate
import QuartzCore

// MARK: - Config

/// Tunable parameters for motion-adaptive preview resolution.
///
/// The preview feeds full-resolution frames into the beauty pipeline while the device is
/// still (crisp preview, no perceivable quality loss) and downscaled frames while moving
/// (faster `process()` → responsive follow; motion blur hides the resolution drop).
struct MotionAdaptiveResolutionConfig {
  /// Master switch. When false the whole feature is inert and the feed path behaves
  /// exactly as before (always full resolution).
  var enabled: Bool

  /// Gyro rotation-rate magnitude (rad/s) above which a STILL device switches to MOVING.
  /// Sized above typical hand tremor so a resting hold is not misread as motion.
  var enterThreshold: Double

  /// Gyro rotation-rate magnitude (rad/s) below which a MOVING device is eligible to
  /// return to STILL. Kept below `enterThreshold` to form a hysteresis dead-band.
  var exitThreshold: Double

  /// How long (seconds) the signal must stay below `exitThreshold` before switching back
  /// to STILL. Prevents resolution "breathing" on brief pauses mid-gesture.
  var stillHold: TimeInterval

  /// Longest side (pixels) the downscaled MOVING frame is capped to. Full-resolution
  /// frames are never upscaled; a frame already ≤ this stays untouched.
  var movingLongSide: Int

  /// Enables the optional secondary motion signals (currently: luma frame-diff), which
  /// cover the "device still, subject moving" blind spot the gyroscope can't see. When
  /// false, motion is decided by the gyroscope alone and no frame-diff cost is incurred.
  var enhancementsEnabled: Bool

  /// Side length (pixels) of the square luma thumbnail sampled per frame for frame-diff.
  var frameDiffThumbSide: Int

  /// Mean per-pixel luma difference (0–255) above which the frame-diff signal enters
  /// MOVING. The exit threshold is derived as half of this to form a dead-band.
  var frameDiffThreshold: Double

  static let `default` = MotionAdaptiveResolutionConfig(
    enabled: true,
    enterThreshold: 0.25,
    exitThreshold: 0.12,
    stillHold: 0.25,
    movingLongSide: 1280,
    enhancementsEnabled: true,
    frameDiffThumbSide: 32,
    frameDiffThreshold: 6.0
  )
}

// MARK: - Motion Controller

/// Detects device motion via the gyroscope and exposes a hysteresis-smoothed STILL/MOVING
/// state. Thread-safe: motion samples are processed on a background queue and the current
/// state is read (from the main actor) through a lock.
final class PreviewMotionController {

  private enum MotionState {
    case still
    case moving
  }

  private let motionManager = CMMotionManager()
  private let sampleQueue = OperationQueue()

  private let lock = NSLock()
  // Gyroscope-driven state (device movement).
  private var state: MotionState = .still
  private var lastAboveExitTime: TimeInterval = 0
  // Frame-diff-driven state (scene/subject movement); only used when enhancements are on.
  private var frameDiffState: MotionState = .still
  private var frameDiffLastAboveExitTime: TimeInterval = 0
  private var prevThumbnail: [UInt8]?

  var config: MotionAdaptiveResolutionConfig

  init(config: MotionAdaptiveResolutionConfig) {
    self.config = config
    sampleQueue.name = "com.lanjingbeauty.preview.motion"
    sampleQueue.maxConcurrentOperationCount = 1
  }

  /// Whether the scene is currently considered MOVING (drives the downscale decision).
  /// Combines the gyroscope signal with the optional frame-diff signal (logical OR): any
  /// source reporting motion counts as motion. Returns false when the feature is disabled.
  var isMoving: Bool {
    guard config.enabled else { return false }
    lock.lock(); defer { lock.unlock() }
    let gyroMoving = state == .moving
    let frameMoving = config.enhancementsEnabled && frameDiffState == .moving
    return gyroMoving || frameMoving
  }

  func start() {
    // Reset to a known-still baseline so a stale MOVING state can't leak across sessions.
    resetState()
    guard config.enabled, motionManager.isGyroAvailable, !motionManager.isGyroActive else { return }

    motionManager.gyroUpdateInterval = 1.0 / 60.0
    motionManager.startGyroUpdates(to: sampleQueue) { [weak self] data, _ in
      guard let self, let rate = data?.rotationRate else { return }
      let magnitude = (rate.x * rate.x + rate.y * rate.y + rate.z * rate.z).squareRoot()
      self.ingest(magnitude: magnitude, at: data!.timestamp)
    }
  }

  func stop() {
    if motionManager.isGyroActive {
      motionManager.stopGyroUpdates()
    }
    resetState()
  }

  /// Force both signals back to STILL immediately (used e.g. at photo capture so the grabbed
  /// frame is full resolution regardless of residual motion).
  func forceStill() {
    lock.lock()
    state = .still; lastAboveExitTime = 0
    frameDiffState = .still; frameDiffLastAboveExitTime = 0
    lock.unlock()
  }

  private func resetState() {
    lock.lock()
    state = .still; lastAboveExitTime = 0
    frameDiffState = .still; frameDiffLastAboveExitTime = 0
    prevThumbnail = nil
    lock.unlock()
  }

  private func ingest(magnitude: Double, at timestamp: TimeInterval) {
    lock.lock(); defer { lock.unlock() }
    switch state {
    case .still:
      if magnitude > config.enterThreshold {
        state = .moving
        lastAboveExitTime = timestamp
      }
    case .moving:
      if magnitude > config.exitThreshold {
        // Still in motion; keep resetting the "quiet since" clock.
        lastAboveExitTime = timestamp
      } else if timestamp - lastAboveExitTime >= config.stillHold {
        state = .still
      }
    }
  }

  // MARK: - Frame-diff enhancement

  /// Feeds one camera frame into the optional luma frame-diff detector. Cheap (samples a
  /// small `frameDiffThumbSide`² grid, no full-frame vImage pass). No-op unless the feature
  /// and the enhancement toggle are both enabled. Safe to call on the main actor.
  func ingestFrameLuma(_ pixelBuffer: CVPixelBuffer) {
    guard config.enabled, config.enhancementsEnabled else { return }
    let side = max(2, config.frameDiffThumbSide)
    guard let thumb = Self.sampleLumaThumbnail(pixelBuffer, side: side) else { return }
    let now = CACurrentMediaTime()

    lock.lock(); defer { lock.unlock() }
    defer { prevThumbnail = thumb }
    guard let prev = prevThumbnail, prev.count == thumb.count else { return }

    var sum = 0
    for i in 0..<thumb.count { sum += abs(Int(thumb[i]) - Int(prev[i])) }
    let meanDiff = Double(sum) / Double(thumb.count)

    // Hysteresis mirrors the gyro path: enter on the full threshold, exit only below half
    // of it and after `stillHold`, so a brief lighting flicker can't cause breathing.
    let exit = config.frameDiffThreshold * 0.5
    switch frameDiffState {
    case .still:
      if meanDiff > config.frameDiffThreshold {
        frameDiffState = .moving
        frameDiffLastAboveExitTime = now
      }
    case .moving:
      if meanDiff > exit {
        frameDiffLastAboveExitTime = now
      } else if now - frameDiffLastAboveExitTime >= config.stillHold {
        frameDiffState = .still
      }
    }
  }

  /// Samples a `side`×`side` luma grid from a BGRA pixel buffer by point-sampling (no scale
  /// pass). Returns nil for non-BGRA or unreadable buffers.
  private static func sampleLumaThumbnail(_ pb: CVPixelBuffer, side: Int) -> [UInt8]? {
    guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA else { return nil }
    let width = CVPixelBufferGetWidth(pb)
    let height = CVPixelBufferGetHeight(pb)
    guard width > 0, height > 0 else { return nil }

    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }

    let rowBytes = CVPixelBufferGetBytesPerRow(pb)
    let ptr = base.assumingMemoryBound(to: UInt8.self)
    var out = [UInt8](repeating: 0, count: side * side)
    for gy in 0..<side {
      let sy = min(height - 1, gy * height / side)
      let row = ptr + sy * rowBytes
      for gx in 0..<side {
        let sx = min(width - 1, gx * width / side)
        let p = row + sx * 4 // BGRA
        let b = Int(p[0]), g = Int(p[1]), r = Int(p[2])
        // Rec.601 luma (integer approx): 0.299R + 0.587G + 0.114B.
        out[gy * side + gx] = UInt8((r * 77 + g * 150 + b * 29) >> 8)
      }
    }
    return out
  }
}

// MARK: - BGRA Downscaler

/// Downscales a full-resolution BGRA `CVPixelBuffer` to a smaller BGRA buffer using vImage,
/// recycling destination buffers through a `CVPixelBufferPool`. Not thread-safe: call from a
/// single serial queue (the preview `processQueue`).
final class BGRADownscaler {

  private var pool: CVPixelBufferPool?
  private var poolWidth = 0
  private var poolHeight = 0

  /// Returns a downscaled copy whose longest side is capped to `longSide`, preserving aspect
  /// ratio. Returns nil on failure (caller should fall back to the original buffer). A source
  /// already within `longSide` is returned unchanged (no upscale).
  func downscale(_ src: CVPixelBuffer, longSide: Int) -> CVPixelBuffer? {
    let srcWidth = CVPixelBufferGetWidth(src)
    let srcHeight = CVPixelBufferGetHeight(src)
    guard srcWidth > 0, srcHeight > 0 else { return nil }

    let srcLong = max(srcWidth, srcHeight)
    guard srcLong > longSide else { return nil } // already small enough → keep original

    let scale = Double(longSide) / Double(srcLong)
    // Keep dimensions even to stay friendly to downstream YUV/GL assumptions.
    let dstWidth = max(2, (Int((Double(srcWidth) * scale).rounded()) / 2) * 2)
    let dstHeight = max(2, (Int((Double(srcHeight) * scale).rounded()) / 2) * 2)

    guard let dst = dequeueBuffer(width: dstWidth, height: dstHeight) else { return nil }

    CVPixelBufferLockBaseAddress(src, .readOnly)
    CVPixelBufferLockBaseAddress(dst, [])
    defer {
      CVPixelBufferUnlockBaseAddress(dst, [])
      CVPixelBufferUnlockBaseAddress(src, .readOnly)
    }

    guard let srcBase = CVPixelBufferGetBaseAddress(src),
          let dstBase = CVPixelBufferGetBaseAddress(dst) else { return nil }

    var srcBuffer = vImage_Buffer(data: srcBase,
                                  height: vImagePixelCount(srcHeight),
                                  width: vImagePixelCount(srcWidth),
                                  rowBytes: CVPixelBufferGetBytesPerRow(src))
    var dstBuffer = vImage_Buffer(data: dstBase,
                                  height: vImagePixelCount(dstHeight),
                                  width: vImagePixelCount(dstWidth),
                                  rowBytes: CVPixelBufferGetBytesPerRow(dst))

    let err = vImageScale_ARGB8888(&srcBuffer, &dstBuffer, nil, vImage_Flags(kvImageHighQualityResampling))
    return err == kvImageNoError ? dst : nil
  }

  private func dequeueBuffer(width: Int, height: Int) -> CVPixelBuffer? {
    if pool == nil || poolWidth != width || poolHeight != height {
      pool = Self.makePool(width: width, height: height)
      poolWidth = width
      poolHeight = height
    }
    guard let pool else { return nil }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else {
      return nil
    }
    return buffer
  }

  private static func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
    let attrs: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
      kCVPixelBufferMetalCompatibilityKey as String: true
    ]
    var pool: CVPixelBufferPool?
    CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
    return pool
  }
}
