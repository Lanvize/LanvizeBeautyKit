//
//  LBImagePickerDelegate.swift
//  LanjingBeautyFliter
//
//  Created by Cursor Agent on 2026/6/4.
//

import UIKit
import Photos
import PhotosUI
import UniformTypeIdentifiers
import TZImagePickerController

/// TZImagePickerController 的 Swift 封装，方便在 SwiftUI 项目中使用
class LBImagePickerDelegate: NSObject, TZImagePickerControllerDelegate {
    
    // MARK: - Callbacks
    var onPhotosSelected: (([UIImage], [Any]) -> Void)?
    var onCancel: (() -> Void)?
    var onVideoSelected: ((UIImage, PHAsset) -> Void)?

    // MARK: - Display Filtering

    /// 是否从相册九宫格中隐藏视频资源。
    /// 本地 fork 的 TZImagePickerController 已改为 "unfiltered"，`allowPickingVideo = false`
    /// 不再隐藏视频，只能通过委托 `isAssetCanBeDisplayed:` 做显示级过滤。虚拟背景等仅图片
    /// 场景置为 true；允许视频的场景（如「重选素材」）保持 false。
    var hidesVideoAssets: Bool = false

    // MARK: - TZImagePickerControllerDelegate

    /// fork 官方的显示过滤钩子：返回 false 的资源不会出现在九宫格中。
    /// 注意：不实现已废弃的 `isAssetCanSelect:`，避免在 `assetModelWithAsset:` 中相互覆盖。
    func isAssetCanBeDisplayed(_ asset: PHAsset) -> Bool {
        if hidesVideoAssets && asset.mediaType == .video {
            return false
        }
        return true
    }
    
    
    func imagePickerController(
        _ picker: TZImagePickerController,
        didFinishPickingPhotos photos: [UIImage],
        sourceAssets assets: [Any],
        isSelectOriginalPhoto: Bool
    ) {
        onPhotosSelected?(photos, assets)
    }
    
    func imagePickerController(
        _ picker: TZImagePickerController,
        didFinishPickingVideo coverImage: UIImage,
        sourceAssets asset: PHAsset
    ) {
        onVideoSelected?(coverImage, asset)
    }
    
    func tz_imagePickerControllerDidCancel(_ picker: TZImagePickerController) {
        onCancel?()
    }
}

// MARK: - Helper Functions

/// 显示图片选择器
/// - Parameters:
///   - maxCount: 最大选择数量
///   - delegate: 回调代理
///   - from: 展示的视图控制器
func showImagePicker(
    maxCount: Int = 9,
    columnNum: Int = 3,
    pushPhotoPickerVc: Bool = true,
    delegate: LBImagePickerDelegate,
    from viewController: UIViewController
) {
    let picker = TZImagePickerController(maxImagesCount: maxCount, columnNumber: columnNum, delegate: delegate, pushPhotoPickerVc: pushPhotoPickerVc)
    
    // 配置选项 - 仅允许从相册选择，禁用拍照
    picker?.allowPickingVideo = true
    picker?.allowPickingImage = true
    picker?.allowTakePicture = false
    picker?.allowTakeVideo = false
    picker?.allowPreview = true
    picker?.showSelectedIndex = true
    picker?.showPhotoCannotSelectLayer = false
    
    // 按钮文字
    picker?.doneBtnTitleStr = "完成"
    picker?.cancelBtnTitleStr = "取消"
    picker?.previewBtnTitleStr = "预览"
    picker?.fullImageBtnTitleStr = "原图"
    
    // 颜色配置
    picker?.naviBgColor = .white
    picker?.naviTitleColor = .black
    picker?.oKButtonTitleColorNormal = UIColor(red: 83/255, green: 179/255, blue: 17/255, alpha: 1.0)
    
    viewController.present(picker!, animated: true)
}

/// 显示单张图片选择器（可裁剪）
/// - Parameters:
///   - allowCrop: 是否允许裁剪
///   - delegate: 回调代理
///   - from: 展示的视图控制器
///   - allowPickingVideo: 是否允许选择视频，默认 false
func showSingleImagePicker(
    allowCrop: Bool = false,
    delegate: LBImagePickerDelegate,
    from viewController: UIViewController,
    allowPickingVideo: Bool = false
) {
    // fork 版 TZ 为 unfiltered，`allowPickingVideo` 不再控制“是否显示视频”；显示级过滤
    // 走委托 `isAssetCanBeDisplayed:`，此处据 allowPickingVideo 同步开关（present 前设置，
    // 早于选择器异步取数，确保生效）。
    delegate.hidesVideoAssets = !allowPickingVideo

    let picker = TZImagePickerController(maxImagesCount: 1, columnNumber: 4, delegate: delegate, pushPhotoPickerVc: true)
    
  picker?.allowPickingImage = true
  picker?.allowPickingVideo = allowPickingVideo
  picker?.allowTakePicture = false
  picker?.allowTakeVideo = false
  picker?.allowPreview = false
  picker?.showSelectedIndex = true
  picker?.showPhotoCannotSelectLayer = false
  picker?.showSelectBtn = true
  picker?.allowCrop = false
    
    if allowCrop {
        // 裁剪配置
        picker?.cropRectPortrait = CGRect(x: 0, y: (UIScreen.main.bounds.height - UIScreen.main.bounds.width) / 2, width: UIScreen.main.bounds.width, height: UIScreen.main.bounds.width)
        picker?.needCircleCrop = false
    }
    
    viewController.present(picker!, animated: true)
}

// MARK: - PHPicker Video Selection

/// PHPicker 选择视频的回调
typealias PHPickerVideoCompletion = (Result<URL, Error>) -> Void

/// 显示 PHPicker 选择视频（iOS 14+ 原生方式）
/// - Parameters:
///   - delegate: 实现 PHPickerViewController 代理的对象
///   - from: 展示的视图控制器
/// - Note: PHPicker 会自动处理权限，失败时会提示用户
func showPHPickerForVideo(
    delegate: PHPickerViewControllerDelegate,
    from viewController: UIViewController
) {
    var config = PHPickerConfiguration(photoLibrary: .shared())
    config.filter = .videos
    config.selectionLimit = 1
    config.preferredAssetRepresentationMode = .current

    let picker = PHPickerViewController(configuration: config)
    picker.delegate = delegate
    viewController.present(picker, animated: true)
}

// MARK: - UIDocumentPicker for Video

/// DocumentPicker 选择视频的回调
typealias DocumentPickerVideoCompletion = (Result<URL, Error>) -> Void

/// 显示 DocumentPicker 选择视频文件
/// - Parameters:
///   - delegate: 实现 UIDocumentPickerDelegate 的对象
///   - from: 展示的视图控制器
func showDocumentPickerForVideo(
    delegate: UIDocumentPickerDelegate,
    from viewController: UIViewController
) {
    let supportedTypes: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: supportedTypes)
    picker.delegate = delegate
    picker.allowsMultipleSelection = false
    viewController.present(picker, animated: true)
}

// MARK: - Security-Scoped Bookmark Manager

/// VideoURLManager 负责处理视频 URL 的访问权限
/// 支持：
/// - Security-scoped bookmark 创建和恢复
/// - Document picker URL 访问
/// - 临时文件复制（作为 fallback）
final class VideoURLManager {

    /// 处理从 PHPicker/DocumentPicker 获取的视频 URL
    /// - Parameters:
    ///   - url: 来源 URL
    ///   - completion: 处理结果回调，包含可访问的本地 URL
    static func prepareVideoURL(_ url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        let accessing = url.startAccessingSecurityScopedResource()

        defer {
            if !accessing {
                // 如果 URL 不需要访问权限，则不需要停止访问
            }
        }

        // 检查 URL 是否可读
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            completion(.failure(VideoURLError.fileNotReadable))
            return
        }

        // 如果是 file:// URL 且不在 sandbox 内，直接返回
        if url.isFileURL && !url.path.starts(with: "/var/mobile") {
            completion(.success(url))
            return
        }

        // 如果是 iCloud/Photos 临时 URL，直接复制到临时目录
        if url.path.contains("tmp") || url.path.contains("Photos") || url.path.contains("PhotoCloud") {
            copyToTemporary(url: url, completion: completion)
            return
        }

        // 创建 security-scoped bookmark 以便后续访问
        do {
            let bookmarkData = try url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(bookmarkData, forKey: "videoURLBookmark_\(url.lastPathComponent)")
            completion(.success(url))
        } catch {
            // Bookmark 创建失败，尝试直接复制
            copyToTemporary(url: url, completion: completion)
        }
    }

    /// 从 security-scoped bookmark 恢复 URL
    static func restoreURL(fromBookmark bookmarkData: Data) -> URL? {
        var isStale = false
        do {
            let url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            return url
        } catch {
            print("[VideoURLManager] Failed to restore URL from bookmark: \(error)")
            return nil
        }
    }

    /// 将视频复制到临时目录
    private static func copyToTemporary(url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        let tempDir = FileManager.default.temporaryDirectory
        let fileName = "video_\(UUID().uuidString).\(url.pathExtension)"
        let destURL = tempDir.appendingPathComponent(fileName)

        DispatchQueue.global(qos: .userInitiated).async {
            // 停止安全域访问（如果正在访问）
            url.stopAccessingSecurityScopedResource()

            do {
                try FileManager.default.copyItem(at: url, to: destURL)
                DispatchQueue.main.async {
                    completion(.success(destURL))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    /// 清理临时视频文件
    static func cleanupTemporaryVideos() {
        let tempDir = FileManager.default.temporaryDirectory
        do {
            let contents = try FileManager.default.contentsOfDirectory(
                at: tempDir,
                includingPropertiesForKeys: nil
            )
            for file in contents where file.lastPathComponent.hasPrefix("video_") {
                try? FileManager.default.removeItem(at: file)
            }
        } catch {
            print("[VideoURLManager] Failed to cleanup temp videos: \(error)")
        }
    }
}

// MARK: - Video URL Errors

enum VideoURLError: LocalizedError {
    case fileNotReadable
    case bookmarkCreationFailed
    case accessDenied

    var errorDescription: String? {
        switch self {
        case .fileNotReadable:
            return "无法读取视频文件"
        case .bookmarkCreationFailed:
            return "无法保存访问权限"
        case .accessDenied:
            return "访问被拒绝，请重新选择视频"
        }
    }
}
