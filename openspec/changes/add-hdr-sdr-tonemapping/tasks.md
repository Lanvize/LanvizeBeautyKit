## 1. HDR 检测与 composition 工具

- [x] 1.1 新增工具类型（如 `VideoColorNormalization`），提供 `isHDR(asset:) async -> Bool`，从视频轨 `CMFormatDescription` 读取 transfer function，识别 HLG(`ITU_R_2100_HLG`)/PQ(`SMPTE_ST_2084_PQ`) 为 HDR
- [x] 1.2 增加 `makeSDRVideoComposition(for asset:) async -> AVMutableVideoComposition?`：HDR 源返回设置了 709 `colorPrimaries/colorTransferFunction/colorYCbCrMatrix` 的 composition，SDR 源或构建失败返回 nil
- [ ] 1.3 为工具补充针对 HLG/PQ/SDR/异常轨的单元测试或 fixture 验证（若有测试基座）—— 当前 Package.swift 无测试 target，跳过

## 2. 预览接入（VideoPlayerPreview）

- [x] 2.1 在 `load(url:)` 或 `start()` 中调用检测，HDR 源时将 `AVMutableVideoComposition` 赋给 `playerItem.videoComposition`
- [x] 2.2 SDR 源保持现有裸解码路径不变（不挂 composition）
- [x] 2.3 composition 构建失败时回退裸解码，不阻断播放

## 3. 导出接入（VideoAssetReader）

- [x] 3.1 HDR 源时用 `AVAssetReaderVideoCompositionOutput(videoTracks:videoSettings:)` + `output.videoComposition = <709 composition>` 替代 `AVAssetReaderTrackOutput`（output 仍为 BGRA）
- [x] 3.2 SDR 源继续使用现有 `AVAssetReaderTrackOutput` 路径
- [x] 3.3 确认改动不影响 `readVideoFrameSync` 拉帧、A/V interleave 与 EOF 逻辑（`videoOutput` 改为 `AVAssetReaderOutput` 基类，读取接口不变）
- [x] 3.4 确认 `VideoAssetWriter` 的 709 元数据保持不变（此时像素已真正为 709）

## 4. 清理

- [x] 4.1 移除 `LBMediaController.updateMetalShowFrame` 相关的 `DISPLAY-DIAG` 过曝诊断日志（`logDisplayBufferDiagnostics` / `attachmentString` / `fourCCString` / `lastDisplayDiagSignature`）

## 5. 旋转修复（实现期发现 videoComposition 会烘焙 preferredTransform）

- [x] 5.1 `makeSDRVideoComposition` 保持像素自然方向：`renderSize` 设为自然尺寸 + layer instruction `setTransform(.identity)`，抵消 `(propertiesOf:)` 默认烘焙的旋转
- [x] 5.2 复用同一工具，预览与导出 HDR 路径同时修复（帧回到自然方向，几何旋转逻辑通用）
- [ ] 5.3 真机验证：HDR 竖屏视频预览方向正确、不再变横屏
- [ ] 5.4 真机验证：HDR 竖屏视频导出方向正确

## 6. 真机验证

- [ ] 6.1 HDR(HLG) 视频：美颜开 / 关闭美颜 / 长按看原视频，三态亮度与色彩一致、无过曝
- [ ] 6.2 SDR 视频：预览与导出与改动前完全一致，无回归
- [ ] 6.3 导出 HDR 视频：输出文件颜色/亮度与预览一致，元数据与像素一致
- [ ] 6.4 性能抽查：4K HDR 预览无明显掉帧（观察 `[PreviewPerf]` 指标）；若不达标评估退回 output-color-properties 备选方案
- [ ] 6.5 PQ 源（若可取得素材）复测一遍以上场景
