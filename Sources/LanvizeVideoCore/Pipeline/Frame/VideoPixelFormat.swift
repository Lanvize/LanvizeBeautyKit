import CoreVideo
import Metal

/// 帧的像素格式，以及它在 Metal 侧对应的平面布局。
public enum VideoPixelFormat: Hashable {
    case bgra
    case nv12FullRange
    case nv12VideoRange
    /// `f420`
    case i420FullRange
    /// `y420`
    case i420VideoRange

    public init?(cvPixelFormat: OSType) {
        switch cvPixelFormat {
        case kCVPixelFormatType_32BGRA:
            self = .bgra
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            self = .nv12FullRange
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            self = .nv12VideoRange
        case kCVPixelFormatType_420YpCbCr8PlanarFullRange:
            self = .i420FullRange
        case kCVPixelFormatType_420YpCbCr8Planar:
            self = .i420VideoRange
        default:
            return nil
        }
    }

    public var cvPixelFormat: OSType {
        switch self {
        case .bgra: return kCVPixelFormatType_32BGRA
        case .nv12FullRange: return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case .nv12VideoRange: return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case .i420FullRange: return kCVPixelFormatType_420YpCbCr8PlanarFullRange
        case .i420VideoRange: return kCVPixelFormatType_420YpCbCr8Planar
        }
    }

    /// 色彩范围由 fourcc 决定，不作为独立字段存储——否则二者可能不一致，
    /// 而不一致会让下游按错误范围解释，表现为发灰或溢出。
    public var colorRange: VideoColorRange {
        switch self {
        case .bgra: return .full
        case .nv12FullRange: return .full
        case .nv12VideoRange: return .video
        case .i420FullRange: return .full
        case .i420VideoRange: return .video
        }
    }

    public var planes: [VideoPlaneDescriptor] {
        switch self {
        case .bgra:
            return [VideoPlaneDescriptor(metalPixelFormat: .bgra8Unorm,
                                         bytesPerPixel: 4,
                                         widthDivisor: 1, heightDivisor: 1)]
        case .nv12FullRange, .nv12VideoRange:
            return [
                VideoPlaneDescriptor(metalPixelFormat: .r8Unorm,
                                     bytesPerPixel: 1,
                                     widthDivisor: 1, heightDivisor: 1),
                VideoPlaneDescriptor(metalPixelFormat: .rg8Unorm,
                                     bytesPerPixel: 2,
                                     widthDivisor: 2, heightDivisor: 2),
            ]
        case .i420FullRange, .i420VideoRange:
            return [
                VideoPlaneDescriptor(metalPixelFormat: .r8Unorm,
                                     bytesPerPixel: 1,
                                     widthDivisor: 1, heightDivisor: 1),
                VideoPlaneDescriptor(metalPixelFormat: .r8Unorm,
                                     bytesPerPixel: 1,
                                     widthDivisor: 2, heightDivisor: 2),
                VideoPlaneDescriptor(metalPixelFormat: .r8Unorm,
                                     bytesPerPixel: 1,
                                     widthDivisor: 2, heightDivisor: 2),
            ]
        }
    }

    public var planeCount: Int { planes.count }

    public var isPlanar: Bool { planeCount > 1 }

    /// 单帧的像素字节数，不含行填充。用于帧池的内存预算估算。
    public func bytesPerFrame(width: Int, height: Int) -> Int {
        planes.reduce(0) { total, plane in
            total + plane.width(forFrameWidth: width)
                * plane.height(forFrameHeight: height)
                * plane.bytesPerPixel
        }
    }
}

/// 单个平面在 Metal 侧的绑定参数。
public struct VideoPlaneDescriptor: Hashable {
    public let metalPixelFormat: MTLPixelFormat
    /// 显式携带而非由 `metalPixelFormat` 推导：推导需要一张覆盖所有 Metal 格式的表，
    /// 而表里任何 `default` 分支都是在猜。
    public let bytesPerPixel: Int
    public let widthDivisor: Int
    public let heightDivisor: Int

    public func width(forFrameWidth frameWidth: Int) -> Int {
        max(1, frameWidth / widthDivisor)
    }

    public func height(forFrameHeight frameHeight: Int) -> Int {
        max(1, frameHeight / heightDivisor)
    }
}

public enum VideoColorRange: Hashable {
    case video
    case full
}
