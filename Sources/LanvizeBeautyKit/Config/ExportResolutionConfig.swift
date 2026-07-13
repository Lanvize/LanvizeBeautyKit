import Foundation

/// 导出分辨率相关的全局配置。
///
/// 通过 `allowUserSelection` 控制视频/图片导出时是否让用户自行选择分辨率：
/// - `true`：弹出选择器，由用户挑选。
/// - `false`：跳过选择器，直接使用下方配置的默认分辨率导出。
public enum ExportResolutionConfig {
  /// 总开关：是否允许用户在导出时选择分辨率/质量。
  public static let allowUserSelection = false

  /// 关闭开关时，视频导出使用的默认质量。
  public static let defaultVideoQuality: VideoExportQuality = .original

  /// 关闭开关时，图片导出使用的默认分辨率。
  public static let defaultPhotoResolution: PhotoExportResolution = .original
}
