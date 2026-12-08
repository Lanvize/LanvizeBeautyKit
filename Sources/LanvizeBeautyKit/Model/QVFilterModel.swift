import Foundation
import UIKit
internal import gpupixel


// MARK: - Tab Definitions

enum FilterTab: Int, CaseIterable {
  case face = 0
  case style = 1
  case makeup = 2
  case filter = 3
  case sticker = 4
  case effects = 5
  case color = 6
  case virtualBG = 7
  
  var title: String {
    switch self {
    case .face:      return "美颜"
    case .style:     return "风格妆"
    case .makeup:    return "单点妆"
    case .filter:    return "滤镜"
    case .sticker:   return "贴纸"
    case .effects:   return "特效"
    case .color:     return "画质"
    case .virtualBG: return "虚拟背景"
    }
  }
  
  var toggleLabel: String {
    switch self {
    case .face:      return "美颜"
    case .style:     return "风格妆"
    case .makeup:    return "单点妆"
    case .filter:    return "滤镜"
    case .sticker:   return "贴纸"
    case .effects:   return "特效"
    case .color:     return "画质"
    case .virtualBG: return "虚拟背景"
    }
  }
}

// MARK: - Asset Loading Helper

enum FilterAssets {
  static func image(_ name: String, in folder: String? = nil) -> UIImage? {
    if let folder = folder {
      return lbImage("FilterDemo/\(folder)/\(name)")
    } else {
      return lbImage("FilterDemo/\(name)")
    }
  }
}

// MARK: - Face Parameters

struct FaceParamItem: Identifiable {
  let id: String
  let name: String
  let key: RoomFaceFilter.Key

  var icon: UIImage? { lbImage(id) }
}

extension FaceParamItem {
  // UI 0~1 经 RoomFaceFilter.Key.range 归一化写入 SDK，C++ bridge (RTCBeautyFilter.mm)
  // 再转换为各参数实际范围。各参数满档目标/默认值规范见 OpenSpec change
  // `align-face-beauty-param-ranges`（如美白 UI 0~1 → SetWhite 0~0.5 单向）。
  static let all: [FaceParamItem] = [
    FaceParamItem(id: "f1",   name: "美白",    key: .white),
    FaceParamItem(id: "f2",   name: "磨皮",    key: .buffing),
    FaceParamItem(id: "f3",   name: "红润",    key: .ruddy),
    // 「清晰(sharpen)」按产品要求下线，不对用户展示（勿恢复）。
    FaceParamItem(id: "f5",   name: "瘦脸",    key: .thin),
    FaceParamItem(id: "f6",   name: "大眼",    key: .eye),
    FaceParamItem(id: "f_n4", name: "窄脸",    key: .faceShave),
    FaceParamItem(id: "f_n2", name: "下巴",    key: .thinChin),
    FaceParamItem(id: "f_n6", name: "嘴型",    key: .adjustMouth),
    FaceParamItem(id: "f_t",  name: "白牙",    key: .whitenTeeth),
    FaceParamItem(id: "f_n1", name: "瘦鼻",    key: .thinNose),
    FaceParamItem(id: "f_n5", name: "长鼻",    key: .nosePosition),
    FaceParamItem(id: "f_n3", name: "眼距",    key: .eyesDistance),
  ]
}

// MARK: - Style Beauty Presets

public struct StylePresetItem: Identifiable {
  public let id: String
  public let name: String
  public let imageName: String
  /// 内部：这是 gpupixel 的枚举，公开出去就把整个 gpupixel 模块拖进 Kit 的 ABI。
  /// 宿主对它唯一的问题是「这一项是不是『无』」，由 `appliesNoStyle` 回答。
  let `case`: RoomStyleBeautyCase

  /// 该预设是否代表「不施加风格」，即列表首项的「无」。
  ///
  /// 宿主原先写 `preset.case != .none`——为那一个比较，`case` 必须公开，
  /// 而它一公开，`RoomStyleBeautyCase` 就得公开，gpupixel 也就得跟着公开。
  /// 把判断本身搬进来，宿主问的还是同一个问题，却不再需要看见答案的类型。
  public var appliesNoStyle: Bool { self.case == .none }

  public var icon: UIImage? {
    if id == "none" {
      return lbImage("lb_none")
    }
    return lbImage(id)
  }
}

extension StylePresetItem {
  // Assets.xcassets/home/beauty/home_xxx.imageset/
  public static let all: [StylePresetItem] = [
    StylePresetItem(id: "none", name: "无",          imageName: "none",         case: .none),
    StylePresetItem(id: "home_sweet",       name: "甜美",      imageName: "home_sweet",       case: .sweet),
    StylePresetItem(id: "home_fairSkinned", name: "白皙",      imageName: "home_fairSkinned", case: .fairSkinned),
    StylePresetItem(id: "home_temperament", name: "气质",      imageName: "home_temperament", case: .temperament),
    StylePresetItem(id: "home_flicker",     name: "微闪",      imageName: "home_flicker",     case: .flicker),
    StylePresetItem(id: "home_paleColored", name: "淡颜",      imageName: "home_paleColored", case: .paleColored),
    StylePresetItem(id: "home_smokyEyes",   name: "烟熏妆",     imageName: "home_smokyEyes",   case: .smokyEyes),
    // 「魅惑」(.Charm) 按产品要求下线，勿恢复。SDK 与 home_charm 资源仍在，仅不对外暴露。
//    StylePresetItem(id: "home_charm",       name: "魅惑",      imageName: "home_charm",       case: .Charm),
  ]
}

// MARK: - Makeup Categories

struct MakeupCategory: Identifiable {
  let id: String
  let name: String
  let key: RoomBeautyFilter.Key
  let styles: [MakeupStyle]
}

struct MakeupStyle: Identifiable {
  let id: String
  let name: String
  let styleInt: Int
  var icon: UIImage? {
    if id == "none" {
      return lbImage("lb_none")
    }
    return lbImage(id)
  }
}

extension MakeupCategory {
  static let all: [MakeupCategory] = [
    MakeupCategory(id: "lipstick", name: "口红", key: .lipstick, styles: [
      MakeupStyle(id: "none", name: "无",   styleInt: BeautyLipstickStyle.none.rawValue),
      MakeupStyle(id: "lipstick_01", name: "豆沙粉",   styleInt: BeautyLipstickStyle.roseBean.rawValue),
      MakeupStyle(id: "lipstick_02", name: "珊瑚色",   styleInt: BeautyLipstickStyle.coral.rawValue),
      MakeupStyle(id: "lipstick_03", name: "丝绒红",   styleInt: BeautyLipstickStyle.velvetRed.rawValue),
      MakeupStyle(id: "lipstick_04", name: "甜橘色",   styleInt: BeautyLipstickStyle.sweetOrange.rawValue),
      MakeupStyle(id: "lipstick_05", name: "铁锈红",   styleInt: BeautyLipstickStyle.rustRed.rawValue),
    ]),
    MakeupCategory(id: "blush", name: "腮红", key: .blush, styles: [
      MakeupStyle(id: "none", name: "无",   styleInt: BeautyLipstickStyle.none.rawValue),
      MakeupStyle(id: "blush_01", name: "杏粉",  styleInt: BeautyBlushStyle.apricotPink.rawValue),
      MakeupStyle(id: "blush_02", name: "奶橘",  styleInt: BeautyBlushStyle.milkOrange.rawValue),
      MakeupStyle(id: "blush_03", name: "蜜桃",  styleInt: BeautyBlushStyle.peach.rawValue),
      MakeupStyle(id: "blush_04", name: "微醺",  styleInt: BeautyBlushStyle.tipsy.rawValue),
      MakeupStyle(id: "blush_05", name: "甜橙",  styleInt: BeautyBlushStyle.sweetOrange.rawValue),
    ]),
    MakeupCategory(id: "eyeLines", name: "眼线", key: .eyeLines, styles: [
      MakeupStyle(id: "none", name: "无",   styleInt: BeautyLipstickStyle.none.rawValue),
      MakeupStyle(id: "eyeliner_01", name: "自然",  styleInt: BeautyEyelinesStyle.natural.rawValue),
      MakeupStyle(id: "eyeliner_02", name: "俏皮",  styleInt: BeautyEyelinesStyle.playful.rawValue),
      MakeupStyle(id: "eyeliner_03", name: "心机",  styleInt: BeautyEyelinesStyle.sly.rawValue),
      MakeupStyle(id: "eyeliner_04", name: "气质",  styleInt: BeautyEyelinesStyle.elegant.rawValue),
      MakeupStyle(id: "eyeliner_05", name: "野猫",  styleInt: BeautyEyelinesStyle.wild.rawValue),
      MakeupStyle(id: "eyeliner_06", name: "墨羽",  styleInt: BeautyEyelinesStyle.shadowplume.rawValue),
    ]),
    MakeupCategory(id: "eyeShadow", name: "眼影", key: .eyeShadow, styles: [
      MakeupStyle(id: "none", name: "无",   styleInt: BeautyLipstickStyle.none.rawValue),
      MakeupStyle(id: "eyeshadow_01", name: "粉雾海",  styleInt: BeautyEyeshadowStyle.mistPink.rawValue),
      MakeupStyle(id: "eyeshadow_02", name: "摩卡棕",  styleInt: BeautyEyeshadowStyle.mochaBrown.rawValue),
      MakeupStyle(id: "eyeshadow_03", name: "微光蜜",  styleInt: BeautyEyeshadowStyle.glowHoney.rawValue),
      MakeupStyle(id: "eyeshadow_04", name: "暖茶棕",  styleInt: BeautyEyeshadowStyle.warmTea.rawValue),
      MakeupStyle(id: "eyeshadow_05", name: "元气橙",  styleInt: BeautyEyeshadowStyle.energyOrange.rawValue),
      MakeupStyle(id: "eyeshadow_06", name: "紫罗兰",  styleInt: BeautyEyeshadowStyle.violet.rawValue),
      MakeupStyle(id: "eyeshadow_07", name: "柔和玫瑰", styleInt: BeautyEyeshadowStyle.delicateRose.rawValue),
    ]),
    MakeupCategory(id: "lash", name: "睫毛", key: .lash, styles: [
      MakeupStyle(id: "none", name: "无",   styleInt: BeautyLipstickStyle.none.rawValue),
      MakeupStyle(id: "eyelash_01", name: "自然", styleInt: BeautyLashStyle.natural.rawValue),
      MakeupStyle(id: "eyelash_02", name: "温柔", styleInt: BeautyLashStyle.gentle.rawValue),
      MakeupStyle(id: "eyelash_03", name: "卷翘", styleInt: BeautyLashStyle.curled.rawValue),
      MakeupStyle(id: "eyelash_04", name: "纤长", styleInt: BeautyLashStyle.long.rawValue),
      MakeupStyle(id: "eyelash_05", name: "浓密", styleInt: BeautyLashStyle.dense.rawValue),
    ]),
    MakeupCategory(id: "brow", name: "眉毛", key: .brow, styles: [
      MakeupStyle(id: "none", name: "无",   styleInt: BeautyLipstickStyle.none.rawValue),
      MakeupStyle(id: "eyebrow_01", name: "素眉",   styleInt: BeautyBrowStyle.natural.rawValue),
      MakeupStyle(id: "eyebrow_02", name: "粗平眉", styleInt: BeautyBrowStyle.thickFlat.rawValue),
      MakeupStyle(id: "eyebrow_03", name: "落尾眉", styleInt: BeautyBrowStyle.downTail.rawValue),
      MakeupStyle(id: "eyebrow_04", name: "远山眉", styleInt: BeautyBrowStyle.distant.rawValue),
      MakeupStyle(id: "eyebrow_05", name: "剑眉",   styleInt: BeautyBrowStyle.sword.rawValue),
      MakeupStyle(id: "eyebrow_06", name: "羽感眉", styleInt: BeautyBrowStyle.feather.rawValue),
    ]),
  ]
}

// MARK: - Effect Items

/// Parameter definition for parameterized effects
struct EffectParameter: Equatable {
    let name: String        // Display name: "阈值", "模糊"
    let key: String        // SDK parameter key: "threshold", "blurRadius"
    let min: Float
    let max: Float
    let defaultValue: Float
}

struct EffectItem: Identifiable {
  let id: String
  let name: String
  let `case`: RoomEffectFilterCase
  let params: [EffectParameter]?

  var icon: UIImage? {
    if id == "none" {
      return lbImage("lb_none")
    }
    return lbImage(id)
  }

  var isParameterized: Bool {
    params != nil && !params!.isEmpty
  }
}

extension EffectItem {
  // filter_e_0 through filter_e_17 in Assets.xcassets/FilterDemo/effect/
  // Parameterized effects: Toon (threshold), SmoothToon (threshold + blurRadius)
  static let all: [EffectItem] = [
    EffectItem(id: "none",  name: "无",     case: .none, params: nil),
    EffectItem(id: "filter_e_9",  name: "镜像",     case: .Flip, params: nil),
    EffectItem(id: "filter_e_6",  name: "灵魂出窍", case: .SoulOut, params: nil),
    EffectItem(id: "filter_e_3",  name: "抖动",     case: .Shake, params: nil),
    EffectItem(id: "filter_e_4",  name: "闪白",     case: .Shine, params: nil),
    EffectItem(id: "filter_e_2",  name: "毛刺",     case: .Glitch, params: nil),
    EffectItem(id: "filter_e_0",  name: "缩放",     case: .Scale, params: nil),
    EffectItem(id: "filter_e_7",  name: "模糊放大", case: .ZoomBlur, params: nil),
    EffectItem(id: "filter_e_1",  name: "水波纹",   case: .Water, params: nil),
    EffectItem(id: "filter_e_8",  name: "马赛克",   case: .Mosaic, params: nil),
    EffectItem(id: "filter_e_10",  name: "素描",     case: .Sketch, params: nil),
    EffectItem(id: "filter_e_11", name: "油画1",    case: .Toon,
               params: [
                EffectParameter(name: "阈值", key: "threshold", min: 0.2, max: 2.0, defaultValue: 0.2)
               ]),
    EffectItem(id: "filter_e_12", name: "油画2",    case: .SmoothToon,
               params: [
                EffectParameter(name: "阈值", key: "toonThreshold", min: 0.2, max: 2.0, defaultValue: 0.2),
                EffectParameter(name: "模糊", key: "blurRadius", min: 2.0, max: 20.0, defaultValue: 2.0)
               ]),
    EffectItem(id: "filter_e_13", name: "浮雕描边", case: .EdgeDetection, params: nil),
    EffectItem(id: "filter_e_14", name: "3分屏",    case: .Screen3, params: nil),
    EffectItem(id: "filter_e_15", name: "4分屏",    case: .Screen4, params: nil),
    EffectItem(id: "filter_e_16", name: "6分屏",    case: .Screen6, params: nil),
    EffectItem(id: "filter_e_17", name: "9分屏",    case: .Screen9, params: nil),
    EffectItem(id: "filter_e_5", name: "怀旧",     case: .Sepia, params: nil),
  ]
}

// MARK: - Color Quality Parameters

struct ColorParamItem: Identifiable {
  let id: String
  let name: String
  let key: RoomQulityFilter.Key

  var icon: UIImage? {
    if id == "none" {
      return lbImage("lb_none")
    }
    return lbImage(id)
  }
}

extension ColorParamItem {
  // UI 0~1 ↔ SDK raw 值转换由 RoomQulityFilter.Key 的协议方法处理：
  // - 读: key.normalizedValue(from: sdkValue) → UI 0~1
  // - 写: key.rawValue(fromNormalized: normalized) → SDK raw
  static let all: [ColorParamItem] = [
    ColorParamItem(id: "q_n1", name: "色相",   key: .hue),
    // 「色调」绑 SDK `.tint`（WhiteBalanceFilter，对应 Beauty.proto ColorTint）；中性 0 → 50%。
    // `.highlights`（层次/高光，proto ColorHierarchy）在 SDK 保留，本期暂不做 UI。
    ColorParamItem(id: "q1",   name: "色调", key: .tint),
    ColorParamItem(id: "q5",   name: "色温",   key: .temperature),
    ColorParamItem(id: "q4",   name: "曝光度", key: .exposure),
    ColorParamItem(id: "q2",   name: "对比度", key: .contrast),
    ColorParamItem(id: "q3",   name: "饱和度", key: .saturation),
    // 「亮度」绑 SDK `.brightness`（BrightnessFilter，整幅 RGB 加常数）；此前误绑 `.highlights`，已按 SDK 源码语义修正。
    ColorParamItem(id: "q_n11", name: "亮度",   key: .brightness),
    // 「阴影」仅驱动 `.shadow`，不再联动写 `.highlights`，避免与「高光度」争同一 SDK 参数。
    ColorParamItem(id: "q_depth", name: "阴影", key: .shadow),
    ColorParamItem(id: "q_n4", name: "暗角",   key: .vignette),
  ]
}
// MARK: - Virtual Background Options

enum VirtualBGType: Equatable {
  case none
  case blur
  case image(VirtualBGImage)
}

enum VirtualBGImage: String {
    case demo1 = "bg_demo1_l"
    case demo2 = "bg_demo2_l"
    case demo3 = "bg_demo3_l"
    case demo4 = "bg_demo4_l"

    var id: String {
        rawValue.replacingOccurrences(of: "_l", with: "_s")
    }
}

struct VirtualBGItem: Identifiable {
  let id: String
  let name: String
  let type: VirtualBGType
  let assetName: String
  
  var icon: UIImage? {
    if id == "none" {
      return lbImage("lb_none")
    }
    return lbImage(id)
  }
  
  static let all: [VirtualBGItem] = [
      VirtualBGItem(id: "none",   name: "无",      type: .none,             assetName: "thumb"),
      VirtualBGItem(id: "bg_blur",   name: "模糊",    type: .blur,              assetName: "bg_blur"),
      VirtualBGItem(id: VirtualBGImage.demo1.id,  name: "办公室",  type: .image(.demo1),     assetName: "bg_demo1_s"),
      VirtualBGItem(id: VirtualBGImage.demo2.id,  name: "咖啡厅",  type: .image(.demo2),     assetName: "bg_demo2_s"),
      VirtualBGItem(id: VirtualBGImage.demo3.id,  name: "客厅",    type: .image(.demo3),     assetName: "bg_demo3_s"),
      VirtualBGItem(id: VirtualBGImage.demo4.id,  name: "夜景",    type: .image(.demo4),     assetName: "bg_demo4_s"),
  ]
}

// MARK: - Face Shape Categories (secondary tab for Makeup)

enum FaceShapeCategory: Int, CaseIterable {
  case all = 0
  case vShape = 1
  case round = 2
  case long = 3
  case square = 4
  
  var name: String {
    switch self {
    case .all:    return "全部"
    case .vShape: return "V脸"
    case .round:  return "圆脸"
    case .long:   return "长脸"
    case .square: return "方脸"
    }
  }
}
