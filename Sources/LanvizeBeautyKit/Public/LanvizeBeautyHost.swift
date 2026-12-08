import Foundation
import UIKit
internal import gpupixel

/// Headless entry for a host that keeps its own beauty panel.
///
/// Signatures stay on `URL`, `String`, and `Float` because this module imports
/// gpupixel internally everywhere else. Lanjing's panel keeps calling
/// `LBBeautyController` and `LocalStickerRepository` directly.
public struct LocalStickerRecord: Equatable, Sendable {
    public let id: String
    public let name: String
    public let path: String

    public init(id: String, name: String, path: String) {
        self.id = id
        self.name = name
        self.path = path
    }
}

public enum LanvizeBeautyHost {
    public enum ImportFailure: Error {
        case unreadable
        case illegalPackage
    }

    /// Authenticates the engine and links the QuickVO capture hook.
    @discardableResult
    public static func startCertificate(licenseKey: String, appID: String) async -> Bool {
        await LanvizeBeauty.bootstrap(licenseKey: licenseKey, appID: appID)
    }

    public static var certificateReady: Bool { FilterEngine.auth }

    /// Short status for the meeting log. Does not include the license key.
    public static var certificateDetail: String {
        "auth=\(FilterEngine.auth) reason=\(FilterEngine.authReason) bundle=\(Bundle.main.bundleIdentifier ?? "nil")"
    }

    /// Writes one complete choice. Face values are UI positions in `0...1`.
    /// `faceEnabled` is the caller's group switch. A slider on its resting
    /// point does not turn the group off.
    public static func apply(
        face: [String: Float],
        faceEnabled: Bool,
        styleID: String?,
        styleMakeup: Float,
        styleFilter: Float,
        filterPath: String?,
        filterID: String?,
        filterLevel: Float,
        stickerPath: String?,
        background: String,
        backgroundImagePath: String?
    ) {
        applyFace(face, enabled: faceEnabled)
        applyStyle(id: styleID, makeup: styleMakeup, filter: styleFilter)
        applyFilter(path: filterPath, id: filterID, level: filterLevel)
        applySticker(path: stickerPath)
        applyBackground(background, imagePath: backgroundImagePath)
        FilterEngine.engine.filter.beauty.enable = false
        FilterEngine.engine.filter.effect.enable = false
    }

    @MainActor
    public static func importLocalSticker(from url: URL) throws -> (id: String, path: String, name: String) {
        let item: LocalStickerRepository.LocalStickerItem
        do {
            item = try LocalStickerRepository.shared.importPackage(from: url)
        } catch LocalStickerRepository.ImportError.illegalPackage {
            throw ImportFailure.illegalPackage
        } catch {
            throw ImportFailure.unreadable
        }
        guard let path = LocalStickerRepository.shared.packagePath(for: item.id) else {
            throw ImportFailure.unreadable
        }
        return (item.id, path, item.name)
    }

    @MainActor
    public static func deleteLocalSticker(id: String) {
        LocalStickerRepository.shared.delete(id: id)
    }

    @MainActor
    public static func localStickerPath(id: String) -> String? {
        LocalStickerRepository.shared.packagePath(for: id)
    }

    /// Imported stickers whose package is still in Documents, newest first.
    @MainActor
    public static func localStickerRecords() -> [LocalStickerRecord] {
        LocalStickerRepository.shared.load()
        return LocalStickerRepository.shared.items.compactMap { item in
            guard let path = LocalStickerRepository.shared.packagePath(for: item.id) else { return nil }
            return LocalStickerRecord(id: item.id, name: item.name, path: path)
        }
    }

    public static func moduleAuthorized(_ name: String) -> Bool {
        guard FilterEngine.auth, let module = module(name) else { return false }
        return FilterEngine.isModuleAuthorized(module)
    }

    public static func faceAuthorized(_ id: String) -> Bool {
        guard FilterEngine.auth, let type = faceAuth[id] else { return false }
        return FilterEngine.isFaceTypeAuthorized(type)
    }

    public static func styleAuthorized(_ id: String) -> Bool {
        guard FilterEngine.auth, let type = styleAuth[id] else { return false }
        return FilterEngine.isStyleTypeAuthorized(type)
    }

    public static func filterAuthorized(key: String) -> Bool {
        guard FilterEngine.auth, !key.isEmpty else { return false }
        return FilterEngine.isFilterAuthorized(key)
    }

    public static func stickerAuthorized(key: String) -> Bool {
        guard FilterEngine.auth else { return false }
        if key.isEmpty { return true }
        return FilterEngine.isStickerAuthorized(key)
    }

    public static var blurAuthorized: Bool {
        FilterEngine.auth && FilterEngine.isVirtualBlurAuthorized
    }

    public static var customBackgroundAuthorized: Bool {
        FilterEngine.auth && FilterEngine.isVirtualCustomAuthorized
    }

    // MARK: - Writing

    /// The engine treats every assignment as a change. A repeated filter path
    /// decrypts the package and waits on the GL context, so identical values stay unwritten.
    private static let valueEpsilon: Float = 0.0001
    private static var appliedBackgroundStamp: String?

    static func forgetAppliedBackground() {
        appliedBackgroundStamp = nil
    }

    private static func matches(_ current: Float, _ next: Float) -> Bool {
        abs(current - next) <= valueEpsilon
    }

    /// Slider resting positions the linked gpupixel binary still treats as 0.
    /// These are positions on the 0…1 slider, not raw engine values: slim 0.2
    /// maps into 0…0.1 as 0.02, eyes 0.2 maps into 0…0.2 as 0.04.
    /// Keep in step with `MeetingBeautyPreferences.faceNeutral`.
    /// The group switch is `enabled`, not distance from these positions.
    private static let faceRest: [String: Float] = [
        "whiten": 0.3,
        "slimFace": 0.2,
        "bigEyes": 0.2,
    ]

    private static func applyFace(_ values: [String: Float], enabled: Bool) {
        let face = FilterEngine.engine.filter.face
        for (id, position) in values {
            guard var key = faceKey(id) else { continue }
            if let rest = faceRest[id] {
                let rawRest = key.rawValue(fromNormalized: rest)
                if !matches(key.initial, rawRest) {
                    key.initial = rawRest
                }
            }
            let raw = key.rawValue(fromNormalized: position)
            // `getValue()` is the stored raw value. The subscript reads 0 while the group is off.
            if !matches(key.getValue(), raw) {
                face[key] = raw
            }
        }
        face.enable = enabled
    }

    private static func applyStyle(id: String?, makeup: Float, filter strength: Float) {
        let style = FilterEngine.engine.filter.styleBeauty
        guard let id, let preset = styleCase(id) else {
            style.value = .none
            style.enable = false
            return
        }
        // While the group is off, the intensity subscript returns the initial value, not the stored one.
        let current = style.enable && style.value == preset
        if style.value != preset {
            style.value = preset
        }
        if !current || !matches(style[preset, .value], makeup) {
            style[preset, .value] = makeup
        }
        if !current || !matches(style[preset, .filter], strength) {
            style[preset, .filter] = strength
        }
        style.enable = true
    }

    private static func applyFilter(path: String?, id: String?, level: Float) {
        let filter = FilterEngine.engine.filter.style
        guard let path, !path.isEmpty else {
            if case .none = filter.value {
                filter.enable = false
                return
            }
            filter.value = .none
            filter.enable = false
            return
        }
        if case .path(let current) = filter.value, current == path {
            if filter.selectedId != id {
                filter.selectedId = id
            }
            let levelKey = RoomStyleFilterCase.path(path: path)
            if !filter.enable || !matches(filter[levelKey], level) {
                filter[levelKey] = level
            }
            filter.enable = true
            return
        }
        filter.selectedId = id
        filter.value = .path(path: path)
        filter[.path(path: path)] = level
        filter.enable = true
    }

    private static func applySticker(path: String?) {
        let sticker = FilterEngine.engine.filter.stiker
        guard let path, !path.isEmpty else {
            if case .none = sticker.value {
                sticker.enable = false
                return
            }
            sticker.value = .none
            sticker.enable = false
            return
        }
        if case .path(let current) = sticker.value, current == path {
            sticker.enable = true
            return
        }
        sticker.value = .path(path: path)
        sticker.enable = true
    }

    private static func applyBackground(_ kind: String, imagePath: String?) {
        let stamp = backgroundStamp(kind, imagePath)
        if stamp == appliedBackgroundStamp { return }
        let background = FilterEngine.engine.filter.virtualBackground
        switch kind {
        case "blur":
            background.value = .blur
            background.enable = true
            appliedBackgroundStamp = stamp
        case "image":
            if let imagePath, let image = UIImage(contentsOfFile: imagePath) {
                background.value = .img(image)
                background.enable = true
                appliedBackgroundStamp = stamp
            } else {
                background.value = .none
                background.enable = false
                appliedBackgroundStamp = nil
            }
        default:
            background.value = .none
            background.enable = false
            appliedBackgroundStamp = stamp
        }
    }

    /// Includes the file's modification time so replacing a picture at the same path still reloads.
    private static func backgroundStamp(_ kind: String, _ imagePath: String?) -> String {
        guard kind == "image", let imagePath else { return kind }
        let attributes = try? FileManager.default.attributesOfItem(atPath: imagePath)
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        return "image|\(imagePath)|\(modified)|\(size)"
    }

    // MARK: - Names

    private static func faceKey(_ id: String) -> RoomFaceFilter.Key? {
        switch id {
        case "whiten": return .white
        case "soften": return .buffing
        case "ruddy": return .ruddy
        case "slimFace": return .thin
        case "bigEyes": return .eye
        case "narrowFace": return .faceShave
        case "chin": return .thinChin
        case "mouth": return .adjustMouth
        case "teeth": return .whitenTeeth
        case "slimNose": return .thinNose
        case "longNose": return .nosePosition
        case "eyeSpacing": return .eyesDistance
        default: return nil
        }
    }

    private static func styleCase(_ id: String) -> RoomStyleBeautyCase? {
        switch id {
        case "sweet": return .sweet
        case "fair": return .fairSkinned
        case "temperament": return .temperament
        case "flicker": return .flicker
        case "pale": return .paleColored
        case "smoky": return .smokyEyes
        default: return nil
        }
    }

    private static func module(_ name: String) -> BeautyAuthModule? {
        switch name {
        case "face": return .face
        case "style": return .style
        case "filter": return .filter
        case "sticker": return .sticker
        case "background": return .virtualBackground
        default: return nil
        }
    }

    /// Proto face types used by `FilterEngine.isFaceTypeAuthorized`.
    private static let faceAuth: [String: Int] = [
        "whiten": 1, "soften": 0, "ruddy": 2, "bigEyes": 4, "eyeSpacing": 5,
        "slimFace": 6, "narrowFace": 7, "chin": 8, "slimNose": 9,
        "longNose": 10, "mouth": 11, "teeth": 12,
    ]

    /// Proto style types used by `FilterEngine.isStyleTypeAuthorized`.
    private static let styleAuth: [String: Int] = [
        "fair": 1, "sweet": 2, "temperament": 3, "flicker": 4, "pale": 5, "smoky": 6,
    ]
}
