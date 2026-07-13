import AVFoundation
import CoreMedia

/// HDR→SDR 色彩归一化工具。
///
/// 项目的媒体管线（预览 + 导出）按 SDR (BT.709) 假设构建，而用户可能导入 HDR 视频
/// （HLG / PQ，BT.2020 色域）。若不做归一化，同一段 HDR 内容会在不同渲染路径下被解释
/// 成不同亮度（美颜路径被 GPUPixel 当 SDR 处理、原视频/bypass 路径被显示层按 HLG 解码），
/// 表现为「关闭美颜或看原视频时过曝」。
///
/// 本工具通过给 `AVMutableVideoComposition` 设置 BT.709 的 color properties，让 AVFoundation
/// 内置 compositor 在解码时自动完成 HDR→SDR tone mapping（见 WWDC20「Edit and play back HDR
/// video with AVFoundation」）。仅对 HDR 源生效；SDR 源返回 nil，调用方保持原有裸解码路径。
enum VideoColorNormalization {

    /// 判定资产是否为 HDR：取第一条视频轨判定。
    static func isHDR(asset: AVAsset) async -> Bool {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else {
            return false
        }
        return await isHDR(track: track)
    }

    /// 判定视频轨是否为 HDR：读取 `CMFormatDescription` 的 transfer function，
    /// 为 HLG 或 PQ 时视为 HDR。
    static func isHDR(track: AVAssetTrack) async -> Bool {
        guard let formatDescriptions = try? await track.load(.formatDescriptions) else {
            return false
        }
        for description in formatDescriptions {
            guard let raw = CMFormatDescriptionGetExtension(
                description,
                extensionKey: kCMFormatDescriptionExtension_TransferFunction
            ) else { continue }

            let transferFunction = raw as! CFString
            if CFEqual(transferFunction, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG)
                || CFEqual(transferFunction, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ) {
                return true
            }
        }
        return false
    }

    /// 为 HDR 源构建一个把内容 tone map 到 SDR BT.709 的 `AVMutableVideoComposition`。
    ///
    /// 该 composition **只做色彩 tone mapping、不做几何旋转**：项目的核心不变量是「像素永远
    /// 保持自然方向，旋转只用几何方式表达」（预览用图层 transform、导出用容器 transform、拍照
    /// 用 EXIF，统一由 `_currentRotation` 驱动）。而 `AVMutableVideoComposition(propertiesOf:)`
    /// 在现代 iOS 上会把源的 `preferredTransform` 烘焙进合成结果（输出摆正后的像素），这会与
    /// 管线的几何旋转叠加，导致竖屏视频多转 90° 显示成横屏。因此这里把 `renderSize` 设回自然
    /// 尺寸、并将 layer instruction 的 transform 重置为 identity，保证输出像素与 SDR 裸解码路径
    /// 一样处于自然方向，旋转仍由既有几何逻辑统一处理。
    ///
    /// - Returns: HDR 源返回配置好 709 color properties 且不含旋转的 composition；SDR 源或构建
    ///   失败返回 `nil`，调用方据此回退到裸解码路径（等价于原有 SDR 行为）。
    static func makeSDRVideoComposition(for asset: AVAsset) async -> AVMutableVideoComposition? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else {
            return nil
        }
        guard await isHDR(track: track) else { return nil }

        let composition: AVMutableVideoComposition?
        if #available(iOS 16.0, *) {
            composition = try? await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
        } else {
            composition = AVMutableVideoComposition(propertiesOf: asset)
        }
        guard let composition else { return nil }

        // 声明目标色彩空间为 SDR BT.709；AVFoundation compositor 据此自动做 HDR→SDR tone mapping。
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        // 保持像素自然方向：renderSize 用未变换的自然尺寸，并以 identity transform 覆盖 layer
        // instruction，抵消 (propertiesOf:) 默认烘焙的 preferredTransform 旋转。
        let naturalSize = (try? await track.load(.naturalSize)) ?? .zero
        let duration = (try? await asset.load(.duration)) ?? .zero
        if naturalSize.width > 0, naturalSize.height > 0 {
            composition.renderSize = naturalSize
        }
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layerInstruction.setTransform(.identity, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layerInstruction]
        composition.instructions = [instruction]

        return composition
    }
}
