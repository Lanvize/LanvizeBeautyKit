#include <metal_stdlib>
#include "YCbCrToRGB.h"
using namespace metal;

// 预览的取样变换。
//
// 旋转、镜像、填充模式全部作用在**取样坐标**上，而不是几何上。原因：aspectFit 需要留黑边，
// 若用几何表达就得让四边形缩小并单独清背景；作用在 uv 上则取样越界即为黑边，
// 三种变换合成一次矩阵乘法，单趟 pass 全部搞定。
//
// 这也是「不把旋转烘进像素」的落点——像素始终是自然朝向，旋转只存在于这个矩阵里。
struct PreviewParameters {
    // 旋转 + 镜像，作用于以 0.5 为原点的居中坐标。
    float2x2 orientation;
    // 填充模式导出的取样缩放。>1 会取到 [0,1] 之外（aspectFit 的黑边），<1 为裁切（aspectFill）。
    float2 sampleScale;
};

struct PreviewVertexOut {
    float4 position [[position]];
    float2 uv;
};

// 全屏三角带的四个角。写死而非传顶点缓冲：它永远是这四个点。
constant float2 kQuadPositions[4] = {
    float2(-1.0, -1.0),
    float2( 1.0, -1.0),
    float2(-1.0,  1.0),
    float2( 1.0,  1.0)
};

vertex PreviewVertexOut previewVertex(uint vertexID [[vertex_id]],
                                      constant PreviewParameters &params [[buffer(0)]]) {
    const float2 position = kQuadPositions[vertexID];

    // Metal 的 NDC y 向上，纹理 v 向下，故此处翻 y 得到基础 uv。
    float2 uv = float2(position.x, -position.y) * 0.5 + 0.5;

    // 以中心为原点做旋转/镜像与缩放，避免变换把画面推离中心。
    float2 centered = uv - 0.5;
    centered = params.orientation * centered;
    centered *= params.sampleScale;

    PreviewVertexOut out;
    out.position = float4(position, 0.0, 1.0);
    out.uv = centered + 0.5;
    return out;
}

// aspectFit 的黑边在这里判定：取样坐标越界即输出不透明黑。
// 用 clamp_to_edge 采样器会把边缘像素拉成条纹——那看起来像渲染 bug 而非留黑。
static inline bool previewIsOutsideFrame(float2 uv) {
    return uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0;
}

constexpr sampler previewSampler(coord::normalized,
                                 address::clamp_to_edge,
                                 filter::linear);

fragment float4 previewFragment(PreviewVertexOut in [[stage_in]],
                                texture2d<float> source [[texture(0)]]) {
    if (previewIsOutsideFrame(in.uv)) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }
    return float4(source.sample(previewSampler, in.uv).rgb, 1.0);
}

/// NV12 直接上屏，不经入口归一化。
///
/// ## 为什么这里可以有第二份 YCbCr→RGB，而此前不行
///
/// 此前拒收 YCbCr 的理由是「两处各写一份矩阵，改了一边忘了另一边就是往返偏色，
/// 而那种色偏无从定位」。那个理由针对的是**各写一份常数**，不是针对「有两个 shader」。
///
/// 系数与 range 现在由 `YCbCrToRGBParameters` 单点算出，本函数与
/// `ColorConversion.metal` 的 `ycbcrToRGB` 收的是同一个结构体的同一份字节。
/// 于是它们不可能分叉——分叉需要两份数据，而这里只有一份。
///
/// ## 为什么值得为预览单开这一路
///
/// 预览上有一条**完全不过处理链**的快路：美颜与虚拟背景都关时，相机的 NV12 原样上屏。
/// 那条路径今天的 GPU 工作量是零（`AVSampleBufferDisplayLayer` 的 YUV→RGB 由显示硬件
/// 免费做）。若预览只收 BGRA，就得给这条路加一趟归一化 compute——用一次全帧 GPU 写
/// 去换取一次本来免费的转换。在这里多一个 fragment 变体是更便宜的那一侧：
/// 采样与算术都发生在已经要跑的那趟 pass 里，不额外读写任何一块内存。
fragment float4 previewFragmentNV12(PreviewVertexOut in [[stage_in]],
                                    texture2d<float> luma [[texture(0)]],
                                    texture2d<float> chroma [[texture(1)]],
                                    constant YCbCrToRGBParameters &parameters [[buffer(0)]]) {
    if (previewIsOutsideFrame(in.uv)) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }
    // 色度用双线性而非入口归一化那边的最近邻：那边选最近邻是为了让「纯色进纯色出」
    // 成为可断言的性质，而这里的产物只上屏、不参与任何逐像素比对，
    // 双线性在 2×2 边界上观感更好。
    const float y = luma.sample(previewSampler, in.uv).r;
    const float2 cbcr = chroma.sample(previewSampler, in.uv).rg;
    return float4(ycbcrToRGB(y, cbcr.x, cbcr.y, parameters), 1.0);
}
