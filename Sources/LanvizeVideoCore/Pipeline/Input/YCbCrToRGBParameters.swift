import Foundation
import simd

/// 与 `ColorConversion.metal` 里的同名结构逐字段对应。见 `ColorConversionParameters`
/// 关于「全部用 `SIMD4<Float>` 以消除两侧填充分歧」的说明。
///
/// ## 为什么是 public
///
/// 进程里有**两条** YCbCr→RGB 实现：Metal 的 `nv12ToBGRA`（入口归一化用），
/// 与 gpupixel 里 GLES2 的 NV12 双平面 shader（跨界 2 次降到 1 次的那条快路用）。
/// 两条各算一份系数的话，改了一边忘了另一边的表现是往返后整体偏色，而那种色偏
/// 既不报错也无从定位。
///
/// 于是本结构成为唯一来源：GL 那条路由 `withUnsafeFloats` 把**同一个实例的字节**
/// 交到 shader 的 uniform 里。不是「照抄同一张表」，而是同一份数据。
public struct YCbCrToRGBParameters {
    /// x = R←Cr, y = G←Cb, z = G←Cr, w = B←Cb
    public var coefficients: SIMD4<Float>
    /// x,y = 亮度 scale/bias；z,w = 色度 scale/bias
    public var scaleBias: SIMD4<Float>

    /// 由亮度权重 (Kr, Kg, Kb) 推导反变换系数，而不是抄一张常数表。
    ///
    /// 正变换的权重（`ColorConversionParameters`）与此处的反变换系数必须严格互逆。
    /// 两边各抄一张表时，改了一边忘了另一边的表现是往返后整体偏色——所以这里从权重算，
    /// 权重与正变换用的是同一组数。
    public init(matrix: VideoColorMatrix, range: VideoColorRange) {
        let (kr, kg, kb): (Float, Float, Float)
        switch matrix {
        case .bt601: (kr, kg, kb) = (0.299, 0.587, 0.114)
        case .bt709: (kr, kg, kb) = (0.2126, 0.7152, 0.0722)
        case .bt2020: (kr, kg, kb) = (0.2627, 0.6780, 0.0593)
        }

        coefficients = SIMD4(
            2 * (1 - kr),                 // R ← Cr
            -2 * kb * (1 - kb) / kg,      // G ← Cb
            -2 * kr * (1 - kr) / kg,      // G ← Cr
            2 * (1 - kb)                  // B ← Cb
        )

        // 与正变换共用同一套 scale/bias 定义，反解时做除法而非乘法。
        switch range {
        case .full:
            scaleBias = SIMD4(1.0, 0.0, 1.0, 128.0 / 255.0)
        case .video:
            scaleBias = SIMD4(219.0 / 255.0, 16.0 / 255.0, 224.0 / 255.0, 128.0 / 255.0)
        }
    }

    /// 以 8 个连续 `Float` 的形式借出本实例：前 4 个是 `coefficients`，后 4 个是 `scaleBias`。
    ///
    /// 给的是 C 接口（gpupixel 的 NV12 纹理入口）。用它而不是让调用方自己拆成
    /// `[Float]`：拆一次就多一个可以写错顺序的地方，而写错的表现是偏色而非报错。
    ///
    /// 连续性来自 `SIMD4<Float>` 是 16 字节、对齐 16，两个相接没有填充。Metal 侧
    /// 早已依赖同一事实（`setBytes` 直接传整个结构体），
    /// 由 `YCbCrToRGBParametersTests` 钉住。
    ///
    /// - Important: 指针仅在 `body` 内有效。
    public func withUnsafeFloats<R>(_ body: (UnsafePointer<Float>) throws -> R) rethrows -> R {
        var copy = self
        return try withUnsafeBytes(of: &copy) { raw in
            // 强制解包：`raw` 来自一个非空结构体的存储，baseAddress 不可能为 nil。
            try body(raw.bindMemory(to: Float.self).baseAddress!)
        }
    }
}
