## Why

导入 HDR 视频（HLG / PQ，BT.2020 色域）后，关闭美颜或长按查看原视频时画面明显过曝（像加了一层曝光）。经诊断（`updateMetalShowFrame` 上屏帧日志）确认：源视频带 `ColorPrimaries=ITU_R_2020 / TransferFunction=ITU_R_2100_HLG / YCbCrMatrix=ITU_R_2020`，而整条媒体管线是按 SDR 设计的，缺少 HDR→SDR 归一化。同一段 HDR 内容在两条渲染路径里被解释成两种结果，导致亮度不一致：

- 美颜路径：GPUPixel(OpenGL) 忽略 HDR 标签，把 HLG 码值当 SDR 处理，输出无色彩附件的 NV12 → 显示层当 SDR 显示（用户习惯的样子）。
- 原视频 / bypass 路径：AVPlayer 解出的 BGRA 保留 HLG+BT.2020 标签 → `AVSampleBufferDisplayLayer` 按 HLG 解码显示 → 过曝。

导出链路（`VideoAssetReader` 裸读 BGRA + `VideoAssetWriter` 硬写 709 元数据）是同一根因的第二个受害者：像素仍是 HLG 码值，容器却标 709，颜色/亮度与预览不一致。

## What Changes

- 在媒体管线最前端引入 **HDR→SDR (BT.709) tone mapping**，通过 `AVMutableVideoComposition` 的 color properties 让 AVFoundation 内置 compositor 自动完成，使预览与导出的解码输出统一为 SDR BT.709 BGRA。
- 预览：`VideoPlayerPreview` 的 `AVPlayerItem` 挂载 709 `videoComposition`。
- 导出：`VideoAssetReader` 由 `AVAssetReaderTrackOutput` 改为 `AVAssetReaderVideoCompositionOutput` + 同一 709 `videoComposition`。
- 仅当**检测到 HDR 源**（transfer function 为 HLG 或 PQ）时启用转换；SDR 源保持现有裸解码路径，零风险、零额外开销。
- HDR 检测：从视频轨的 `formatDescriptions` 读取 transfer function 判定。
- 移除本次排查临时加入的 `DISPLAY-DIAG` 过曝诊断日志。

## Capabilities

### New Capabilities
- `video-color-management`: 定义媒体管线的色彩空间归一化契约——HDR(HLG/PQ, BT.2020) 源在预览与导出前统一 tone map 到 SDR(BT.709)，保证美颜路径、原视频/bypass 路径、导出结果三者亮度与色彩一致。

### Modified Capabilities
<!-- 无既有 spec（openspec/specs/ 为空），不涉及既有 requirement 变更。 -->

## Impact

- 代码：
  - `Sources/LanvizeBeautyKit/VideoExport/VideoPlayerPreview.swift`（预览取帧）
  - `Sources/LanvizeBeautyKit/VideoExport/VideoAssetReader.swift`（导出读帧）
  - `Sources/LanvizeBeautyKit/Camera/LBMediaController.swift`（移除诊断日志）
  - 可能新增一个 HDR 检测 / videoComposition 构建的小工具类型
- 行为：HDR 视频在美颜时的观感会从"HLG 当 SDR"变为正确的 tone-mapped SDR（高光不再过曝、更自然）；SDR 视频完全不变。
- 依赖：仅使用系统 AVFoundation，无第三方新增。
- 性能：HDR 源会因 videoComposition 合成增加解码开销（尤其 4K）；SDR 源不受影响。
