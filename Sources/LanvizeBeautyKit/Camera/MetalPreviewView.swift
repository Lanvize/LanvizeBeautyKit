import CoreVideo
import LanvizeVideoCore
import UIKit
internal import gpupixel

/// 预览视图：`CAMetalLayer` + `MetalPreviewSink`。
///
/// 取代 `FilterPreviewView` 的 `AVSampleBufferDisplayLayer` 路径。两者的差别不在画质，
/// 而在帧的持有期：旧路径把缓冲 enqueue 给显示层后，何时放开是外部不可知、不可干预的，
/// 于是 `SinkRequirement.metalPreview` 声明的「只持有 1 帧」是一句无法兑现的话，
/// 而池深就是按这个声明算的。新路径在命令缓冲完成回调里放开帧，声明与事实一致。
///
/// ## 本类只负责宿主与几何，不负责像素
///
/// 旋转、镜像、填充模式全都下沉到 `MetalPreviewSink` 的着色器里（作用于取样坐标，
/// 不烘进像素）。本类不再有 `CATransform3D`、不再 swap layer bounds——
/// 那些是为了让 `videoGravity` 对着旋转后的朝向算长宽比而存在的补偿，
/// 变换进了 shader 之后就不需要了。
///
/// ## GPU 上下文为什么是自己的，而不是 `GLBeautyPipeline` 的
///
/// 共用 **device** 才是零拷贝的前提（跨 device 的纹理无法共享 IOSurface）。
/// 系统默认 device 全进程只有一个，两个 `GPUContext` 拿到的是同一块。
/// 共用 **context 对象** 则不行：切到 `.buffer` 链路时 `GLBeautyPipeline.teardown()`
/// 会 `invalidate` 那个 context，而 `.buffer` 是常驻产品路径，预览必须继续出画。
///
/// ## 喂帧的两条入口
///
/// - `updateFrame(_:)` 收已经构造好的 `VideoFrame`——处理链产物必须走这条，
///   因为帧带着池租约，sink 在命令缓冲完成前一直扣着它。若只交 `CVPixelBuffer`
///   再包一层，新帧没有租约，原帧一释放缓冲就回池，预览读到的是下一次 acquire
///   正在写的那块。
/// - `updateFrame(with:)` 收裸缓冲（无效果快路径、`.buffer` 链路回读产物）。
///   内部包成 `VideoFrame`；无 IOSurface 时拷进一块有背书的缓冲——那是显示层
///   的最后兜底，`GPUContext.makeFrame` 本身仍然拒绝静默拷贝。
public final class MetalPreviewView: UIView {

    public enum FillMode {
        case aspectFit
        case aspectFill

        var core: PreviewFillMode {
            switch self {
            case .aspectFit: return .aspectFit
            case .aspectFill: return .aspectFill
            }
        }
    }

    public override class var layerClass: AnyClass { CAMetalLayer.self }

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    /// nil 表示 GPU 不可用或建 sink 失败。此时视图是一块黑底，不崩、也不假装在显示。
    private var sink: MetalPreviewSink?
    /// 与 sink 同寿。sink 内部也持有一份，这里再留一份是为了 `updateFrame(with:)`
    /// 包帧时用同一个 binder——跨 binder 绑同一块 IOSurface 不是错，但是多余。
    private var context: GPUContext?

    private var orientation = PreviewOrientation()
    private var needsReveal: Bool = true
    private static let revealDuration: CFTimeInterval = 0.22

    /// 无 IOSurface 时的拷贝落点。按尺寸/格式复用，避免每帧分配。
    private var copyPool: CVPixelBufferPool?
    private var copyPoolKey: (format: OSType, width: Int, height: Int)?

    public var fillMode: FillMode = .aspectFill {
        didSet { sink?.fillMode = fillMode.core }
    }

    public var isPaused: Bool = false {
        didSet { sink?.isPaused = isPaused }
    }

    /// - Parameter context: 预览自己的 GPU 上下文。见类型注释里「为什么不是处理链那个」。
    public init(context: GPUContext) {
        super.init(frame: .zero)
        commonInit(context: context)
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        commonInitLayerOnly()
    }

    public convenience init() {
        self.init(frame: .zero)
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        // 从 storyboard/xib 来的实例拿不到上下文，须随后调用 `attach(context:)`。
        commonInitLayerOnly()
    }

    private func commonInitLayerOnly() {
        isOpaque = true
        backgroundColor = .black
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.isOpaque = true
        metalLayer.contentsScale = UIScreen.main.scale
        // 首帧淡入：相机 `startRunning` 前约 200ms 无帧，硬切是一次黑→内容闪。
        metalLayer.opacity = 0
        needsReveal = true
    }

    private func commonInit(context: GPUContext) {
        commonInitLayerOnly()
        attach(context: context)
    }

    /// 绑定 GPU 上下文。可在无参构造之后补上；重复调用替换 sink。
    public func attach(context: GPUContext) {
        do {
            let sink = try MetalPreviewSink(context: context,
                                           layer: metalLayer,
                                           fillMode: fillMode.core,
                                           name: "preview")
            sink.isPaused = isPaused
            sink.orientationOverride = orientation
            self.context = context
            self.sink = sink
        } catch {
            // 不静默：预览失效时画面全黑，若无日志则无从区分「相机没出帧」与「预览没建起来」。
            PipelineDiagnostics.shared.recordBackendDroppedFrame(reason: "preview-sink-init-failed")
            self.sink = nil
        }
    }

    /// 供 `FrameFanOut` 注册的消费者。
    ///
    /// 暴露 sink 而非让本类实现 `FrameSink`：视图的生命周期由 UIKit 决定，
    /// 而 fan-out 会强引用消费者——让视图直接当消费者会形成「fan-out 扣住视图」的保留环，
    /// 表现为退出页面后视图不释放、相机也停不下来。
    public var frameSink: FrameSink? { sink }

    public override func layoutSubviews() {
        super.layoutSubviews()
        // drawableSize 必须跟随 bounds，否则 nextDrawable 会给出尺寸不符的后备缓冲，
        // 表现为画面被缩放或干脆取不到 drawable（丢帧）。
        let scale = metalLayer.contentsScale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale,
                                        height: bounds.height * scale)
    }

    // MARK: - 喂帧

    /// 处理链产物走这里：帧带着池租约，sink 扣到 GPU 画完。
    public func updateFrame(_ frame: VideoFrame) {
        guard !isPaused else { return }
        guard ensureSink() else { return }
        sink?.consume(frame)
        revealIfNeeded()
    }

    /// 裸缓冲入口：无效果快路径与 `.buffer` 回读产物。
    public func updateFrame(with pixelBuffer: CVPixelBuffer) {
        guard !isPaused else { return }
        guard ensureSink(), let context else { return }
        do {
            let frame = try makePresentableFrame(from: pixelBuffer, context: context)
            updateFrame(frame)
        } catch {
            PipelineDiagnostics.shared.recordBackendDroppedFrame(reason: "preview-wrap-failed")
        }
    }

    @discardableResult
    private func ensureSink() -> Bool {
        if sink != nil { return true }
        do {
            attach(context: try GPUContext())
        } catch {
            PipelineDiagnostics.shared.recordBackendDroppedFrame(reason: "preview-context-unavailable")
            return false
        }
        return sink != nil
    }

    private func makePresentableFrame(from pixelBuffer: CVPixelBuffer,
                                      context: GPUContext) throws -> VideoFrame {
        do {
            return try context.makeFrame(pixelBuffer: pixelBuffer, timestamp: .invalid)
        } catch VideoFrameError.notIOSurfaceBacked {
            // 显示层的最后兜底，不是处理链的默认行为。照片/视频源漏标 IOSurface
            // 时，黑屏比一次 CPU 拷贝更贵。
            let copy = try copyToIOSurface(pixelBuffer)
            return try context.makeFrame(pixelBuffer: copy, timestamp: .invalid)
        }
    }

    private func revealIfNeeded() {
        guard needsReveal else { return }
        needsReveal = false
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Self.revealDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        metalLayer.opacity = 1
        metalLayer.add(fade, forKey: "reveal")
    }

    // MARK: - 几何

    public func setMirrored(_ mirrored: Bool) {
        orientation.isMirrored = mirrored
        sink?.orientationOverride = orientation
    }

    public func setRotation(_ rotation: VideoRotation) {
        orientation.rotation = rotation
        sink?.orientationOverride = orientation
    }

    /// 兼容既有调用点的 gpupixel 朝向类型。**内部专用**：调用方只有 `LBMediaController`，
    /// 公开它就等于把 gpupixel 拽回公开面，而宿主该用的是上面那个收 `VideoRotation` 的重载。
    func setRotation(_ rotation: FilterVideoRotation) {
        setRotation(VideoRotation(rawValue: rotation.rawValue) ?? .rotation0)
    }

    // MARK: - 生命周期

    public func resume() {
        isPaused = false
    }

    /// 暂停并清空画面，重置几何，使下一次进入不带上一次的朝向与填充。
    public func forceCleanup() {
        isPaused = true
        orientation = PreviewOrientation()
        sink?.orientationOverride = orientation
        metalLayer.removeAnimation(forKey: "reveal")
        metalLayer.opacity = 0
        needsReveal = true
        clearToBlack()
    }

    public func cleanup() {
        forceCleanup()
    }

    public func flushAndReset() {
        orientation = PreviewOrientation()
        fillMode = .aspectFill
        sink?.orientationOverride = orientation
        metalLayer.removeAnimation(forKey: "reveal")
        metalLayer.opacity = 0
        needsReveal = true
        clearToBlack()
    }

    /// 把当前 drawable 清成黑色。
    ///
    /// CAMetalLayer 没有 `flushAndRemoveImage`：不主动清屏，上一帧会一直留在屏上，
    /// 表现为切换模式后仍显示旧画面。
    private func clearToBlack() {
        guard let drawable = metalLayer.nextDrawable(),
              let device = metalLayer.device,
              let queue = device.makeCommandQueue(),
              let commandBuffer = queue.makeCommandBuffer()
        else { return }

        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = drawable.texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0,
                                                                 blue: 0, alpha: 1)
        descriptor.colorAttachments[0].storeAction = .store
        commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)?.endEncoding()
        drawable.present()
        commandBuffer.commit()
    }

    // MARK: - 无 IOSurface 时的拷贝兜底

    private func copyToIOSurface(_ source: CVPixelBuffer) throws -> CVPixelBuffer {
        let format = CVPixelBufferGetPixelFormatType(source)
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let key = (format, width, height)
        if copyPoolKey.map({ $0 != key }) ?? false {
            copyPool = nil
        }
        if copyPool == nil {
            guard let pixelFormat = VideoPixelFormat(cvPixelFormat: format) else {
                throw VideoFrameError.unsupportedPixelFormat(format)
            }
            copyPool = try PixelBufferPoolAttributes.makePool(format: pixelFormat,
                                                              width: width,
                                                              height: height,
                                                              minimumBufferCount: 2)
            copyPoolKey = key
        }
        var created: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, copyPool!, &created)
        guard status == kCVReturnSuccess, let destination = created else {
            throw VideoFrameError.pixelBufferPoolCreationFailed(status)
        }
        try Self.copyPlanes(from: source, to: destination)
        return destination
    }

    /// 逐平面、逐行拷贝，尊重两侧各自的 stride。
    ///
    /// 不能整块 memcpy：CoreVideo 为对齐挑的 `bytesPerRow` 与来源 stride 通常不同，
    /// 按来源 stride 整块拷会逐行错位，表现为画面斜向撕裂。
    private static func copyPlanes(from source: CVPixelBuffer,
                                   to destination: CVPixelBuffer) throws {
        let lockFlags = CVPixelBufferLockFlags(rawValue: 0)
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else {
            throw VideoFrameError.metalTextureBindingFailed(status: kCVReturnError, planeIndex: 0)
        }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(destination, lockFlags) == kCVReturnSuccess else {
            throw VideoFrameError.metalTextureBindingFailed(status: kCVReturnError, planeIndex: 0)
        }
        defer { CVPixelBufferUnlockBaseAddress(destination, lockFlags) }

        let planeCount = max(CVPixelBufferGetPlaneCount(source), 1)
        for plane in 0..<planeCount {
            let srcBase: UnsafeMutableRawPointer?
            let dstBase: UnsafeMutableRawPointer?
            let srcStride: Int
            let dstStride: Int
            let rows: Int
            let bytes: Int
            if CVPixelBufferGetPlaneCount(source) == 0 {
                srcBase = CVPixelBufferGetBaseAddress(source)
                dstBase = CVPixelBufferGetBaseAddress(destination)
                srcStride = CVPixelBufferGetBytesPerRow(source)
                dstStride = CVPixelBufferGetBytesPerRow(destination)
                rows = CVPixelBufferGetHeight(source)
                bytes = CVPixelBufferGetWidth(source) * 4
            } else {
                srcBase = CVPixelBufferGetBaseAddressOfPlane(source, plane)
                dstBase = CVPixelBufferGetBaseAddressOfPlane(destination, plane)
                srcStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
                dstStride = CVPixelBufferGetBytesPerRowOfPlane(destination, plane)
                rows = CVPixelBufferGetHeightOfPlane(source, plane)
                bytes = min(srcStride, dstStride)
            }
            guard let srcBase, let dstBase else {
                throw VideoFrameError.planeIndexOutOfRange(requested: plane, planeCount: planeCount)
            }
            let rowBytes = min(bytes, srcStride, dstStride)
            for row in 0..<rows {
                memcpy(dstBase.advanced(by: row * dstStride),
                       srcBase.advanced(by: row * srcStride),
                       rowBytes)
            }
        }
    }
}
