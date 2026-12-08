import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import LanvizeVideoCore

/// 一段可重放的帧序列。
///
/// 「不依赖相机」是这个抽象的全部意义：相机驱动的链路无法逐帧复现，也就无法用来判定
/// 一次改造是否逐像素一致。这里的每个实现都必须做到同样输入产出同样序列。
public protocol FrameSequenceSource: AnyObject {
    /// 帧数，未知时为 nil（如流式解码）。
    var frameCount: Int? { get }

    /// 取下一帧。返回 nil 表示序列结束。
    ///
    /// 产出的缓冲必须是 IOSurface 背书的——否则 `GPUContext.makeFrame` 会抛错，
    /// 而那正是我们要保持的不变量。
    func nextFrame() throws -> (pixelBuffer: CVPixelBuffer, timestamp: CMTime)?

    /// 回到序列开头，用于同一素材跑多个后端做 A/B。
    func reset() throws
}

// MARK: - 合成源

public enum SyntheticPattern: Sendable {
    /// 水平/垂直渐变 + 每帧相位偏移。覆盖全色域，对色彩转换误差敏感。
    case gradient
    /// 棋盘格。高频边缘，对采样偏移（半像素错位）敏感。
    case checkerboard(cellSize: Int)
    /// 纯色，逐帧变化。用于验证范围（video/full）处理。
    case solid
}

/// 程序生成的帧序列。
///
/// 存在的理由是 1.1 的录制素材需要真机和人工录制，而 CI 与模拟器上也需要能跑回放验证。
/// 合成图案换不来真实人脸的效果评审，但足以验证「零拷贝改造不改变像素」这一类结论。
public final class SyntheticFrameSource: FrameSequenceSource {

    public let width: Int
    public let height: Int
    public let frameCount: Int?
    private let pattern: SyntheticPattern
    private let frameRate: Int32
    private let pool: CVPixelBufferPool
    private var index = 0

    public init(width: Int = 1280,
                height: Int = 720,
                frameCount: Int = 60,
                frameRate: Int32 = 30,
                pattern: SyntheticPattern = .gradient) throws {
        self.width = width
        self.height = height
        self.frameCount = frameCount
        self.frameRate = frameRate
        self.pattern = pattern

        self.pool = try makeReplayPixelBufferPool(format: .bgra,
                                                 width: width,
                                                 height: height)
    }

    public func reset() throws {
        index = 0
    }

    public func nextFrame() throws -> (pixelBuffer: CVPixelBuffer, timestamp: CMTime)? {
        guard let frameCount, index < frameCount else { return nil }

        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw ReplayError.pixelBufferAllocationFailed(status)
        }

        try fill(buffer, frameIndex: index)
        let timestamp = CMTime(value: CMTimeValue(index), timescale: frameRate)
        index += 1
        return (buffer, timestamp)
    }

    private func fill(_ buffer: CVPixelBuffer, frameIndex: Int) throws {
        let status = CVPixelBufferLockBaseAddress(buffer, [])
        guard status == kCVReturnSuccess else {
            throw FrameComparatorError.lockFailed(status)
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw FrameComparatorError.missingBaseAddress
        }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let phase = frameIndex

        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let (b, g, r) = component(x: x, y: y, phase: phase)
                let offset = x * 4
                row[offset] = b
                row[offset + 1] = g
                row[offset + 2] = r
                row[offset + 3] = 255
            }
        }
    }

    private func component(x: Int, y: Int, phase: Int) -> (UInt8, UInt8, UInt8) {
        switch pattern {
        case .gradient:
            let r = UInt8((x * 255 / max(1, width - 1) + phase) % 256)
            let g = UInt8((y * 255 / max(1, height - 1) + phase * 2) % 256)
            let b = UInt8(((x + y) * 255 / max(1, width + height - 2) + phase * 3) % 256)
            return (b, g, r)
        case .checkerboard(let cellSize):
            let size = max(1, cellSize)
            let isLight = ((x / size) + (y / size) + phase) % 2 == 0
            let value: UInt8 = isLight ? 235 : 16
            return (value, value, value)
        case .solid:
            let value = UInt8((phase * 7) % 256)
            return (value, value, value)
        }
    }
}

// MARK: - 视频文件源

/// 以 `AVAssetReader` 逐帧解码固定素材。对应 1.1 的录制样本集。
public final class VideoFileFrameSource: FrameSequenceSource {

    private let url: URL
    private let outputFormat: OSType
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?

    /// 未知：`AVAssetReader` 不预先给出精确帧数，估算值会让「回放了多少帧」这类断言失真。
    public let frameCount: Int? = nil

    /// - Parameter outputFormat: 解码输出格式。默认 32BGRA，与比较器的输入要求一致。
    public init(url: URL, outputFormat: OSType = kCVPixelFormatType_32BGRA) throws {
        self.url = url
        self.outputFormat = outputFormat
        try reset()
    }

    public func reset() throws {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else {
            throw ReplayError.noVideoTrack(url)
        }

        let newReader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: outputFormat,
            // 必须显式索要 IOSurface 背书：缺了它解码结果是纯 CPU 内存，
            // 无法绑定纹理，整条纹理原生链路的前提就不成立。
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let newOutput = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        newOutput.alwaysCopiesSampleData = false
        guard newReader.canAdd(newOutput) else {
            throw ReplayError.readerConfigurationFailed(url)
        }
        newReader.add(newOutput)
        guard newReader.startReading() else {
            throw ReplayError.readerStartFailed(newReader.error)
        }

        reader = newReader
        output = newOutput
    }

    public func nextFrame() throws -> (pixelBuffer: CVPixelBuffer, timestamp: CMTime)? {
        guard let reader, let output else { return nil }
        guard let sample = output.copyNextSampleBuffer() else {
            if reader.status == .failed {
                throw ReplayError.readerFailed(reader.error)
            }
            return nil
        }
        guard let buffer = CMSampleBufferGetImageBuffer(sample) else {
            return try nextFrame()
        }
        return (buffer, CMSampleBufferGetPresentationTimeStamp(sample))
    }
}
