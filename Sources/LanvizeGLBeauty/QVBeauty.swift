import Combine
import CoreVideo
import Foundation
import LanvizeVideoCore
import UIKit
import gpupixel

/// C ABI for the QuickVO capture path. Keep these bit layouts in lockstep with
/// `QVBeautyPlugin` in the QuickVO sources — neither module imports the other.
enum QVBeautyV1Flag {
    static let preview: Int32 = 1 << 0
    static let cameraFront: Int32 = 1 << 1
    static let publishedMirror: Int32 = 1 << 2
    static let filterGate: Int32 = 1 << 3

    static let outDual: Int32 = 1 << 0
    static let outSticker: Int32 = 1 << 1
}

typealias QVBeautyV1Out = @convention(c) (
    UnsafeMutableRawPointer, Int32, Int32, UnsafeMutableRawPointer?
) -> Void

/// Empty C function in `QVBeautyEntry.c`. Calling it extracts that .o from the
/// static archive. No arguments, so the Swift and C calling conventions match.
@_silgen_name("qv_beauty_v1_link")
func qv_beauty_v1_link()

/// Join point for a host that also links QuickVO.
///
/// QuickVO never `import`s this module. It finds `qv_beauty_v1_process` with
/// `dlsym`. That symbol is defined in `QVBeautyEntry.c` with default visibility,
/// not by `@_cdecl`: a Swift cdecl is exported under a mangled name, and App
/// Store `stripSwiftSymbols` then drops it. `bindQuickVO()` — or
/// `LanvizeBeauty.bootstrap`, which calls it — pulls the C `.o` in.
/// `import LanvizeGLBeauty` alone is not enough.
public enum QVBeauty {

    /// Force-link the QuickVO C ABI into a host and start observing filter state.
    /// Call once at process start, before joining a room. Safe to call again.
    @discardableResult
    public static func bindQuickVO() -> Bool {
        qv_beauty_v1_link()
        qv_beauty_v1_touch()
        return true
    }
}

@used
@_cdecl("qv_beauty_v1_touch")
func qv_beauty_v1_touch() {
    QVCallBeautyEngine.shared.prepare()
}

@inline(never)
@_cdecl("qv_beauty_v1_process_body")
func qv_beauty_v1_process_body(
    _ bufferPtr: UnsafeMutableRawPointer,
    _ rotation: Int32,
    _ flags: Int32,
    _ onMain: QVBeautyV1Out,
    _ onLocal: QVBeautyV1Out,
    _ ctx: UnsafeMutableRawPointer?
) {
    let buffer = Unmanaged<CVPixelBuffer>.fromOpaque(bufferPtr).takeUnretainedValue()
    QVCallBeautyEngine.shared.process(
        buffer: buffer,
        rotation: rotation,
        flags: flags,
        onMain: onMain,
        onLocal: onLocal,
        ctx: ctx
    )
}

@inline(never)
@_cdecl("qv_beauty_v1_detach_body")
func qv_beauty_v1_detach_body(_ ctx: UnsafeMutableRawPointer?) {
    QVCallBeautyEngine.shared.detach(ctx)
}

/// Capture-path beauty that QuickVO used to own. Lives here so QuickVO can ship
/// without importing Lanvize / gpupixel, while `RTCRoomConfig.config.video.filter`
/// still turns the same chain on when this plugin is linked.
final class QVCallBeautyEngine {

    static let shared = QVCallBeautyEngine()

    private let lock = NSLock()
    private var sessions: [UnsafeMutableRawPointer: Session] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var prepared = false
    private var filterVBack = false

    private init() {}

    func prepare() {
        lock.lock()
        defer { lock.unlock() }
        guard !prepared else { return }
        prepared = true
        observeFilterChanges()
        virtualBackChange()
    }

    func process(buffer: CVPixelBuffer,
                 rotation: Int32,
                 flags: Int32,
                 onMain: @escaping QVBeautyV1Out,
                 onLocal: QVBeautyV1Out,
                 ctx: UnsafeMutableRawPointer?) {
        prepare()
        guard let ctx else {
            emitPassthrough(buffer, rotation: rotation, onMain: onMain, ctx: nil)
            return
        }
        let session = session(for: ctx, onMain: onMain, onLocal: onLocal)
        session.submit(buffer: buffer, rotation: rotation, flags: flags)
    }

    func detach(_ ctx: UnsafeMutableRawPointer?) {
        guard let ctx else { return }
        lock.lock()
        sessions.removeValue(forKey: ctx)
        let empty = sessions.isEmpty
        lock.unlock()
        guard empty else { return }
        FilterEngine.engine.filter.virtualBackground.enable = false
        FilterEngine.engine.filter.virtualBackground.value = .none
        GLBeautyPipeline.shared.setVirtualBackground(nil)
    }

    private func session(for ctx: UnsafeMutableRawPointer,
                         onMain: @escaping QVBeautyV1Out,
                         onLocal: QVBeautyV1Out) -> Session {
        lock.lock()
        if let existing = sessions[ctx] {
            existing.onMain = onMain
            existing.onLocal = onLocal
            lock.unlock()
            return existing
        }
        let created = Session(engine: self, ctx: ctx, onMain: onMain, onLocal: onLocal)
        sessions[ctx] = created
        lock.unlock()
        return created
    }

    private func observeFilterChanges() {
        FilterEngine.engine.filter.virtualSub.sink { [weak self] event in
            if case .virtualChange = event {
                self?.virtualBackChange()
            }
        }.store(in: &cancellables)
    }

    func isEffectStageActive() -> Bool {
        FilterEngine.engine.filter.enable || filterVBack
    }

    func virtualBackgroundEnabled() -> Bool { filterVBack }

    private func virtualBackChange() {
        let vb = FilterEngine.engine.filter.virtualBackground
        guard vb.enable else {
            setVirtualBackground(nil)
            return
        }
        switch vb.value {
        case .none:
            setVirtualBackground(nil)
        case .img(let img):
            setVirtualBackground(img?.cgImage.map { .image($0) })
        case .blur:
            setVirtualBackground(.blur)
        @unknown default:
            setVirtualBackground(nil)
        }
    }

    private func setVirtualBackground(_ style: VirtualBackgroundStyle?) {
        filterVBack = style != nil
        GLBeautyPipeline.shared.setVirtualBackground(style)
    }

    private func emitPassthrough(_ buffer: CVPixelBuffer,
                                rotation: Int32,
                                onMain: QVBeautyV1Out,
                                ctx: UnsafeMutableRawPointer?) {
        onMain(Unmanaged.passUnretained(buffer).toOpaque(), rotation, 0, ctx)
    }
}

private final class Session {

    unowned let engine: QVCallBeautyEngine
    let ctx: UnsafeMutableRawPointer
    var onMain: QVBeautyV1Out
    var onLocal: QVBeautyV1Out

    private let frameIngress = FrameIngress(
        processQueue: DispatchQueue(label: "com.lanvize.callbeauty.process", qos: .userInitiated)
    )
    private let deliveryQueue = DispatchQueue(label: "com.lanvize.callbeauty.deliver",
                                                qos: .userInitiated)

    init(engine: QVCallBeautyEngine,
         ctx: UnsafeMutableRawPointer,
         onMain: @escaping QVBeautyV1Out,
         onLocal: @escaping QVBeautyV1Out) {
        self.engine = engine
        self.ctx = ctx
        self.onMain = onMain
        self.onLocal = onLocal
        frameIngress.stage = { [weak self] frame, finish in
            self?.runHeavy(frame, finish: finish)
        }
    }

    func submit(buffer: CVPixelBuffer, rotation: Int32, flags: Int32) {
        let filterEnable = (flags & QVBeautyV1Flag.filterGate) != 0 && FilterEngine.auth
        guard filterEnable, engine.isEffectStageActive() else {
            emitMain(buffer, rotation: rotation, dual: false, sticker: false)
            return
        }
        frameIngress.submit(
            pixelBuffer: buffer,
            metadata: VideoFrameMetadata(timestamp: .invalid,
                                         colorSpace: .read(from: buffer)),
            context: Context(rotation: rotation, flags: flags)
        )
    }

    private struct Context {
        let rotation: Int32
        let flags: Int32
    }

    private func runHeavy(_ frame: FrameIngress.Frame, finish: @escaping () -> Void) {
        let buffer = frame.pixelBuffer
        let ctx = frame.context as? Context
        let rotation = ctx?.rotation ?? 0
        let flags = ctx?.flags ?? 0
        let beauty = FilterEngine.engine.filter.enable
        if beauty {
            let dual = shouldDualPresent(flags: flags)
            FilterEngine.engine.filterHandle.setStickerDualPresent(dual)
            if dual {
                FilterEngine.engine.filterHandle.handleLocalBuffer = { [weak self] tuple in
                    self?.emitLocal(tuple.0, rotation: rotation)
                }
            } else {
                FilterEngine.engine.filterHandle.handleLocalBuffer = nil
            }
        } else {
            FilterEngine.engine.filterHandle.handleLocalBuffer = nil
        }

        switch VideoPipeline.mode {
        case .texture:
            runTextureChain(buffer, metadata: frame.metadata, beauty: beauty,
                            rotation: rotation, flags: flags, finish: finish)
        case .buffer:
            runLegacyChain(buffer, beauty: beauty, rotation: rotation, flags: flags, finish: finish)
        }
    }

    private func shouldDualPresent(flags: Int32) -> Bool {
        guard stickerActive() else { return false }
        guard thermalAllowsDual() else { return false }
        guard (flags & QVBeautyV1Flag.cameraFront) != 0 else { return false }
        if (flags & QVBeautyV1Flag.preview) != 0 { return true }
        return (flags & QVBeautyV1Flag.publishedMirror) == 0
    }

    private func stickerActive() -> Bool {
        let s = FilterEngine.engine.filter.stiker
        guard s.enable else { return false }
        if case .path(let p) = s.value, !p.isEmpty {
            return true
        }
        return false
    }

    private func thermalAllowsDual() -> Bool {
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            return false
        default:
            return true
        }
    }

    private func runTextureChain(_ buffer: CVPixelBuffer,
                                  metadata: VideoFrameMetadata,
                                  beauty: Bool,
                                  rotation: Int32,
                                  flags: Int32,
                                  finish: @escaping () -> Void) {
        let output = GLBeautyPipeline.shared.run(
            on: buffer,
            metadata: metadata,
            beauty: beauty,
            virtualBackground: engine.virtualBackgroundEnabled(),
            deliveringAs: Session.webRTCRequirement,
            delivery: .deferred
        )
        finish()

        let dual = beauty && shouldDualPresent(flags: flags)
        let sticker = stickerActive()
        deliveryQueue.async { [weak self] in
            let ready = output?.awaitReadyForCPUConsumer() ?? false
            withExtendedLifetime(output) {
                let out = ready ? (output?.pixelBuffer ?? buffer) : buffer
                self?.emitMain(out, rotation: rotation, dual: dual, sticker: sticker)
            }
        }
    }

    private func runLegacyChain(_ buffer: CVPixelBuffer,
                                beauty: Bool,
                                rotation: Int32,
                                flags: Int32,
                                finish: @escaping () -> Void) {
        let afterBeauty = beauty ? (LegacyBufferBeauty.shared.run(on: buffer) ?? buffer) : buffer
        let dual = beauty && shouldDualPresent(flags: flags)
        emitMain(afterBeauty, rotation: rotation, dual: dual, sticker: stickerActive())
        finish()
    }

    private static let webRTCRequirement = SinkRequirement(pixelFormat: .nv12FullRange,
                                                           maximumHeldFrames: 2)

    private func emitMain(_ buffer: CVPixelBuffer,
                          rotation: Int32,
                          dual: Bool,
                          sticker: Bool) {
        var out: Int32 = 0
        if dual { out |= QVBeautyV1Flag.outDual }
        if sticker { out |= QVBeautyV1Flag.outSticker }
        onMain(Unmanaged.passUnretained(buffer).toOpaque(), rotation, out, ctx)
    }

    private func emitLocal(_ buffer: CVPixelBuffer, rotation: Int32) {
        onLocal(Unmanaged.passUnretained(buffer).toOpaque(), rotation, QVBeautyV1Flag.outDual, ctx)
    }
}
