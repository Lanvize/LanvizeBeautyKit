import Foundation
import UIKit
import CoreVideo
import gpupixel

public enum VirtualBackgroundMode: Equatable {
    case none
    case blur
    case image(UIImage?)
}

public final class VirtualBackgroundFeature {

    private let virtualBackground: RoomVirtualBackground
    public private(set) var currentMode: VirtualBackgroundMode = .none

    public init() {
        self.virtualBackground = RoomVirtualBackground()
    }

    public func configure(mode: VirtualBackgroundMode) {
        currentMode = mode
        switch mode {
        case .none:
            virtualBackground.backType = .blur
        case .blur:
            virtualBackground.backType = .blur
        case .image(let image):
            let ciImage: CIImage? = {
                guard let ui = image, let cg = ui.cgImage else { return nil }
                return CIImage(cgImage: cg)
            }()
            virtualBackground.backType = .mask(ciImage)
        }
    }

    public func process(buffer: CVPixelBuffer) async -> CVPixelBuffer? {
        guard currentMode != .none else {
            return nil
        }

        return await withCheckedContinuation { continuation in
            virtualBackground.setForegroundMask(from: buffer) { processed in
                continuation.resume(returning: processed)
            }
        }
    }

    /// Callback-based variant used by the offline export kernel (`ExportFrameProcessor`),
    /// which drives frames from a plain serial queue rather than an async context.
    /// Returns `nil` when there is no active virtual background (mode `.none`).
    public func process(buffer: CVPixelBuffer, completion: @escaping (CVPixelBuffer?) -> Void) {
        guard currentMode != .none else {
            completion(nil)
            return
        }
        virtualBackground.setForegroundMask(from: buffer) { processed in
            completion(processed)
        }
    }

    public func cleanup() {
        virtualBackground.clear()
    }
}
