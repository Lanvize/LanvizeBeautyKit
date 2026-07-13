import AVFoundation

/// Video export quality presets
public enum VideoExportQuality: String, CaseIterable, Identifiable {
    case original = "原始"
    case high = "1080p"
    case medium = "720p"
    case low = "480p"

    public var id: String { rawValue }

    var codec: AVVideoCodecType {
        return .h264
    }

    var width: Int {
        switch self {
        case .original:
            return 0 // Will be determined from source
        case .high:
            return 1920
        case .medium:
            return 1280
        case .low:
            return 854
        }
    }

    var height: Int {
        switch self {
        case .original:
            return 0 // Will be determined from source
        case .high:
            return 1080
        case .medium:
            return 720
        case .low:
            return 480
        }
    }

    var bitrate: Int {
        switch self {
        case .original:
            return 10_000_000 // 10 Mbps
        case .high:
            return 10_000_000 // 10 Mbps
        case .medium:
            return 5_000_000 // 5 Mbps
        case .low:
            return 2_000_000 // 2 Mbps
        }
    }
}
