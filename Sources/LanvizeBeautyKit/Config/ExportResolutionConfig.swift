import Foundation

/// 导出相关的全局配置。
///
/// 拍照与视频均采用「所见即所得」：直接保存/导出预览当前帧，不再提供分辨率/质量选择器。
/// 视频导出仍需一个编码尺寸档位（`VideoAssetWriter.calculateOutputSize` 依赖），默认取原始分辨率。
public enum ExportResolutionConfig {
  /// 视频导出使用的默认质量（编码尺寸）。默认 `.original` 最贴合所见即所得。
  public static let defaultVideoQuality: VideoExportQuality = .original
}
