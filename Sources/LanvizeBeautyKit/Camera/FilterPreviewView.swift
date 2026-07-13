import UIKit
import AVFoundation
import CoreVideo
import CoreMedia
import gpupixel

/// Preview surface backed by `AVSampleBufferDisplayLayer`.
///
/// Displays the finished `CVPixelBuffer` produced by gpupixel. Because all beauty,
/// virtual-background, sticker and (source) compositing happen inside the engine, this
/// view is a pure single-path presenter: it wraps the buffer into a `CMSampleBuffer`
/// and enqueues it. Fill mode maps to `videoGravity`; rotation and mirror are expressed
/// as geometric `layer.transform` (never baked into pixels).
///
/// Public API mirrors the legacy `FilterMTKView` so call sites stay unchanged.
final class FilterPreviewView: UIView {

    // MARK: - Fill Mode

    enum FillMode {
        case aspectFit
        case aspectFill
    }

    var fillMode: FillMode = .aspectFill {
        didSet { applyVideoGravity() }
    }

    // MARK: - Layer

    /// The video surface. Kept as a SUBLAYER (not the view's backing layer) so that
    /// rotation/mirror transforms apply only to the video, while the host view's own
    /// black layer always fills the view and is never transformed — this guarantees the
    /// render surface stays full and never exposes content behind it (e.g. after rotation).
    private let displayLayer = AVSampleBufferDisplayLayer()

    // MARK: - State

    /// When true, incoming frames are dropped (no enqueue). Mirrors MTKView.isPaused.
    var isPaused: Bool = false

    private var isMirrored: Bool = false
    /// Source-of-truth rotation is owned by the controller; this is the last applied value.
    private var rotation: FilterVideoRotation = .rotation0

    // MARK: - Init

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    convenience init() {
        self.init(frame: .zero)
    }

    private func commonInit() {
        // Opaque black host layer always fills the view (never transformed) so the
        // surface stays full and no background leaks through, even during rotation.
        isOpaque = true
        backgroundColor = .black
        layer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(displayLayer)
        applyVideoGravity()
        applyTransform()
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        updateDisplayLayerBounds()
    }

    // MARK: - Public API (frame feed)

    /// Enqueue a finished pixel buffer for display.
    func updateFrame(with pixelBuffer: CVPixelBuffer) {
        guard !isPaused else { return }
        guard isSupportedFormat(pixelBuffer) else { return }
        guard let sampleBuffer = makeSampleBuffer(from: pixelBuffer) else { return }

        // Recover from a failed layer state before enqueueing.
        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sampleBuffer)
    }

    // MARK: - Public API (geometry)

    /// Mirror the preview horizontally (e.g. front camera). Applied as layer transform.
    func setMirrored(_ mirrored: Bool) {
        isMirrored = mirrored
        applyTransform()
    }

    /// Rotate the preview geometrically. Does NOT rotate pixels — pixels stay in natural
    /// orientation; the source-of-truth angle lives in the controller.
    func setRotation(_ rotation: FilterVideoRotation) {
        self.rotation = rotation
        updateDisplayLayerBounds()
        applyTransform()
    }

    // MARK: - Public API (lifecycle)

    /// Resume rendering after a cleanup/pause.
    func resume() {
        isPaused = false
    }

    /// Lightweight cleanup for state transitions: pause, clear displayed image and reset
    /// geometry so the next mode starts clean (no sticky fill/rotation/mirror).
    func forceCleanup() {
        isPaused = true
        displayLayer.flushAndRemoveImage()
        isMirrored = false
        rotation = .rotation0
        applyTransform()
    }

    /// Full cleanup. No Metal resources to destroy for a layer-backed view, so this is
    /// equivalent to `forceCleanup()`.
    func cleanup() {
        forceCleanup()
    }

    /// Flush queued content and reset display state (gravity/transform/rotation).
    func flushAndReset() {
        displayLayer.flushAndRemoveImage()
        fillMode = .aspectFill
        isMirrored = false
        rotation = .rotation0
        applyTransform()
    }

    // MARK: - Private helpers

    private func isSupportedFormat(_ pixelBuffer: CVPixelBuffer) -> Bool {
        switch CVPixelBufferGetPixelFormatType(pixelBuffer) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_32BGRA:
            return true
        default:
            return false
        }
    }

    private func makeSampleBuffer(from imageBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var formatDescription: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: imageBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard fmtStatus == noErr, let format = formatDescription else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .invalid,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: imageBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let buffer = sampleBuffer else { return nil }

        markDisplayImmediately(buffer)
        return buffer
    }

    /// Mark the sample for immediate display so preview stays low-latency and is not
    /// held in a presentation-time queue.
    private func markDisplayImmediately(_ sampleBuffer: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return }
        let raw = CFArrayGetValueAtIndex(attachments, 0)
        let dict = unsafeBitCast(raw, to: CFMutableDictionary.self)
        CFDictionarySetValue(
            dict,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
    }

    /// Size the video sublayer for the current rotation and keep it centered in the view.
    ///
    /// For 90/270 the layer's `bounds` are swapped (width↔height) so `videoGravity` computes
    /// its aspect fit against the *rotated* orientation; combined with the rotation transform
    /// the content then fills the content area, instead of being fit against the un-rotated
    /// bounds first and shrinking to a centered strip after rotation.
    private func updateDisplayLayerBounds() {
        let size: CGSize
        switch rotation {
        case .rotation90, .rotation270:
            size = CGSize(width: bounds.height, height: bounds.width)
        case .rotation0, .rotation180:
            size = bounds.size
        @unknown default:
            size = bounds.size
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.bounds = CGRect(origin: .zero, size: size)
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    private func applyVideoGravity() {
        switch fillMode {
        case .aspectFit:
            displayLayer.videoGravity = .resizeAspect
        case .aspectFill:
            displayLayer.videoGravity = .resizeAspectFill
        }
    }

    private func applyTransform() {
        let angle: CGFloat
        switch rotation {
        case .rotation0:   angle = 0
        case .rotation90:  angle = .pi / 2
        case .rotation180: angle = .pi
        case .rotation270: angle = .pi * 3 / 2
        @unknown default: angle = 0
        }

        var transform = CATransform3DMakeRotation(angle, 0, 0, 1)
        if isMirrored {
            // Mirror is applied AFTER rotation (screen space) so "flip" is always a
            // horizontal mirror in the viewer's frame. Applying it before rotation (content
            // space) made the flip land on the content's original X axis, which for 90°/270°
            // rotated sources appears as a vertical flip. Export paths (`exportTransform` /
            // `imageOrientation`) mirror this same screen-space convention to stay WYSIWYG.
            transform = CATransform3DConcat(transform, CATransform3DMakeScale(-1, 1, 1))
        }

        // Geometry changes are not implicitly animated to avoid a rotate "swing".
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.transform = transform
        CATransaction.commit()
    }
}
