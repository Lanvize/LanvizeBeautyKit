#include <metal_stdlib>
#include "YCbCrToRGB.h"
using namespace metal;

// 与 Swift 侧 ColorConversionParameters 逐字段对应。
// 全部用 float4：单一 16 字节对齐规则，不给两侧的填充留出分歧空间。
struct ColorConversionParameters {
    float4 lumaCoefficients;        // xyz = RGB→Y
    float4 chromaBlueCoefficients;  // xyz = RGB→Cb
    float4 chromaRedCoefficients;   // xyz = RGB→Cr
    float4 scaleBias;               // x,y = 亮度 scale/bias；z,w = 色度 scale/bias
};

// `YCbCrToRGBParameters` 与 `ycbcrToRGB` 在 YCbCrToRGB.h 里，与预览那条 NV12 直显路
// 共用同一份。见该文件开头关于「各写一份的代价是不可归因」的说明。

/// NV12 → BGRA。线程网格按全分辨率的目标平面划分。
///
/// 色度用最近邻上采样（`gid / 2`）而非双线性：双线性画质略好，但会让「纯色输入应得纯色输出」
/// 这类可断言的性质在边界上不再成立，而入口转换的首要要求是可验证的正确性。
kernel void nv12ToBGRA(texture2d<float, access::read> luma [[texture(0)]],
                       texture2d<float, access::read> chroma [[texture(1)]],
                       texture2d<float, access::write> destination [[texture(2)]],
                       constant YCbCrToRGBParameters &parameters [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]])
{
    const uint2 size = uint2(destination.get_width(), destination.get_height());
    if (gid.x >= size.x || gid.y >= size.y) {
        return;
    }

    const uint2 chromaSize = uint2(chroma.get_width(), chroma.get_height());
    const uint2 chromaCoordinate = min(gid / 2u, chromaSize - uint2(1u, 1u));
    const float2 cbcr = chroma.read(chromaCoordinate).rg;

    const float3 rgb = ycbcrToRGB(luma.read(gid).r, cbcr.x, cbcr.y, parameters);
    destination.write(float4(rgb, 1.0), gid);
}

/// I420 → BGRA。与 NV12 的唯一差别是色度分处两个单通道平面。
kernel void i420ToBGRA(texture2d<float, access::read> luma [[texture(0)]],
                       texture2d<float, access::read> chromaBlue [[texture(1)]],
                       texture2d<float, access::read> chromaRed [[texture(2)]],
                       texture2d<float, access::write> destination [[texture(3)]],
                       constant YCbCrToRGBParameters &parameters [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]])
{
    const uint2 size = uint2(destination.get_width(), destination.get_height());
    if (gid.x >= size.x || gid.y >= size.y) {
        return;
    }

    const uint2 chromaSize = uint2(chromaBlue.get_width(), chromaBlue.get_height());
    const uint2 chromaCoordinate = min(gid / 2u, chromaSize - uint2(1u, 1u));

    const float3 rgb = ycbcrToRGB(luma.read(gid).r,
                                  chromaBlue.read(chromaCoordinate).r,
                                  chromaRed.read(chromaCoordinate).r,
                                  parameters);
    destination.write(float4(rgb, 1.0), gid);
}

/// BGRA → NV12，一次 dispatch 同时写入 Y 与 UV 两个平面。
///
/// 线程网格按**色度平面**划分：每个线程负责一个色度像素，也就是亮度平面上的一个 2×2 块。
/// 这样 UV 的 2×2 降采样就是线程自身的循环，不需要额外一趟 pass；换成两趟 render pass
/// 也可行，但降采样得靠采样器插值表达，反而绕。
///
/// 源纹理为 .bgra8Unorm（非 sRGB），read() 返回的已是 RGBA 顺序的伽马编码值——
/// Y'CbCr 正是定义在伽马编码值上的，不能先转线性。
kernel void bgraToNV12(texture2d<float, access::read> source [[texture(0)]],
                       texture2d<float, access::write> luma [[texture(1)]],
                       texture2d<float, access::write> chroma [[texture(2)]],
                       constant ColorConversionParameters &parameters [[buffer(0)]],
                       uint2 chromaCoordinate [[thread_position_in_grid]])
{
    const uint2 chromaSize = uint2(chroma.get_width(), chroma.get_height());
    if (chromaCoordinate.x >= chromaSize.x || chromaCoordinate.y >= chromaSize.y) {
        return;
    }

    const uint2 lumaSize = uint2(luma.get_width(), luma.get_height());
    const uint2 blockOrigin = chromaCoordinate * 2u;

    const float lumaScale = parameters.scaleBias.x;
    const float lumaBias = parameters.scaleBias.y;
    const float chromaScale = parameters.scaleBias.z;
    const float chromaBias = parameters.scaleBias.w;

    float3 rgbSum = float3(0.0);
    for (uint dy = 0u; dy < 2u; ++dy) {
        for (uint dx = 0u; dx < 2u; ++dx) {
            // 奇数尺寸时钳到边界像素。此时相邻线程会写入同一位置，
            // 但写的是同一个值，故无竞态后果。
            const uint2 coordinate = min(blockOrigin + uint2(dx, dy),
                                         lumaSize - uint2(1u, 1u));
            const float3 rgb = source.read(coordinate).rgb;

            const float y = dot(rgb, parameters.lumaCoefficients.xyz) * lumaScale + lumaBias;
            luma.write(float4(y, 0.0, 0.0, 1.0), coordinate);

            rgbSum += rgb;
        }
    }

    // 色度取 2×2 平均后再转换。先转换再平均在数学上几乎等价（转换是线性的），
    // 但先平均少三次点积。
    const float3 rgbAverage = rgbSum * 0.25;
    const float cb = dot(rgbAverage, parameters.chromaBlueCoefficients.xyz)
                     * chromaScale + chromaBias;
    const float cr = dot(rgbAverage, parameters.chromaRedCoefficients.xyz)
                     * chromaScale + chromaBias;

    chroma.write(float4(cb, cr, 0.0, 1.0), chromaCoordinate);
}
