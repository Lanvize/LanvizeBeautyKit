import Foundation
import LanvizeVideoCore
import Metal

/// 让 `GLBeautyProcessor` 在 `FrameProcessor` 契约下使用固定媒体时刻。
///
/// `mediaTime: nil` 让引擎改用墙钟。动图贴纸按真实时间推进，同一段素材两次回放
/// 产出不同结果。本类把时刻钉住。
///
/// 关键点由 SDK 在 `processAsTexture` 里同步检测，调用方不再注入坐标。
public final class DeterministicGLBeautyProcessor: FrameProcessor {

    private let processor: GLBeautyProcessor
    private let mediaTime: Double
    private let bindsInputAsTexture: Bool

    /// - Parameters:
    ///   - mediaTime: 每帧的媒体时刻，秒。默认 0，即所有帧取同一时刻。
    ///   - bindsInputAsTexture: 每帧 encode 前写进底层处理器。对照上传与零拷贝入口时，
    ///     两个包装包同一个 `GLBeautyProcessor`，各持相反的值。标志必须在 encode 时写：
    ///     后构造的包装会覆盖先构造的。
    public init(processor: GLBeautyProcessor,
                mediaTime: Double = 0,
                bindsInputAsTexture: Bool = true) {
        self.processor = processor
        self.mediaTime = mediaTime
        self.bindsInputAsTexture = bindsInputAsTexture
    }

    public var commandBufferFidelity: CommandBufferFidelity {
        processor.commandBufferFidelity
    }

    public func encode(into commandBuffer: MTLCommandBuffer,
                       input: VideoFrame,
                       output: VideoFrame) throws {
        processor.bindsInputAsTexture = bindsInputAsTexture
        try processor.encode(into: commandBuffer,
                             input: input,
                             output: output,
                             mediaTime: mediaTime)
    }
}
