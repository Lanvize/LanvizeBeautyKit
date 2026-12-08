#include <metal_stdlib>
using namespace metal;

// aspect-fill 的 UV 变换 + mask 软边界。
//
// 背景图的 aspect-fill 在 shader 里做而非 CPU 侧预缩放：预缩放要为每个分辨率产出并缓存
// 一张中间图（原实现的 `resiseImg`），而换分辨率时忘记清缓存就会拉伸变形。
// 这里只传两个 float2，背景纹理始终是原图。
struct VBCompositeParameters {
    float2 backgroundScale;
    float2 backgroundOffset;
    // mask 的软边界。Vision 的 mask 边缘本就有过渡带，直接当 alpha 用即可；
    // 这两个值用于在过渡带过宽（低质量档）时收紧，避免明显的半透明轮廓。
    float maskLow;
    float maskHigh;
};

constexpr sampler linearSampler(coord::normalized,
                                address::clamp_to_edge,
                                filter::linear);

// mask 的分辨率通常低于帧，靠采样器双线性放大。
static inline float sampleMask(texture2d<float> mask,
                               float2 uv,
                               constant VBCompositeParameters &params) {
    const float raw = mask.sample(linearSampler, uv).r;
    return saturate((raw - params.maskLow) / max(1e-5f, params.maskHigh - params.maskLow));
}

// MARK: - 可分离高斯模糊

// 9 抽样离散高斯，sigma ≈ 2 个抽样间距。
constant float kGaussianWeights[5] = { 0.2270270270f, 0.1945945946f,
                                       0.1216216216f, 0.0540540541f,
                                       0.0162162162f };

/// 横向模糊，同时降采样到目标纹理尺寸。
///
/// 降采样与第一趟模糊合并成一个 pass：模糊半径的绝大部分来自降采样本身，
/// 分开做要多写一整张中间纹理，在 TBDR 上就是多一趟主存往返。
kernel void vbBlurHorizontal(texture2d<float> source [[texture(0)]],
                             texture2d<float, access::write> destination [[texture(1)]],
                             constant float &texelSpan [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    const uint2 size = uint2(destination.get_width(), destination.get_height());
    if (gid.x >= size.x || gid.y >= size.y) {
        return;
    }
    const float2 uv = (float2(gid) + 0.5f) / float2(size);

    float3 sum = source.sample(linearSampler, uv).rgb * kGaussianWeights[0];
    for (int i = 1; i < 5; ++i) {
        const float offset = texelSpan * float(i);
        sum += source.sample(linearSampler, uv + float2(offset, 0.0f)).rgb
             * kGaussianWeights[i];
        sum += source.sample(linearSampler, uv - float2(offset, 0.0f)).rgb
             * kGaussianWeights[i];
    }
    destination.write(float4(sum, 1.0f), gid);
}

kernel void vbBlurVertical(texture2d<float> source [[texture(0)]],
                           texture2d<float, access::write> destination [[texture(1)]],
                           constant float &texelSpan [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    const uint2 size = uint2(destination.get_width(), destination.get_height());
    if (gid.x >= size.x || gid.y >= size.y) {
        return;
    }
    const float2 uv = (float2(gid) + 0.5f) / float2(size);

    float3 sum = source.sample(linearSampler, uv).rgb * kGaussianWeights[0];
    for (int i = 1; i < 5; ++i) {
        const float offset = texelSpan * float(i);
        sum += source.sample(linearSampler, uv + float2(0.0f, offset)).rgb
             * kGaussianWeights[i];
        sum += source.sample(linearSampler, uv - float2(0.0f, offset)).rgb
             * kGaussianWeights[i];
    }
    destination.write(float4(sum, 1.0f), gid);
}

// MARK: - 合成

/// 前景 = 原帧，背景 = 模糊后的原帧。
kernel void vbCompositeBlur(texture2d<float> frame [[texture(0)]],
                            texture2d<float> blurred [[texture(1)]],
                            texture2d<float> mask [[texture(2)]],
                            texture2d<float, access::write> destination [[texture(3)]],
                            constant VBCompositeParameters &params [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    const uint2 size = uint2(destination.get_width(), destination.get_height());
    if (gid.x >= size.x || gid.y >= size.y) {
        return;
    }
    const float2 uv = (float2(gid) + 0.5f) / float2(size);

    const float4 foreground = frame.read(gid);
    const float3 background = blurred.sample(linearSampler, uv).rgb;
    const float alpha = sampleMask(mask, uv, params);

    destination.write(float4(mix(background, foreground.rgb, alpha), foreground.a), gid);
}

/// 前景 = 原帧，背景 = 外部图（按 aspect-fill 采样）。
kernel void vbCompositeImage(texture2d<float> frame [[texture(0)]],
                             texture2d<float> background [[texture(1)]],
                             texture2d<float> mask [[texture(2)]],
                             texture2d<float, access::write> destination [[texture(3)]],
                             constant VBCompositeParameters &params [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    const uint2 size = uint2(destination.get_width(), destination.get_height());
    if (gid.x >= size.x || gid.y >= size.y) {
        return;
    }
    const float2 uv = (float2(gid) + 0.5f) / float2(size);

    const float4 foreground = frame.read(gid);
    const float2 backgroundUV = uv * params.backgroundScale + params.backgroundOffset;
    const float3 backgroundColor = background.sample(linearSampler, backgroundUV).rgb;
    const float alpha = sampleMask(mask, uv, params);

    destination.write(float4(mix(backgroundColor, foreground.rgb, alpha), foreground.a), gid);
}
