import CoreVideo
import Foundation
import LanvizeVideoCore

public struct ChannelPSNR: Equatable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }
}

public struct FrameComparison: Sendable {
    public let width: Int
    public let height: Int

    /// RGB 三通道合并的 PSNR（dB）。两帧完全一致时为 `.infinity`。
    public let psnr: Double
    public let channelPSNR: ChannelPSNR

    /// 亮度平面上的 SSIM，值域 `[-1, 1]`，1 为完全一致。
    public let ssim: Double

    /// 单通道绝对差的最大值，值域 `[0, 255]`。
    public let maxAbsoluteDifference: Int

    /// 至少有一个参与比较的通道不相等的像素数。
    public let differingPixelCount: Int

    public var totalPixelCount: Int { width * height }

    /// 逐像素完全一致。第 7 组（出入口零拷贝）不改算法，任何 `false` 都是缺陷。
    public var isPixelIdentical: Bool { differingPixelCount == 0 }

    public var differingPixelRatio: Double {
        totalPixelCount == 0 ? 0 : Double(differingPixelCount) / Double(totalPixelCount)
    }
}

extension FrameComparison: CustomStringConvertible {
    public var description: String {
        let psnrText = psnr.isInfinite ? "∞" : String(format: "%.2f", psnr)
        return String(
            format: "%dx%d  PSNR %@ dB  SSIM %.6f  maxΔ %d  差异像素 %d/%d (%.4f%%)",
            width, height, psnrText, ssim,
            maxAbsoluteDifference, differingPixelCount, totalPixelCount,
            differingPixelRatio * 100
        )
    }
}

public enum FrameComparatorError: Error, CustomStringConvertible {
    case unsupportedFormat(OSType)
    case dimensionMismatch(lhs: (width: Int, height: Int), rhs: (width: Int, height: Int))
    case lockFailed(CVReturn)
    case missingBaseAddress

    public var description: String {
        switch self {
        case .unsupportedFormat(let fourCC):
            return """
            比较器仅支持 32BGRA，收到 \(FourCharCodeDescription(fourCC))。\
            YCbCr 帧请先经 InputNormalizer 归一化再比较——在子采样的色度平面上做 PSNR/SSIM，\
            色度误差会被按 1/4 面积稀释，读数偏乐观。
            """
        case .dimensionMismatch(let lhs, let rhs):
            return "尺寸不匹配：\(lhs.width)x\(lhs.height) 对 \(rhs.width)x\(rhs.height)。"
        case .lockFailed(let status):
            return "CVPixelBufferLockBaseAddress 失败，status=\(status)。"
        case .missingBaseAddress:
            return "CVPixelBufferGetBaseAddress 返回 nil。"
        }
    }
}

func FourCharCodeDescription(_ code: OSType) -> String {
    let bytes = [
        UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF),
        UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)
    ]
    let printable = bytes.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
    guard printable, let text = String(bytes: bytes, encoding: .ascii) else {
        return "0x\(String(code, radix: 16))"
    }
    return "'\(text)'"
}

/// 逐帧视觉 diff：PSNR / SSIM / 逐像素一致判定。
///
/// 纯 CPU 实现，供离线验收使用，不在实时路径上跑。
public struct FrameComparator {

    /// 是否把 alpha 计入比较。
    ///
    /// 默认不计。链路里的 BGRA alpha 并不承载信息（GL 后端渲染时 `glClearColor` 的 alpha
    /// 为 1，Metal 路径则取决于各 kernel 是否写 alpha），把它计入会让本该判定为一致的两帧
    /// 因为一个无意义通道而失败。若要验证缓冲逐字节一致，显式置 `true`。
    public var includesAlpha: Bool

    /// SSIM 窗口边长与步长。
    ///
    /// 用的是均匀权重滑窗，而非参考实现（Wang 2004）的 11x11 高斯窗。差别要说清：
    /// **两者的绝对读数不可互相比较**。这里的用途是回归检测——同一实现下的前后对比，
    /// 均匀窗足够且快得多。若要与论文或外部工具的数值对齐，须换成高斯窗。
    public var ssimWindowSize: Int
    public var ssimWindowStride: Int

    public init(includesAlpha: Bool = false,
                ssimWindowSize: Int = 8,
                ssimWindowStride: Int = 4) {
        self.includesAlpha = includesAlpha
        self.ssimWindowSize = ssimWindowSize
        self.ssimWindowStride = ssimWindowStride
    }

    public func compare(_ lhs: VideoFrame, _ rhs: VideoFrame) throws -> FrameComparison {
        try compare(lhs.pixelBuffer, rhs.pixelBuffer)
    }

    public func compare(_ lhs: CVPixelBuffer, _ rhs: CVPixelBuffer) throws -> FrameComparison {
        for buffer in [lhs, rhs] {
            let format = CVPixelBufferGetPixelFormatType(buffer)
            guard format == kCVPixelFormatType_32BGRA else {
                throw FrameComparatorError.unsupportedFormat(format)
            }
        }

        let width = CVPixelBufferGetWidth(lhs)
        let height = CVPixelBufferGetHeight(lhs)
        guard width == CVPixelBufferGetWidth(rhs),
              height == CVPixelBufferGetHeight(rhs)
        else {
            throw FrameComparatorError.dimensionMismatch(
                lhs: (width, height),
                rhs: (CVPixelBufferGetWidth(rhs), CVPixelBufferGetHeight(rhs))
            )
        }

        return try withLockedBytes(lhs) { lhsBase, lhsStride in
            try withLockedBytes(rhs) { rhsBase, rhsStride in
                accumulate(lhsBase: lhsBase, lhsStride: lhsStride,
                           rhsBase: rhsBase, rhsStride: rhsStride,
                           width: width, height: height)
            }
        }
    }

    // MARK: - 统计

    private func accumulate(lhsBase: UnsafeRawPointer, lhsStride: Int,
                            rhsBase: UnsafeRawPointer, rhsStride: Int,
                            width: Int, height: Int) -> FrameComparison {
        // 平方误差用 UInt64 累加而非 Double：1080p 全黑对全白的极端情形下总和约 3.2e11，
        // 远超 Double 的 2^53 整数精确表示上限之内，但逐次累加的舍入会漂。整数累加无此问题。
        var squaredError = [UInt64](repeating: 0, count: 3)
        var maxAbsDiff = 0
        var differingPixels = 0

        var lumaLHS = [Float](repeating: 0, count: width * height)
        var lumaRHS = [Float](repeating: 0, count: width * height)

        for y in 0..<height {
            let lhsRow = lhsBase.advanced(by: y * lhsStride)
                .assumingMemoryBound(to: UInt8.self)
            let rhsRow = rhsBase.advanced(by: y * rhsStride)
                .assumingMemoryBound(to: UInt8.self)

            for x in 0..<width {
                let offset = x * 4
                // 内存序为 B,G,R,A。
                let lb = Int(lhsRow[offset]), lg = Int(lhsRow[offset + 1])
                let lr = Int(lhsRow[offset + 2]), la = Int(lhsRow[offset + 3])
                let rb = Int(rhsRow[offset]), rg = Int(rhsRow[offset + 1])
                let rr = Int(rhsRow[offset + 2]), ra = Int(rhsRow[offset + 3])

                let dr = lr - rr, dg = lg - rg, db = lb - rb
                squaredError[0] += UInt64(dr * dr)
                squaredError[1] += UInt64(dg * dg)
                squaredError[2] += UInt64(db * db)

                var pixelMax = max(abs(dr), max(abs(dg), abs(db)))
                if includesAlpha {
                    pixelMax = max(pixelMax, abs(la - ra))
                }
                if pixelMax > 0 {
                    differingPixels += 1
                    maxAbsDiff = max(maxAbsDiff, pixelMax)
                }

                let index = y * width + x
                lumaLHS[index] = luma(r: lr, g: lg, b: lb)
                lumaRHS[index] = luma(r: rr, g: rg, b: rb)
            }
        }

        let pixelCount = Double(width * height)
        let channelPSNR = ChannelPSNR(
            red: psnrValue(squaredError: squaredError[0], sampleCount: pixelCount),
            green: psnrValue(squaredError: squaredError[1], sampleCount: pixelCount),
            blue: psnrValue(squaredError: squaredError[2], sampleCount: pixelCount)
        )
        let combined = psnrValue(
            squaredError: squaredError[0] + squaredError[1] + squaredError[2],
            sampleCount: pixelCount * 3
        )

        return FrameComparison(
            width: width,
            height: height,
            psnr: combined,
            channelPSNR: channelPSNR,
            ssim: ssimValue(lumaLHS, lumaRHS, width: width, height: height),
            maxAbsoluteDifference: maxAbsDiff,
            differingPixelCount: differingPixels
        )
    }

    private func luma(r: Int, g: Int, b: Int) -> Float {
        // BT.601 亮度权重。SSIM 在显示域亮度上计算，与传输用的 YCbCr 矩阵无关。
        0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
    }

    /// 完全一致时 MSE 为 0，PSNR 数学上为无穷。返回 `.infinity` 而不是截断成某个大数值——
    /// 「一致」与「非常接近」是需要区分的两种结论。
    private func psnrValue(squaredError: UInt64, sampleCount: Double) -> Double {
        guard squaredError > 0 else { return .infinity }
        let mse = Double(squaredError) / sampleCount
        return 10 * log10((255.0 * 255.0) / mse)
    }

    private func ssimValue(_ lhs: [Float], _ rhs: [Float],
                           width: Int, height: Int) -> Double {
        let windowSize = min(ssimWindowSize, min(width, height))
        guard windowSize >= 2, ssimWindowStride >= 1 else { return .nan }

        let c1 = pow(0.01 * 255.0, 2)
        let c2 = pow(0.03 * 255.0, 2)
        let sampleCount = Double(windowSize * windowSize)

        var total = 0.0
        var windows = 0

        var originY = 0
        while originY + windowSize <= height {
            var originX = 0
            while originX + windowSize <= width {
                var sumL = 0.0, sumR = 0.0
                var sumLL = 0.0, sumRR = 0.0, sumLR = 0.0

                for dy in 0..<windowSize {
                    let rowStart = (originY + dy) * width + originX
                    for dx in 0..<windowSize {
                        let l = Double(lhs[rowStart + dx])
                        let r = Double(rhs[rowStart + dx])
                        sumL += l
                        sumR += r
                        sumLL += l * l
                        sumRR += r * r
                        sumLR += l * r
                    }
                }

                let meanL = sumL / sampleCount
                let meanR = sumR / sampleCount
                // 无偏估计（除以 N-1），与参考实现一致。
                let denominator = sampleCount - 1
                let varL = max(0, (sumLL - sumL * meanL) / denominator)
                let varR = max(0, (sumRR - sumR * meanR) / denominator)
                let covariance = (sumLR - sumL * meanR) / denominator

                let numerator = (2 * meanL * meanR + c1) * (2 * covariance + c2)
                let denom = (meanL * meanL + meanR * meanR + c1) * (varL + varR + c2)
                total += denom == 0 ? 1 : numerator / denom
                windows += 1

                originX += ssimWindowStride
            }
            originY += ssimWindowStride
        }

        return windows == 0 ? .nan : total / Double(windows)
    }
}

// MARK: - 加锁读取

func withLockedBytes<T>(_ buffer: CVPixelBuffer,
                        _ body: (UnsafeRawPointer, Int) throws -> T) throws -> T {
    let status = CVPixelBufferLockBaseAddress(buffer, .readOnly)
    guard status == kCVReturnSuccess else {
        throw FrameComparatorError.lockFailed(status)
    }
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

    guard let base = CVPixelBufferGetBaseAddress(buffer) else {
        throw FrameComparatorError.missingBaseAddress
    }
    return try body(UnsafeRawPointer(base), CVPixelBufferGetBytesPerRow(buffer))
}
