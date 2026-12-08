import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 逐像素差异热力图。
///
/// 存在的理由是 PSNR/SSIM 都是标量：它们能告诉你「有差异」，不能告诉你差异**在哪**。
/// 而差异的位置本身就是诊断信息——集中在一条边通常是 stride / 半像素偏移，
/// 集中在人脸区域是滤镜行为变化，均匀撒开是精度或色彩转换差异。
public struct DifferenceHeatmap {

    /// 差值放大倍数。
    ///
    /// 默认 16 而不是 1：真正需要排查的差异往往只有 1–3 个 LSB，按原值渲染出来是一片纯黑，
    /// 看不出任何东西。放大后 1 LSB 即可见。代价是 16 以上的差值会饱和到色标顶端，
    /// 所以定量结论要看 `FrameComparison`，热力图只用于定位。
    public var gain: Double

    public init(gain: Double = 16) {
        self.gain = gain
    }

    /// 生成热力图。两帧须同尺寸、同为 32BGRA。
    ///
    /// 色标：黑（无差异）→ 蓝 → 青 → 绿 → 黄 → 红（饱和）。
    public func makeImage(_ lhs: CVPixelBuffer, _ rhs: CVPixelBuffer) throws -> CGImage {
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
        for buffer in [lhs, rhs] {
            let format = CVPixelBufferGetPixelFormatType(buffer)
            guard format == kCVPixelFormatType_32BGRA else {
                throw FrameComparatorError.unsupportedFormat(format)
            }
        }

        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * height)

        try withLockedBytes(lhs) { lhsBase, lhsStride in
            try withLockedBytes(rhs) { rhsBase, rhsStride in
                for y in 0..<height {
                    let lhsRow = lhsBase.advanced(by: y * lhsStride)
                        .assumingMemoryBound(to: UInt8.self)
                    let rhsRow = rhsBase.advanced(by: y * rhsStride)
                        .assumingMemoryBound(to: UInt8.self)
                    for x in 0..<width {
                        let offset = x * 4
                        let db = abs(Int(lhsRow[offset]) - Int(rhsRow[offset]))
                        let dg = abs(Int(lhsRow[offset + 1]) - Int(rhsRow[offset + 1]))
                        let dr = abs(Int(lhsRow[offset + 2]) - Int(rhsRow[offset + 2]))
                        let magnitude = min(1.0,
                                            Double(max(dr, max(dg, db))) * gain / 255.0)
                        let color = Self.rampColor(magnitude)
                        let destination = y * bytesPerRow + offset
                        rgba[destination] = color.0
                        rgba[destination + 1] = color.1
                        rgba[destination + 2] = color.2
                        rgba[destination + 3] = 255
                    }
                }
            }
        }

        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else {
            throw DifferenceHeatmapError.imageCreationFailed
        }
        return image
    }

    public func writePNG(_ lhs: CVPixelBuffer,
                         _ rhs: CVPixelBuffer,
                         to url: URL) throws {
        let image = try makeImage(lhs, rhs)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else {
            throw DifferenceHeatmapError.destinationCreationFailed(url)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw DifferenceHeatmapError.encodingFailed(url)
        }
    }

    /// 黑→蓝→青→绿→黄→红。刻意从黑起步：绝大多数像素应当无差异，
    /// 让「无差异」落在纯黑上，有差异的地方才跳得出来。
    private static func rampColor(_ magnitude: Double) -> (UInt8, UInt8, UInt8) {
        let stops: [(Double, (Double, Double, Double))] = [
            (0.0, (0, 0, 0)),
            (0.2, (0, 0, 255)),
            (0.4, (0, 255, 255)),
            (0.6, (0, 255, 0)),
            (0.8, (255, 255, 0)),
            (1.0, (255, 0, 0))
        ]
        if magnitude <= 0 { return (0, 0, 0) }
        for index in 1..<stops.count {
            let (upperStop, upperColor) = stops[index]
            guard magnitude <= upperStop else { continue }
            let (lowerStop, lowerColor) = stops[index - 1]
            let t = (magnitude - lowerStop) / (upperStop - lowerStop)
            return (
                UInt8(lowerColor.0 + (upperColor.0 - lowerColor.0) * t),
                UInt8(lowerColor.1 + (upperColor.1 - lowerColor.1) * t),
                UInt8(lowerColor.2 + (upperColor.2 - lowerColor.2) * t)
            )
        }
        return (255, 0, 0)
    }
}

public enum DifferenceHeatmapError: Error, CustomStringConvertible {
    case imageCreationFailed
    case destinationCreationFailed(URL)
    case encodingFailed(URL)

    public var description: String {
        switch self {
        case .imageCreationFailed:
            return "CGImage 构造失败。"
        case .destinationCreationFailed(let url):
            return "无法为 \(url.path) 创建 PNG 输出。"
        case .encodingFailed(let url):
            return "PNG 编码失败：\(url.path)。"
        }
    }
}
