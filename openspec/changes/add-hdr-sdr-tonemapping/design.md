## Context

媒体管线（预览 + 导出）按 SDR 假设构建，但用户可导入 iPhone 拍摄的 HDR 视频（HLG，BT.2020；也可能是 PQ）。当前无任何 HDR→SDR 归一化，导致同一段 HDR 内容在不同路径下亮度不一致。

诊断实锤（`LBMediaController.updateMetalShowFrame` 逐帧打印上屏 buffer 的色彩附件）：

- 美颜帧：`NV12-420f`，`ColorPrimaries/TransferFunction/YCbCrMatrix = nil`（GPUPixel 输出剥离了色彩附件）。
- 原视频帧：`BGRA`，`ColorPrimaries=ITU_R_2020 / TransferFunction=ITU_R_2100_HLG / YCbCrMatrix=ITU_R_2020`。

两条路径共用同一个 `AVSampleBufferDisplayLayer`（`FilterPreviewView`）：无附件的 NV12 被当 SDR 直显；带 HLG 附件的 BGRA 被按 HLG 解码 → 过曝。

当前关键代码位置：
- `VideoPlayerPreview.swift:146` `AVPlayerItem(asset:)` 未设 `videoComposition`；`:149` output 仅设 BGRA。
- `VideoAssetReader.swift:142-145` `AVAssetReaderTrackOutput` 仅设 BGRA，无 composition。
- `VideoAssetWriter.swift:132-136` 已硬写 709 元数据（当前与实际像素不符）。

## Goals / Non-Goals

**Goals:**
- HDR(HLG/PQ, BT.2020) 源在进入管线前统一 tone map 成 SDR(BT.709)，使美颜、原视频/bypass、导出三者亮度与色彩一致。
- 消除"关闭美颜 / 长按看原视频"时的过曝。
- 修复导出视频颜色（像素真正为 709，与容器元数据一致）。
- SDR 源零行为变化、零额外开销。

**Non-Goals:**
- 不做真正的 HDR 显示 / EDR 输出（不保留 HDR，统一降级到 SDR）。
- 不改动 GPUPixel、`FilterPreviewView`、bypass 分支逻辑（它们将自动获得统一的 SDR 输入）。
- 不引入自定义 Metal tone mapping（交给系统 compositor）。
- 不做纯"止血"方案（剥离标签），直接上正解。

## Decisions

### 决策 1：用 `AVMutableVideoComposition` 的 color properties 触发系统 tone mapping

在 `AVPlayerItem`（预览）与 `AVAssetReader`（导出）上挂载 `AVMutableVideoComposition(propertiesOf: asset)`，并设置：

```
colorPrimaries       = AVVideoColorPrimaries_ITU_R_709_2
colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
colorYCbCrMatrix     = AVVideoYCbCrMatrix_ITU_R_709_2
```

AVFoundation 内置 compositor 会据此自动完成 HDR→SDR tone mapping（WWDC20「Edit and play back HDR video with AVFoundation」明确说明该行为）。输出仍为 BGRA，但已是 709 SDR。

**为什么选它（而非其他）：**
- **备选 A：output settings 里带 `AVVideoColorPropertiesKey`**（`AVPlayerItemVideoOutput` / `AVAssetReaderTrackOutput` 的 output color properties）。更轻量、无需 compositor，但 Apple 对 HDR→SDR tone mapping 的"自动"保证主要挂在 videoComposition 上；output color properties 更多用于 color space 转换/EDR 场景，对 HLG/PQ 的 tone map 质量需实测。→ 作为 fallback 保留。
- **备选 B：自定义 Metal/CoreImage tone mapping**。可控但复杂、要接进两条路径、要处理 HLG/PQ 两套 EOTF，维护成本高。放弃。

### 决策 2：仅对 HDR 源启用（检测 transfer function）

从视频轨的 `CMFormatDescription` 读取 `kCMFormatDescriptionExtension_TransferFunction`，当为 HLG(`ITU_R_2100_HLG`) 或 PQ(`SMPTE_ST_2084_PQ`) 时判定为 HDR，才挂载 videoComposition；否则保持现有裸解码路径。

**理由：** SDR 源零风险、零合成开销；避免给所有视频引入 compositor 带来的性能/兼容回归。

### 决策 3：导出 reader 改为 `AVAssetReaderVideoCompositionOutput`

`AVAssetReaderTrackOutput` 不接受 videoComposition，必须换成 `AVAssetReaderVideoCompositionOutput(videoTracks:videoSettings:)` 并设 `output.videoComposition`。output pixel format 仍为 BGRA。仅在 HDR 源时切换；SDR 源继续用现有 `AVAssetReaderTrackOutput`。

`VideoAssetWriter` 的 709 元数据保持不变——tone map 后像素真正是 709，标签终于名副其实。

### 决策 5：videoComposition 只做色彩、不做旋转（保持像素自然方向）

**背景（实现期发现，推翻原假设）：** `AVMutableVideoComposition(propertiesOf:)` 在现代 iOS 上会把源的 `preferredTransform` **烘焙进合成结果**（输出摆正后的像素、renderSize 变为显示方向）。而本项目的核心不变量是「像素永远保持自然方向，旋转只用几何方式表达」（预览图层 transform / 导出容器 transform / 拍照 EXIF，统一由 `_currentRotation` 从 `preferredTransform` seed）。两者叠加会导致竖屏视频多转 90°、预览与导出都显示成横屏。

**决定：** 在 `makeSDRVideoComposition` 中把 `renderSize` 设回自然尺寸，并用 identity transform 覆盖 layer instruction，使合成**只做 tone mapping、不改方向**。这样 HDR 帧与 SDR 裸解码帧方向一致，既有几何旋转逻辑（预览/导出/拍照）无需分叉即通用。

**为什么不让 HDR 路径跳过几何旋转：** 会使两条路径的方向语义分叉，污染共享的导出/拍照旋转代码，风险更高。

### 决策 4：封装一个 HDR 检测 + composition 构建的工具

新增一个轻量类型（如 `HDRVideoNormalizer` / `VideoColorNormalization`），提供：
- `isHDR(asset:) async -> Bool`（读 transfer function）
- `makeSDRVideoComposition(for asset:) async -> AVMutableVideoComposition?`（HDR 才返回非 nil）

供预览与导出复用，避免逻辑重复。

## Risks / Trade-offs

- [videoComposition 增加解码/合成开销，4K HDR 预览可能掉帧] → 仅 HDR 源启用；预览已有 backpressure+coalescing（`LBMediaController`）；必要时对预览降分辨率合成或退回 output-color-properties 方案（备选 A）。
- [系统 tone mapping 观感与"HLG 当 SDR"的旧观感不同，用户可能觉得变了] → 这是预期修复（旧观感是错误的）；新观感更自然、不过曝。实测确认可接受。
- [`AVMutableVideoComposition(propertiesOf:)` 对某些无 frameDuration/异常轨的 asset 可能构建失败] → 构建失败时安全回退到裸解码路径（等价于当前行为），不阻断播放/导出。
- [PQ 源与 HLG 源 tone map 曲线不同] → 交给系统 compositor 统一处理，我方只声明目标 709。
- [导出改用 VideoCompositionOutput 可能影响现有 A/V interleave / EOF 逻辑] → 仅替换 video output 构造，读取/pump/EOF 流程不变；SDR 源完全走旧路径，回归面可控。

## Migration Plan

1. 先落地检测 + composition 工具，默认仅 HDR 生效，SDR 走旧路径（灰度安全）。
2. 预览接入 → 真机验证 HDR 视频美颜/关闭美颜/长按对比三态一致、SDR 视频无变化。
3. 导出接入 → 验证导出 HDR 视频颜色与预览一致。
4. 移除 `DISPLAY-DIAG` 诊断日志。
- 回滚：工具返回 nil（视同非 HDR）即可整体退回当前行为。

## Open Questions

- 是否需要在 UI 上提示"HDR 已转换为 SDR"？（当前假设不需要，静默处理。）
- 备选 A（output color properties）在本项目 HLG 素材上的 tone map 质量是否足够好、能否省掉 compositor 开销？留待实现期做一次对比实测。
