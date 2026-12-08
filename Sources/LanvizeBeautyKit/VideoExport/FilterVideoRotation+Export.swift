import CoreGraphics
import UIKit
internal import gpupixel

/// Single source of truth for turning the user-driven `FilterVideoRotation` into the
/// three geometric expressions used across the app. Preview applies it as shader
/// sampling (`MetalPreviewView.setRotation`); video export applies it as the
/// container `AVAssetWriterInput.transform`; photo export bakes it into the saved
/// image's orientation. All three read the same angle so preview ↔ export stay
/// consistent (所见即所得). Rotation is never baked into pixels.
extension FilterVideoRotation {

    /// Derive the initial display rotation from a source video's `preferredTransform`
    /// (D9/A: source-orientation seed). Phone-recorded portrait clips store landscape
    /// pixels plus a 90°/270° transform; seeding `_currentRotation` from it makes the
    /// preview show the clip upright, and — since preview and export read the same enum —
    /// the export inherits the same orientation (WYSIWYG). User rotations then compose on
    /// top via `next()`. The rotation angle is `atan2(b, a)`, normalized to 0/90/180/270.
    init(preferredTransform t: CGAffineTransform) {
        let degrees = atan2(t.b, t.a) * 180 / .pi
        let normalized = ((Int(degrees.rounded()) % 360) + 360) % 360
        switch normalized {
        case 90:  self = .rotation90
        case 180: self = .rotation180
        case 270: self = .rotation270
        default:  self = .rotation0
        }
    }

    /// Clockwise rotation angle in radians, matching `MetalPreviewView` shader rotation.
    var exportAngle: CGFloat {
        switch self {
        case .rotation0:   return 0
        case .rotation90:  return .pi / 2
        case .rotation180: return .pi
        case .rotation270: return .pi * 3 / 2
        @unknown default:  return 0
        }
    }

    /// Container transform for `AVAssetWriterInput.transform`. Rotation lives in the
    /// container, never in pixels. Direction mirrors the preview layer; if 90 vs 270
    /// come out reversed on device (CALayer y-down vs CGAffineTransform), negate the
    /// angle for those cases (see design D9/D4).
    var exportTransform: CGAffineTransform {
        CGAffineTransform(rotationAngle: exportAngle)
    }

    /// Container transform combining rotation with an optional horizontal flip
    /// (顶栏「翻转」). The mirror is applied *after* rotation (screen space), matching the
    /// preview layer's `applyTransform` (`scale(-1,1)` concatenated after the rotation), so
    /// "flip" is always a horizontal mirror in the viewer's frame — including on 90°/270°
    /// rotated sources (where a pre-rotation mirror would appear as a vertical flip). Preview
    /// ↔ export stay WYSIWYG. Flip is geometric only — never baked into pixels.
    func exportTransform(flipped: Bool) -> CGAffineTransform {
        guard flipped else { return exportTransform }
        return exportTransform.concatenating(CGAffineTransform(scaleX: -1, y: 1))
    }

    /// Orientation used to bake the user rotation into a saved photo without
    /// re-rendering pixels. Matches the preview layer's clockwise convention.
    var imageOrientation: UIImage.Orientation {
        imageOrientation(flipped: false)
    }

    /// Orientation baking rotation + optional horizontal flip into a saved photo (no pixel
    /// re-render). The flip is a horizontal mirror in the viewer's (post-rotation) frame,
    /// matching the preview's rotate-then-mirror (screen-space) order. For 0°/180° the
    /// rotation keeps the horizontal axis horizontal, so the mirror pairing is unchanged;
    /// only 90°/270° swap their mirrored EXIF sibling versus a pre-rotation mirror. If the
    /// 90/270 pairing shows reversed on device, swap `.leftMirrored`/`.rightMirrored` here
    /// (calibrate alongside the rotation direction).
    func imageOrientation(flipped: Bool) -> UIImage.Orientation {
        switch (self, flipped) {
        case (.rotation0, false):   return .up
        case (.rotation90, false):  return .right
        case (.rotation180, false): return .down
        case (.rotation270, false): return .left
        case (.rotation0, true):    return .upMirrored
        case (.rotation90, true):   return .leftMirrored
        case (.rotation180, true):  return .downMirrored
        case (.rotation270, true):  return .rightMirrored
        @unknown default:           return .up
        }
    }

    /// 特效「镜像」(SDK `.Flip`) 的翻转轴标志 `(flipFlag, flipYFlag)`。
    ///
    /// 镜像在观看者屏幕空间恒为**水平**翻转,但 SDK 在内容(buffer)空间操作、且发生在宿主
    /// 几何旋转之前。当显示旋转为 90°/270° 时,buffer 的 X 轴会映射到屏幕的 Y 轴,故此时
    /// 需改翻 Y 才能在屏幕上呈现水平镜像:
    ///
    /// - 0° / 180°  → 翻 X `(1, 0)`
    /// - 90° / 270° → 翻 Y `(0, 1)`
    ///
    /// 宿主据此把 `(flipFlag, flipYFlag)` 喂给 SDK,使预览与导出在所有旋转角都呈现水平镜像。
    /// 这是 `effect-mirror` 能力"镜像轴 = f(θ)"不变量的**唯一映射来源**(见
    /// fix-effect-mirror-rotation-axis)。90° vs 270° 的方向若真机反了,在此处对调。
    var mirrorEffectAxisFlags: (flipX: Float, flipY: Float) {
        switch self {
        case .rotation0, .rotation180:
            return (1, 0)
        case .rotation90, .rotation270:
            return (0, 1)
        @unknown default:
            return (1, 0)
        }
    }
}
