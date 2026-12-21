import Combine
import CoreVideo
import Foundation
import LanvizeVideoCore
import UIKit
import gpupixel

/// One capture session's view of the current frame.
///
/// A caller that sits on a video pipeline maps its own flags into these fields.
/// This module does not know that caller's types.
public struct LiveFrameRequest: Equatable, Sendable {
    public var cameraIsFront: Bool
    public var isPreview: Bool
    public var publishedMirrored: Bool
    /// Host switch. An unauthorized engine also returns the original frame.
    public var filterEnabled: Bool

    public init(cameraIsFront: Bool,
                isPreview: Bool,
                publishedMirrored: Bool,
                filterEnabled: Bool) {
        self.cameraIsFront = cameraIsFront
        self.isPreview = isPreview
        self.publishedMirrored = publishedMirrored
        self.filterEnabled = filterEnabled
    }
}

/// What the processor did to the main output.
public struct LiveFrameResult: Equatable, Sendable {
    /// A separate local buffer was produced for a readable sticker.
    public var presentsStickerLocally: Bool
    public var stickerActive: Bool

    public init(presentsStickerLocally: Bool, stickerActive: Bool) {
        self.presentsStickerLocally = presentsStickerLocally
        self.stickerActive = stickerActive
    }
}

/// Capture-path beauty shared by a live video host.
///
/// `session` identifies one capture. Pass the same pointer for every frame of
/// that capture, then `detach(session:)` when it ends. Callbacks may run on a
/// private queue. A failed or inactive frame is delivered as the original buffer.
public enum LiveFrameProcessor {

    public static func process(_ buffer: CVPixelBuffer,
                               rotation: Int32,
                               request: LiveFrameRequest,
                               session: UnsafeMutableRawPointer,
                               onMain: @escaping (CVPixelBuffer, Int32, LiveFrameResult) -> Void,
                               onLocal: @escaping (CVPixelBuffer, Int32) -> Void) {
        Engine.shared.process(buffer: buffer,
                              rotation: rotation,
                              request: request,
                              session: session,
                              onMain: onMain,
                              onLocal: onLocal)
    }

    public static func detach(session: UnsafeMutableRawPointer) {
        Engine.shared.detach(session)
    }
}

private final class Engine {

    static let shared = Engine()

    private let lock = NSLock()
    private var sessions: [UnsafeMutableRawPointer: Session] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var prepared = false
    private var filterVBack = false

    private init() {}

    func process(buffer: CVPixelBuffer,
                 rotation: Int32,
                 request: LiveFrameRequest,
                 session token: UnsafeMutableRawPointer,
                 onMain: @escaping (CVPixelBuffer, Int32, LiveFrameResult) -> Void,
                 onLocal: @escaping (CVPixelBuffer, Int32) -> Void) {
        prepare()
        let session = session(for: token, onMain: onMain, onLocal: onLocal)
        session.submit(buffer: buffer, rotation: rotation, request: request)
    }

    func detach(_ token: UnsafeMutableRawPointer) {
        lock.lock()
        sessions.removeValue(forKey: token)
        let empty = sessions.isEmpty
        lock.unlock()
        guard empty else { return }
        FilterEngine.engine.filter.virtualBackground.enable = false
        FilterEngine.engine.filter.virtualBackground.value = .none
        GLBeautyPipeline.shared.setVirtualBackground(nil)
    }

    private func session(for token: UnsafeMutableRawPointer,
                         onMain: @escaping (CVPixelBuffer, Int32, LiveFrameResult) -> Void,
                         onLocal: @escaping (CVPixelBuffer, Int32) -> Void) -> Session {
        lock.lock()
        if let existing = sessions[token] {
            existing.onMain = onMain
            existing.onLocal = onLocal
            lock.unlock()
            return existing
        }
        let created = Session(engine: self, onMain: onMain, onLocal: onLocal)
        sessions[token] = created
        lock.unlock()
        return created
    }

    private func prepare() {
        lock.lock()
        defer { lock.unlock() }
        guard !prepared else { return }
        prepared = true
        observeFilterChanges()
        virtualBackChange()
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
}

private final class Session {

    unowned let engine: Engine
    var onMain: (CVPixelBuffer, Int32, LiveFrameResult) -> Void
    var onLocal: (CVPixelBuffer, Int32) -> Void

    private let frameIngress = FrameIngress(
        processQueue: DispatchQueue(label: "com.lanvize.liveframe.process", qos: .userInitiated)
    )
    private let deliveryQueue = DispatchQueue(label: "com.lanvize.liveframe.deliver",
                                                qos: .userInitiated)

    init(engine: Engine,
         onMain: @escaping (CVPixelBuffer, Int32, LiveFrameResult) -> Void,
         onLocal: @escaping (CVPixelBuffer, Int32) -> Void) {
        self.engine = engine
        self.onMain = onMain
        self.onLocal = onLocal
        frameIngress.stage = { [weak self] frame, finish in
            self?.runHeavy(frame, finish: finish)
        }
    }

    func submit(buffer: CVPixelBuffer, rotation: Int32, request: LiveFrameRequest) {
        let filterEnable = request.filterEnabled && FilterEngine.auth
        guard filterEnable, engine.isEffectStageActive() else {
            emitMain(buffer, rotation: rotation, dual: false, sticker: false)
            return
        }
        frameIngress.submit(
            pixelBuffer: buffer,
            metadata: VideoFrameMetadata(timestamp: .invalid,
                                         colorSpace: .read(from: buffer)),
            context: Context(rotation: rotation, request: request)
        )
    }

    private struct Context {
        let rotation: Int32
        let request: LiveFrameRequest
    }

    private func runHeavy(_ frame: FrameIngress.Frame, finish: @escaping () -> Void) {
        let buffer = frame.pixelBuffer
        let stored = frame.context as? Context
        let rotation = stored?.rotation ?? 0
        let request = stored?.request ?? LiveFrameRequest(cameraIsFront: false,
                                                           isPreview: false,
                                                           publishedMirrored: false,
                                                           filterEnabled: false)
        let beauty = FilterEngine.engine.filter.enable
        if beauty {
            let dual = shouldDualPresent(request)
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
                            rotation: rotation, request: request, finish: finish)
        case .buffer:
            runLegacyChain(buffer, beauty: beauty, rotation: rotation, request: request, finish: finish)
        }
    }

    private func shouldDualPresent(_ request: LiveFrameRequest) -> Bool {
        guard stickerActive() else { return false }
        guard thermalAllowsDual() else { return false }
        guard request.cameraIsFront else { return false }
        if request.isPreview { return true }
        return !request.publishedMirrored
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
                                  request: LiveFrameRequest,
                                  finish: @escaping () -> Void) {
        let output = GLBeautyPipeline.shared.run(
            on: buffer,
            metadata: metadata,
            beauty: beauty,
            virtualBackground: engine.virtualBackgroundEnabled(),
            deliveringAs: Session.outputRequirement,
            delivery: .deferred
        )
        finish()

        let dual = beauty && shouldDualPresent(request)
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
                                request: LiveFrameRequest,
                                finish: @escaping () -> Void) {
        let afterBeauty = beauty ? (LegacyBufferBeauty.shared.run(on: buffer) ?? buffer) : buffer
        let dual = beauty && shouldDualPresent(request)
        emitMain(afterBeauty, rotation: rotation, dual: dual, sticker: stickerActive())
        finish()
    }

    private static let outputRequirement = SinkRequirement(pixelFormat: .nv12FullRange,
                                                           maximumHeldFrames: 2)

    private func emitMain(_ buffer: CVPixelBuffer,
                          rotation: Int32,
                          dual: Bool,
                          sticker: Bool) {
        onMain(buffer, rotation, LiveFrameResult(presentsStickerLocally: dual, stickerActive: sticker))
    }

    private func emitLocal(_ buffer: CVPixelBuffer, rotation: Int32) {
        onLocal(buffer, rotation)
    }
}
