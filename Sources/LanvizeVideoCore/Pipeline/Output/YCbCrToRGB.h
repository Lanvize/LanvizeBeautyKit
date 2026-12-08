#pragma once

#include <metal_stdlib>

// Y'CbCr → RGB 的**唯一**一份 Metal 实现。
//
// 抽成头文件而不是让各 shader 各写一遍：进程里现在有三处要做这个换算——
// 入口归一化（`ColorConversion.metal`）、预览的 NV12 直显（`Preview.metal`）、
// 以及 gpupixel 里 GLES2 的双平面 shader。前两处共用本文件，第三处在另一个语言里，
// 靠 uniform 收同一份字节（见 Swift 侧 `YCbCrToRGBParameters` 的说明）。
//
// 各写一份的代价不是重复，而是**不可归因**：两处的常数一旦分叉，症状是往返后整体
// 偏色，而这条链上还有美颜、调色、LUT，没人能从画面反推出是哪一级把颜色改坏了。

// 与 Swift 侧 `YCbCrToRGBParameters` 逐字段对应。
// 全部用 float4：单一 16 字节对齐规则，不给两侧的填充留出分歧空间。
struct YCbCrToRGBParameters {
    float4 coefficients;  // x = R←Cr, y = G←Cb, z = G←Cr, w = B←Cb
    float4 scaleBias;     // x,y = 亮度 scale/bias；z,w = 色度 scale/bias
};

/// Y'CbCr → RGB。先按 scale/bias 反解回 [0,1] 与 [-0.5,0.5]，再乘反变换系数。
///
/// 结果可能略微越界（色度采样与量化所致），写入 unorm 纹理时由硬件钳制，
/// 这与各家解码器的行为一致，不额外 saturate。
static inline metal::float3 ycbcrToRGB(float luma,
                                       float chromaBlue,
                                       float chromaRed,
                                       constant YCbCrToRGBParameters &parameters) {
    const float y = (luma - parameters.scaleBias.y) / parameters.scaleBias.x;
    const float cb = (chromaBlue - parameters.scaleBias.w) / parameters.scaleBias.z;
    const float cr = (chromaRed - parameters.scaleBias.w) / parameters.scaleBias.z;

    return metal::float3(y + parameters.coefficients.x * cr,
                         y + parameters.coefficients.y * cb
                           + parameters.coefficients.z * cr,
                         y + parameters.coefficients.w * cb);
}
