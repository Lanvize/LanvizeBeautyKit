import Foundation
import simd

/// 与 `ColorConversion.metal` 里的同名结构逐字段对应。
///
/// 全部用 `SIMD4<Float>`：单一 16 字节对齐规则，不给两侧的填充留出分歧空间。
/// 这类不一致的表现是画面整体偏色或错位，而非崩溃，很难从现象反推到成因。
struct ColorConversionParameters {
    var lumaCoefficients: SIMD4<Float>
    var chromaBlueCoefficients: SIMD4<Float>
    var chromaRedCoefficients: SIMD4<Float>
    /// x,y = 亮度 scale/bias；z,w = 色度 scale/bias
    var scaleBias: SIMD4<Float>

    /// 依矩阵与范围推导系数。
    ///
    /// 范围来自输出格式的 fourcc（`420f` → full，`420v` → video），不是独立参数——
    /// 两者一旦不一致，下游会按错误范围反解，表现为发灰（把 full 当 video）
    /// 或高光与暗部溢出（把 video 当 full）。
    init(matrix: VideoColorMatrix, range: VideoColorRange) {
        switch matrix {
        case .bt601:
            lumaCoefficients = SIMD4(0.299, 0.587, 0.114, 0)
            chromaBlueCoefficients = SIMD4(-0.168736, -0.331264, 0.5, 0)
            chromaRedCoefficients = SIMD4(0.5, -0.418688, -0.081312, 0)
        case .bt709:
            lumaCoefficients = SIMD4(0.2126, 0.7152, 0.0722, 0)
            chromaBlueCoefficients = SIMD4(-0.114572, -0.385428, 0.5, 0)
            chromaRedCoefficients = SIMD4(0.5, -0.454153, -0.045847, 0)
        case .bt2020:
            lumaCoefficients = SIMD4(0.2627, 0.6780, 0.0593, 0)
            chromaBlueCoefficients = SIMD4(-0.139630, -0.360370, 0.5, 0)
            chromaRedCoefficients = SIMD4(0.5, -0.459786, -0.040214, 0)
        }

        switch range {
        case .full:
            // Y 占满 [0,255]；色度以 128 为中心，占满 [1,255]。
            scaleBias = SIMD4(1.0, 0.0, 1.0, 128.0 / 255.0)
        case .video:
            // Y 落在 [16,235]，色度落在 [16,240]，即以 128 为中心 ±112。
            scaleBias = SIMD4(219.0 / 255.0, 16.0 / 255.0, 224.0 / 255.0, 128.0 / 255.0)
        }
    }
}
