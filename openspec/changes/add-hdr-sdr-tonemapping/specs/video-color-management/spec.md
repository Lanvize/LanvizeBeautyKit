## ADDED Requirements

### Requirement: HDR 源检测

系统 SHALL 在加载视频资产时判定其是否为 HDR，依据视频轨 `CMFormatDescription` 的 transfer function：当为 HLG (`ITU_R_2100_HLG`) 或 PQ (`SMPTE_ST_2084_PQ`) 时判定为 HDR，其余判定为 SDR。

#### Scenario: 检测到 HLG 视频

- **WHEN** 导入的视频轨 transfer function 为 `ITU_R_2100_HLG`
- **THEN** 系统 MUST 判定该源为 HDR

#### Scenario: 检测到 PQ 视频

- **WHEN** 导入的视频轨 transfer function 为 `SMPTE_ST_2084_PQ`
- **THEN** 系统 MUST 判定该源为 HDR

#### Scenario: 普通 SDR 视频

- **WHEN** 导入的视频轨 transfer function 为 `ITU_R_709_2` 或未标注
- **THEN** 系统 MUST 判定该源为 SDR

### Requirement: HDR 源在预览前统一 tone map 到 SDR BT.709

对判定为 HDR 的源，系统 SHALL 在预览解码前通过 `AVMutableVideoComposition` 的 color properties (BT.709 primaries / transfer function / YCbCr matrix) 使 AVFoundation 完成 HDR→SDR tone mapping，使解码输出为 SDR BT.709。SDR 源 SHALL 保持原有裸解码路径不变。

#### Scenario: 预览 HDR 视频

- **WHEN** 用户导入 HDR 视频并进入预览
- **THEN** 送往显示层的帧 MUST 是经 tone map 的 SDR BT.709 内容，不得出现过曝

#### Scenario: 预览 SDR 视频

- **WHEN** 用户导入 SDR 视频并进入预览
- **THEN** 解码路径 MUST 与现状一致，不引入额外合成开销

### Requirement: 预览三态色彩一致

对同一段视频，美颜开启、关闭美颜、长按查看原视频三种状态下，系统 SHALL 保证画面亮度与色彩一致，不因渲染路径切换而突变。

#### Scenario: HDR 视频关闭美颜

- **WHEN** 预览 HDR 视频时用户关闭美颜或长按查看原视频（走 bypass 直出路径）
- **THEN** 画面 MUST 与美颜开启时亮度一致，不得过曝

#### Scenario: 美颜开关切换

- **WHEN** 用户在美颜开启与关闭之间切换
- **THEN** 画面 MUST NOT 出现整体亮度跳变

### Requirement: HDR 源导出结果与预览一致

对 HDR 源，系统 SHALL 在导出读帧阶段应用与预览相同的 SDR BT.709 tone mapping（经由 `AVAssetReaderVideoCompositionOutput` + 同一 videoComposition），使导出视频的像素为真正的 SDR BT.709，与容器写入的 709 元数据一致，且与预览观感一致。

#### Scenario: 导出 HDR 视频

- **WHEN** 用户导出一段 HDR 源视频
- **THEN** 导出文件的实际像素 MUST 为 SDR BT.709，颜色与亮度 MUST 与预览一致，不得过曝或偏色

#### Scenario: 导出 SDR 视频

- **WHEN** 用户导出一段 SDR 源视频
- **THEN** 导出读帧路径 MUST 与现状一致

### Requirement: tone mapping 构建失败时安全回退

当无法为某资产构建有效的 SDR videoComposition 时，系统 SHALL 回退到裸解码路径（等价于当前 SDR 行为），不得阻断预览或导出。

#### Scenario: composition 构建失败

- **WHEN** 为某 HDR 资产构建 `AVMutableVideoComposition` 失败
- **THEN** 系统 MUST 回退到裸解码路径并继续预览/导出，不得崩溃或中断
