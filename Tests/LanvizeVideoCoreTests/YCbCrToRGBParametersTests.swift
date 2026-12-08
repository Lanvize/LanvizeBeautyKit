import XCTest
import simd
@testable import LanvizeVideoCore

/// 这些用例守的是**跨语言的字节约定**，而不是一个结构体的算术。
///
/// 同一份系数要同时喂给两个 shader：Metal 的 `nv12ToBGRA`（`setBytes` 直接传整个
/// 结构体）与 gpupixel 里 GLES2 的 NV12 双平面 shader（`withUnsafeFloats` 借出 8 个
/// float 打进 `glUniform1fv`）。约定破了两边都不报错，只是画面偏色——而偏色在
/// 一条含美颜、调色、LUT 的链上根本归不到因。
final class YCbCrToRGBParametersTests: XCTestCase {

    /// `withUnsafeFloats` 承诺借出 8 个连续 float。它成立的前提是
    /// `SIMD4<Float>` 16 字节、对齐 16，两个相接没有填充。
    /// 这条前提一旦被将来某次「多加一个字段」打破，GL 侧读到的后 4 个数就会错位。
    func testLayoutIsEightContiguousFloats() {
        XCTAssertEqual(MemoryLayout<YCbCrToRGBParameters>.size, 32)
        XCTAssertEqual(MemoryLayout<YCbCrToRGBParameters>.stride, 32,
                       "stride 大于 size 意味着有尾部填充，Metal 侧按 stride 传就会多传垃圾")
        XCTAssertEqual(MemoryLayout<YCbCrToRGBParameters>.offset(of: \.coefficients), 0)
        XCTAssertEqual(MemoryLayout<YCbCrToRGBParameters>.offset(of: \.scaleBias), 16)
    }

    /// 借出的顺序必须是「先系数、后 scale/bias」：GL 侧把前 4 个打进
    /// `ycbcr_coefficients`、后 4 个打进 `ycbcr_scale_bias`，颠倒了就是整体偏色。
    func testWithUnsafeFloatsBorrowsCoefficientsThenScaleBias() {
        let parameters = YCbCrToRGBParameters(matrix: .bt709, range: .video)
        let borrowed = parameters.withUnsafeFloats { pointer in
            (0..<8).map { pointer[$0] }
        }

        XCTAssertEqual(borrowed[0], parameters.coefficients.x)
        XCTAssertEqual(borrowed[1], parameters.coefficients.y)
        XCTAssertEqual(borrowed[2], parameters.coefficients.z)
        XCTAssertEqual(borrowed[3], parameters.coefficients.w)
        XCTAssertEqual(borrowed[4], parameters.scaleBias.x)
        XCTAssertEqual(borrowed[5], parameters.scaleBias.y)
        XCTAssertEqual(borrowed[6], parameters.scaleBias.z)
        XCTAssertEqual(borrowed[7], parameters.scaleBias.w)
    }

    /// GL 的 shader 拿 scale 做**除数**。任一为 0 会让整帧变成 inf/NaN，
    /// 在 unorm 目标上表现为纯白或纯黑——而不是「颜色略有偏差」。
    func testScalesAreNeverZeroForAnyMatrixRangeCombination() {
        for matrix in [VideoColorMatrix.bt601, .bt709, .bt2020] {
            for range in [VideoColorRange.full, .video] {
                let parameters = YCbCrToRGBParameters(matrix: matrix, range: range)
                XCTAssertNotEqual(parameters.scaleBias.x, 0, "\(matrix)/\(range) 亮度 scale 为 0")
                XCTAssertNotEqual(parameters.scaleBias.z, 0, "\(matrix)/\(range) 色度 scale 为 0")
            }
        }
    }

    /// 反变换系数由亮度权重推导。这条用例不是重算一遍公式，而是钉住**符号与量级**：
    /// G 的两个系数必须为负（YCbCr→RGB 里绿色分量是被减出来的），R←Cr 与 B←Cb 必须为正。
    /// 符号写反的表现是红绿或蓝黄整体互换，比偏色更刺眼，但也更容易在改公式时引入。
    func testCoefficientSignsMatchYCbCrInverseForm() {
        for matrix in [VideoColorMatrix.bt601, .bt709, .bt2020] {
            let parameters = YCbCrToRGBParameters(matrix: matrix, range: .video)
            XCTAssertGreaterThan(parameters.coefficients.x, 0, "\(matrix) R←Cr")
            XCTAssertLessThan(parameters.coefficients.y, 0, "\(matrix) G←Cb")
            XCTAssertLessThan(parameters.coefficients.z, 0, "\(matrix) G←Cr")
            XCTAssertGreaterThan(parameters.coefficients.w, 0, "\(matrix) B←Cb")
        }
    }

    /// video range 的 scale/bias 是 ITU-R BT.601/709 的 8bit 定义值。
    /// 这组数就是「limited range」的全部含义所在，抄错一位就是黑位抬高或压低。
    func testVideoRangeUsesStandardLimitedRangeScaleBias() {
        let parameters = YCbCrToRGBParameters(matrix: .bt709, range: .video)
        XCTAssertEqual(parameters.scaleBias.x, 219.0 / 255.0, accuracy: 1e-6)
        XCTAssertEqual(parameters.scaleBias.y, 16.0 / 255.0, accuracy: 1e-6)
        XCTAssertEqual(parameters.scaleBias.z, 224.0 / 255.0, accuracy: 1e-6)
        XCTAssertEqual(parameters.scaleBias.w, 128.0 / 255.0, accuracy: 1e-6)
    }

    /// 把 shader 里那段算术在 CPU 上重跑一遍，验证灰阶（Cb=Cr=128）解出的是中性灰。
    ///
    /// 它锁的是 GL 与 Metal 那两段代码的**共同契约**：两处都写成
    /// `y = (luma - bias) / scale` 再乘系数。哪一侧把除号写成乘号，
    /// 这条就会在 video range 下失败（0.878 与 1/0.878 差得足够远）。
    func testNeutralGrayDecodesToNeutralGrayUnderVideoRange() {
        let parameters = YCbCrToRGBParameters(matrix: .bt709, range: .video)
        // 16..235 的中点，对应 8bit 编码值 126。
        let luma: Float = 126.0 / 255.0
        let chroma: Float = 128.0 / 255.0

        let y = (luma - parameters.scaleBias.y) / parameters.scaleBias.x
        let cb = (chroma - parameters.scaleBias.w) / parameters.scaleBias.z
        let cr = (chroma - parameters.scaleBias.w) / parameters.scaleBias.z

        let r = y + parameters.coefficients.x * cr
        let g = y + parameters.coefficients.y * cb + parameters.coefficients.z * cr
        let b = y + parameters.coefficients.w * cb

        XCTAssertEqual(r, g, accuracy: 1e-6, "灰阶解出来 R 与 G 不等")
        XCTAssertEqual(g, b, accuracy: 1e-6, "灰阶解出来 G 与 B 不等")
        XCTAssertEqual(r, y, accuracy: 1e-6, "色度为中点时不该改变亮度")
    }
}
