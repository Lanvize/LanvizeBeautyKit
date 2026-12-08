import Foundation
import UIKit
import Combine

/// 用户手动从本地文件系统导入的贴纸的持久化仓库。
///
/// 与服务端下发贴纸（`MaterialCatalog.stickerRepo`，缓存于 `Caches/`，可重新下载）不同，
/// 本地导入的贴纸 **不可重新下载**，故持久化到 `Documents/`（不会被系统回收）：
///
/// ```
/// Documents/BeautyMaterials/paster/local/
///   ├── index.json                持久化索引
///   ├── packages/                 导入的包本体（<localId>.zip / <localId>.gpres / <localId>/ 目录）
///   └── thumbs/                    缩略图（<localId>.jpg）
/// ```
///
/// 加密（`.gpres` / 内容为 `GPXR`）与非加密（明文 `.zip` / 已解压目录）均支持：本仓库只负责
/// 落盘、校验最低合法性、生成缩略图与索引；实际加载/解密/文件夹压包由 gpupixel 桥接层与内核完成。
@MainActor
final class LocalStickerRepository: ObservableObject {

    static let shared = LocalStickerRepository()

    /// 本地导入贴纸 id 的统一前缀命名空间，避免与服务端素材 id 冲突。
    nonisolated static let idPrefix = "local_"

    /// 判定给定 id 是否为「本地导入贴纸」。纯字符串判定，可从任意上下文调用（含鉴权 nonisolated 路径）。
    nonisolated static func isLocalStickerId(_ id: String) -> Bool {
        id.hasPrefix(idPrefix)
    }

    // MARK: - 索引模型

    enum SourceKind: String, Codable {
        case file      // 单个文件（.zip / .gpres）
        case folder    // 已解压的贴纸包目录
    }

    struct LocalStickerItem: Codable, Identifiable, Equatable {
        let id: String
        var name: String
        /// 相对 `packages/` 的存储名（文件为 `<id>.<ext>`；目录为 `<id>`）。
        var storedName: String
        var kind: SourceKind
        /// 相对 `thumbs/` 的缩略图名（`<id>.jpg`）；无则 nil（展示回退占位图标）。
        var thumbnailName: String?
        var importedAt: Date
    }

    // MARK: - 发布状态

    @Published private(set) var items: [LocalStickerItem] = []

    // MARK: - 目录

    private let fm = FileManager.default
    private var thumbnailCache: [String: UIImage] = [:]

    private var rootDir: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs
            .appendingPathComponent("BeautyMaterials", isDirectory: true)
            .appendingPathComponent("paster", isDirectory: true)
            .appendingPathComponent("local", isDirectory: true)
    }
    private var packagesDir: URL { rootDir.appendingPathComponent("packages", isDirectory: true) }
    private var thumbsDir: URL { rootDir.appendingPathComponent("thumbs", isDirectory: true) }
    private var indexURL: URL { rootDir.appendingPathComponent("index.json") }

    private init() {
        ensureDirectories()
        load()
    }

    private func ensureDirectories() {
        try? fm.createDirectory(at: packagesDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
    }

    // MARK: - 持久化

    func load() {
        guard let data = try? Data(contentsOf: indexURL) else {
            items = []
            return
        }
        let decoded = (try? JSONDecoder().decode([LocalStickerItem].self, from: data)) ?? []
        // 只保留包本体仍存在于磁盘的条目，避免索引与文件不一致导致加载黑屏。
        items = decoded.filter { fm.fileExists(atPath: packagesDir.appendingPathComponent($0.storedName).path) }
        if items.count != decoded.count { save() }
    }

    private func save() {
        let data = try? JSONEncoder().encode(items)
        try? data?.write(to: indexURL, options: .atomic)
    }

    // MARK: - 查询

    /// 包本体在沙盒中的绝对路径（文件或目录），供 `applySticker(_:)` 使用；不存在返回 nil。
    func packagePath(for id: String) -> String? {
        guard let item = items.first(where: { $0.id == id }) else { return nil }
        let url = packagesDir.appendingPathComponent(item.storedName)
        return fm.fileExists(atPath: url.path) ? url.path : nil
    }

    func displayName(for id: String) -> String? {
        items.first(where: { $0.id == id })?.name
    }

    /// 缩略图（带内存缓存）；无则返回 nil（调用方回退占位图标）。
    func thumbnail(for id: String) -> UIImage? {
        if let cached = thumbnailCache[id] { return cached }
        guard let item = items.first(where: { $0.id == id }),
              let name = item.thumbnailName else { return nil }
        let url = thumbsDir.appendingPathComponent(name)
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        thumbnailCache[id] = image
        return image
    }

    // MARK: - 导入

    enum ImportError: LocalizedError {
        case unreadable
        case illegalPackage

        var errorDescription: String? {
            switch self {
            case .unreadable: return "无法读取所选文件"
            case .illegalPackage: return "所选内容不是有效的贴纸包"
            }
        }
    }

    /// 导入一个本地贴纸包。`sourceURL` 需已可读（调用方负责 security-scoped 访问的 start/stop）。
    /// - 校验最低合法性（文件：`GPXR` 或 `PK\x03\x04` 头；目录：含可解析配置 JSON）。
    /// - 拷贝入沙盒，生成缩略图（best-effort），写索引。
    /// - Returns: 新建的本地贴纸条目（其 `id` 可直接用于 `applySticker`）。
    @discardableResult
    func importPackage(from sourceURL: URL) throws -> LocalStickerItem {
        ensureDirectories()

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir) else {
            throw ImportError.unreadable
        }
        let kind: SourceKind = isDir.boolValue ? .folder : .file

        // 最低合法性校验。
        guard validate(url: sourceURL, kind: kind) else {
            throw ImportError.illegalPackage
        }

        let id = Self.idPrefix + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let displayName = baseName.isEmpty ? "本地贴纸" : baseName

        // 拷贝入沙盒 packages/。
        let storedName: String
        let dest: URL
        switch kind {
        case .file:
            let ext = sourceURL.pathExtension.isEmpty ? "zip" : sourceURL.pathExtension
            storedName = "\(id).\(ext)"
            dest = packagesDir.appendingPathComponent(storedName)
        case .folder:
            storedName = id
            dest = packagesDir.appendingPathComponent(storedName, isDirectory: true)
        }
        try? fm.removeItem(at: dest)
        do {
            try fm.copyItem(at: sourceURL, to: dest)
        } catch {
            throw ImportError.unreadable
        }

        // 缩略图（best-effort）：仅能从「目录」内直接取图；文件（zip/gpres）暂无法在 Swift 侧解出，回退占位。
        var thumbnailName: String?
        if kind == .folder, let thumb = extractThumbnail(fromFolder: dest) {
            let name = "\(id).jpg"
            if let data = thumb.jpegData(compressionQuality: 0.8) {
                try? data.write(to: thumbsDir.appendingPathComponent(name), options: .atomic)
                thumbnailName = name
                thumbnailCache[id] = thumb
            }
        }

        let item = LocalStickerItem(
            id: id,
            name: displayName,
            storedName: storedName,
            kind: kind,
            thumbnailName: thumbnailName,
            importedAt: Date()
        )
        items.insert(item, at: 0)
        save()
        return item
    }

    // MARK: - 删除

    func delete(id: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items[idx]
        try? fm.removeItem(at: packagesDir.appendingPathComponent(item.storedName))
        if let thumb = item.thumbnailName {
            try? fm.removeItem(at: thumbsDir.appendingPathComponent(thumb))
        }
        thumbnailCache.removeValue(forKey: id)
        items.remove(at: idx)
        save()
    }

    // MARK: - 合法性校验 & 缩略图

    /// 文件：读取头 4 字节，`GPXR`（加密容器）或 `PK\x03\x04`（zip）即视为合法。
    /// 目录：递归含至少一个 `.json`（贴纸配置）即视为合法。
    private func validate(url: URL, kind: SourceKind) -> Bool {
        switch kind {
        case .file:
            guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? handle.close() }
            let head = (try? handle.read(upToCount: 4)) ?? Data()
            guard head.count == 4 else { return false }
            let gpxr: [UInt8] = [0x47, 0x50, 0x58, 0x52]         // "GPXR"
            let pkzip: [UInt8] = [0x50, 0x4B, 0x03, 0x04]        // "PK\x03\x04"
            let bytes = [UInt8](head)
            return bytes == gpxr || bytes == pkzip
        case .folder:
            guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: nil) else { return false }
            for case let fileURL as URL in enumerator {
                if fileURL.pathExtension.lowercased() == "json" { return true }
            }
            return false
        }
    }

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "bmp", "gif"]

    /// 从目录内挑选第一张图片作为缩略图（降采样到 120pt）。
    private func extractThumbnail(fromFolder url: URL) -> UIImage? {
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: nil) else { return nil }
        for case let fileURL as URL in enumerator {
            guard Self.imageExtensions.contains(fileURL.pathExtension.lowercased()) else { continue }
            if let image = UIImage(contentsOfFile: fileURL.path) {
                return downscale(image, maxSide: 120)
            }
        }
        return nil
    }

    private func downscale(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxSide else { return image }
        let scale = maxSide / longest
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
    }
}
