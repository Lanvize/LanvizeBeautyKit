import Foundation

/// Photo export resolution presets. Mirrors `VideoExportQuality`'s picker UX so photo
/// save offers the same original/1080P choice video export does.
///
/// - `original`: process the full-resolution source image (`currentImage`) through the
///   warm preview pipeline and save at native resolution.
/// - `p1080`: grab the next frame the warm preview loop already produces (the preview is
///   fed a ≤1080 downsampled image), so nothing extra is processed.
public enum PhotoExportResolution: String, CaseIterable, Identifiable {
    case original = "原图"
    case p1080 = "1080P"

    public var id: String { rawValue }
}
