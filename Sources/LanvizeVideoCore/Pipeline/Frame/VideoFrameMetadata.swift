import CoreMedia
import CoreVideo

/// 帧的几何朝向。独立定义而非复用 gpupixel 的类型，避免 SDK 符号泄漏到 Kit 公开 API。
public enum VideoRotation: Int, Hashable {
    case rotation0 = 0
    case rotation90 = 1
    case rotation180 = 2
    case rotation270 = 3

    public var degrees: Int {
        switch self {
        case .rotation0: return 0
        case .rotation90: return 90
        case .rotation180: return 180
        case .rotation270: return 270
        }
    }

    /// 该朝向是否交换宽高。
    public var swapsDimensions: Bool {
        self == .rotation90 || self == .rotation270
    }
}

/// YCbCr 转换矩阵。范围（video/full）不在此处，它由像素格式的 fourcc 决定
/// （见 `VideoPixelFormat.colorRange`）。
public enum VideoColorMatrix: Hashable {
    case bt601
    case bt709
    case bt2020

    var attachmentValue: CFString {
        switch self {
        case .bt601: return kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case .bt709: return kCVImageBufferYCbCrMatrix_ITU_R_709_2
        case .bt2020: return kCVImageBufferYCbCrMatrix_ITU_R_2020
        }
    }

    init?(attachmentValue: CFString) {
        if CFEqual(attachmentValue, kCVImageBufferYCbCrMatrix_ITU_R_601_4) {
            self = .bt601
        } else if CFEqual(attachmentValue, kCVImageBufferYCbCrMatrix_ITU_R_709_2) {
            self = .bt709
        } else if CFEqual(attachmentValue, kCVImageBufferYCbCrMatrix_ITU_R_2020) {
            self = .bt2020
        } else {
            return nil
        }
    }
}

public struct VideoColorSpace: Hashable {
    public var matrix: VideoColorMatrix

    public init(matrix: VideoColorMatrix) {
        self.matrix = matrix
    }

    /// 色域基色。由矩阵推导而非独立存储——BT.601/709/2020 各自的基色与矩阵是配套的，
    /// 拆成两个字段只会引入不一致的可能。若将来要支持 HDR 的非常规组合，再解耦。
    var colorPrimaries: CFString {
        switch matrix {
        case .bt601: return kCVImageBufferColorPrimaries_SMPTE_C
        case .bt709: return kCVImageBufferColorPrimaries_ITU_R_709_2
        case .bt2020: return kCVImageBufferColorPrimaries_ITU_R_2020
        }
    }

    /// 传递函数。BT.601 与 BT.709 共用 709 的传递函数，这是标准做法而非笔误。
    var transferFunction: CFString {
        switch matrix {
        case .bt601, .bt709: return kCVImageBufferTransferFunction_ITU_R_709_2
        case .bt2020: return kCVImageBufferTransferFunction_ITU_R_2020
        }
    }

    /// 把色彩描述写进缓冲的 attachments。
    ///
    /// 不写的后果不是报错而是色偏：下游（VideoToolbox、AVAssetWriter、WebRTC、
    /// 各家直播 SDK）在缺少 attachment 时会各自按默认值解释，同一帧在不同下游呈现不同颜色。
    public func write(to pixelBuffer: CVPixelBuffer) {
        CVBufferSetAttachment(pixelBuffer,
                              kCVImageBufferYCbCrMatrixKey,
                              matrix.attachmentValue,
                              .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer,
                              kCVImageBufferColorPrimariesKey,
                              colorPrimaries,
                              .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer,
                              kCVImageBufferTransferFunctionKey,
                              transferFunction,
                              .shouldPropagate)
    }

    /// 720p 及以下的采集通常标注 BT.601，1080p 及以上通常 BT.709。
    /// 仅在 buffer 未携带矩阵 attachment 时作为兜底。
    public static func inferred(width: Int, height: Int) -> VideoColorSpace {
        VideoColorSpace(matrix: max(width, height) > 1280 ? .bt709 : .bt601)
    }

    /// 从 buffer 的 attachment 读取矩阵；缺失时按尺寸推断。
    public static func read(from pixelBuffer: CVPixelBuffer) -> VideoColorSpace {
        let raw = CVBufferCopyAttachment(pixelBuffer,
                                         kCVImageBufferYCbCrMatrixKey,
                                         nil)
        if let value = raw as? NSString,
           let matrix = VideoColorMatrix(attachmentValue: value as CFString) {
            return VideoColorSpace(matrix: matrix)
        }
        return .inferred(width: CVPixelBufferGetWidth(pixelBuffer),
                         height: CVPixelBufferGetHeight(pixelBuffer))
    }
}

/// 随帧透传的元数据。这些信息在纹理化过程中不得丢失。
public struct VideoFrameMetadata {
    public var timestamp: CMTime
    public var rotation: VideoRotation
    public var colorSpace: VideoColorSpace
    /// 像素是否已被水平镜像（与「view 层再镜像」区分）。
    public var isMirrored: Bool

    public init(timestamp: CMTime,
                rotation: VideoRotation = .rotation0,
                colorSpace: VideoColorSpace,
                isMirrored: Bool = false) {
        self.timestamp = timestamp
        self.rotation = rotation
        self.colorSpace = colorSpace
        self.isMirrored = isMirrored
    }
}
