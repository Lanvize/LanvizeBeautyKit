import CoreMedia
import CoreVideo

/// 以 CPU 平面指针描述的一帧 I420。
///
/// 存在的理由：WebRTC 的 `RTCI420Buffer`、各家解码器回调给出的都是「三个平面指针 + stride」，
/// 不是 `CVPixelBuffer`。既有代码在 `RTCVideoFrame.getPixelBuffer()` 里遇到这种帧直接
/// 返回 `nil`，整帧被静默丢弃（design.md 静默失败点 #5）。
///
/// 刻意不引用任何 RTC SDK 类型：宿主负责从 `RTCI420Buffer` 取出指针，内核保持零依赖。
public struct I420PlaneSource {
    public let luma: UnsafeRawPointer
    public let lumaStride: Int
    public let chromaBlue: UnsafeRawPointer
    public let chromaBlueStride: Int
    public let chromaRed: UnsafeRawPointer
    public let chromaRedStride: Int
    public let width: Int
    public let height: Int
    public let colorSpace: VideoColorSpace
    /// **无默认值。** WebRTC / libyuv 惯例多为 BT.601 limited，但也存在 full range 的来源；
    /// 选错的表现是画面发灰或高光溢出，而不是报错。默认值会把这个选择藏起来，
    /// 所以强制每个接入点显式写清楚。
    public let colorRange: VideoColorRange
    public let timestamp: CMTime
    public let rotation: VideoRotation
    public let isMirrored: Bool

    public init(luma: UnsafeRawPointer,
                lumaStride: Int,
                chromaBlue: UnsafeRawPointer,
                chromaBlueStride: Int,
                chromaRed: UnsafeRawPointer,
                chromaRedStride: Int,
                width: Int,
                height: Int,
                colorSpace: VideoColorSpace,
                colorRange: VideoColorRange,
                timestamp: CMTime,
                rotation: VideoRotation = .rotation0,
                isMirrored: Bool = false) {
        self.luma = luma
        self.lumaStride = lumaStride
        self.chromaBlue = chromaBlue
        self.chromaBlueStride = chromaBlueStride
        self.chromaRed = chromaRed
        self.chromaRedStride = chromaRedStride
        self.width = width
        self.height = height
        self.colorSpace = colorSpace
        self.colorRange = colorRange
        self.timestamp = timestamp
        self.rotation = rotation
        self.isMirrored = isMirrored
    }

    /// I420 的 fourcc 由 range 决定，与出口同一原则。
    var pixelFormat: VideoPixelFormat {
        colorRange == .full ? .i420FullRange : .i420VideoRange
    }

    var metadata: VideoFrameMetadata {
        VideoFrameMetadata(timestamp: timestamp,
                           rotation: rotation,
                           colorSpace: colorSpace,
                           isMirrored: isMirrored)
    }

    func validate() throws {
        guard width > 0, height > 0 else {
            throw ColorConversionError.planeSourceInvalid(reason: "尺寸必须为正，实为 \(width)×\(height)")
        }
        // 4:2:0 的色度平面尺寸是 ceil(w/2)×ceil(h/2)；奇数尺寸下平面边界的语义各家不一，
        // 与其猜一种解释，不如拒绝。
        guard width % 2 == 0, height % 2 == 0 else {
            throw ColorConversionError.planeSourceInvalid(
                reason: "I420 要求宽高均为偶数，实为 \(width)×\(height)"
            )
        }
        guard lumaStride >= width else {
            throw ColorConversionError.planeSourceInvalid(
                reason: "亮度 stride \(lumaStride) 小于宽度 \(width)"
            )
        }
        let chromaWidth = width / 2
        guard chromaBlueStride >= chromaWidth, chromaRedStride >= chromaWidth else {
            throw ColorConversionError.planeSourceInvalid(
                reason: "色度 stride (\(chromaBlueStride), \(chromaRedStride)) 小于色度宽度 \(chromaWidth)"
            )
        }
    }
}
