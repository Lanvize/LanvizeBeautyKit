//
//  VideoSelectionCoordinator.swift
//  LanjingBeautyFliter
//
//  Video selection coordinator for handling PHPicker and DocumentPicker.
//

import UIKit
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import SVProgressHUD

/// 视频选择协调器
/// 负责管理 PHPicker 和 UIDocumentPicker 的视频选择流程
final class VideoSelectionCoordinator: NSObject {

    // MARK: - Types

    typealias Completion = (Result<URL, Error>) -> Void

    // MARK: - Properties

    private let completion: Completion
    private var currentPicker: UIViewController?

    // MARK: - Init

    init(completion: @escaping Completion) {
        self.completion = completion
        super.init()
    }

    // MARK: - Public Methods

    func presentPHPicker(from viewController: UIViewController) {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .videos
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current

        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        currentPicker = picker
        viewController.present(picker, animated: true)
    }

    func presentDocumentPicker(from viewController: UIViewController) {
        let supportedTypes: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: supportedTypes)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        currentPicker = picker
        viewController.present(picker, animated: true)
    }
}

// MARK: - PHPickerViewControllerDelegate

extension VideoSelectionCoordinator: PHPickerViewControllerDelegate {

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        currentPicker = nil

        guard let result = results.first else {
            // User cancelled
            return
        }

        let itemProvider = result.itemProvider

        // Check if it's a video
        if itemProvider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
            loadVideo(from: itemProvider)
        } else {
            completion(.failure(VideoSelectionError.notAVideo))
        }
    }

    private func loadVideo(from provider: NSItemProvider) {

        provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { [weak self] url, error in
            DispatchQueue.main.async {
                SVProgressHUD.dismiss()

                if let error = error {
                    self?.completion(.failure(error))
                    return
                }

                guard let sourceURL = url else {
                    self?.completion(.failure(VideoSelectionError.urlLoadFailed))
                    return
                }

                // Copy to temp directory since the provided URL is temporary
                self?.copyVideoToTemp(from: sourceURL)
            }
        }
    }

    private func copyVideoToTemp(from sourceURL: URL) {
        let tempDir = FileManager.default.temporaryDirectory
        let fileName = "video_\(UUID().uuidString).\(sourceURL.pathExtension)"
        let destURL = tempDir.appendingPathComponent(fileName)

        do {
            // Remove existing file if any
            try? FileManager.default.removeItem(at: destURL)
            try FileManager.default.copyItem(at: sourceURL, to: destURL)
            completion(.success(destURL))
        } catch {
            completion(.failure(error))
        }
    }
}

// MARK: - UIDocumentPickerDelegate

extension VideoSelectionCoordinator: UIDocumentPickerDelegate {

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        controller.dismiss(animated: true)
        currentPicker = nil

        guard let url = urls.first else {
            // User cancelled
            return
        }

        // Start accessing security-scoped resource
        let accessing = url.startAccessingSecurityScopedResource()

        // Verify we can read the file
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
            completion(.failure(VideoSelectionError.fileNotAccessible))
            return
        }

        // For sandboxed apps, we need to copy the file to temp directory
        // since the security-scoped URL becomes invalid after the picker dismisses
        copyVideoToTempFromSecurityScoped(url: url, shouldStopAccess: accessing)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        controller.dismiss(animated: true)
        currentPicker = nil
    }

    private func copyVideoToTempFromSecurityScoped(url: URL, shouldStopAccess: Bool) {
        let tempDir = FileManager.default.temporaryDirectory
        let fileName = "video_\(UUID().uuidString).\(url.pathExtension)"
        let destURL = tempDir.appendingPathComponent(fileName)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                if shouldStopAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            do {
                // Remove existing file if any
                try? FileManager.default.removeItem(at: destURL)
                try FileManager.default.copyItem(at: url, to: destURL)
                DispatchQueue.main.async {
                    self?.completion(.success(destURL))
                }
            } catch {
                DispatchQueue.main.async {
                    self?.completion(.failure(error))
                }
            }
        }
    }
}

// MARK: - Errors

enum VideoSelectionError: LocalizedError {
    case notAVideo
    case urlLoadFailed
    case fileNotAccessible

    var errorDescription: String? {
        switch self {
        case .notAVideo:
            return "选择的文件不是视频"
        case .urlLoadFailed:
            return "无法加载视频"
        case .fileNotAccessible:
            return "无法访问文件，请检查权限设置"
        }
    }
}
