import Metal
import simd

public enum PreviewFillMode: Hashable {
    case aspectFit
    case aspectFill
}

/// 显示朝向。
public struct PreviewOrientation: Hashable {
    public var rotation: VideoRotation
    public var isMirrored: Bool

    public init(rotation: VideoRotation = .rotation0, isMirrored: Bool = false) {
        self.rotation = rotation
        self.isMirrored = isMirrored
    }
}

public enum PreviewRenderError: Error, CustomStringConvertible {
    case pipelineCreationFailed(String)
    case unsupportedFrameFormat(VideoPixelFormat)
    case encoderCreationFailed

    public var description: String {
        switch self {
        case .pipelineCreationFailed(let reason):
            return "预览渲染管线创建失败：\(reason)"
        case .unsupportedFrameFormat(let format):
            return """
            预览渲染 BGRA 与 NV12，收到 \(format)。I420 未支持：预览上没有 I420 来源，\
            为它加一路 shader 就是加一条无人走、也无人验的路径。
            """
        case .encoderCreationFailed:
            return "无法创建预览渲染编码器。"
        }
    }
}

/// 把一帧的 Metal 纹理渲染到任意目标纹理。
///
/// 与 `MetalPreviewSink` 分开是为了可测：sink 的目标是 `CAMetalLayer` 的 drawable，
/// 单测里拿不到也读不回；渲染器的目标是任意 `MTLTexture`，于是填充模式、旋转、镜像
/// 这些容易写反的几何变换可以在离屏纹理上逐像素断言。
///
/// 三种变换（旋转、镜像、填充）全部作用在取样坐标上，见 `Preview.metal` 的说明。
public final class MetalPreviewRenderer {

    private let bgraPipeline: MTLRenderPipelineState
    /// NV12 直显用的管线。
    ///
    /// 与 BGRA 那条一起在 init 里建好，而不是首次遇到 NV12 帧才懒建：预览上两种格式
    /// 会在同一次会话里来回换（美颜开 → BGRA，美颜关 → NV12 快路），
    /// 懒建意味着用户每次拨开关都可能撞上一次管线编译，而那是几十毫秒级的同步操作。
    private let nv12Pipeline: MTLRenderPipelineState
    private let pixelFormat: MTLPixelFormat

    public init(context: GPUContext,
                targetPixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        let library = try MetalLibrary.load(device: context.device)
        guard let vertexFunction = library.makeFunction(name: "previewVertex") else {
            throw PreviewRenderError.pipelineCreationFailed("previewVertex 未找到")
        }

        func makePipeline(fragmentNamed name: String) throws -> MTLRenderPipelineState {
            guard let fragmentFunction = library.makeFunction(name: name) else {
                throw PreviewRenderError.pipelineCreationFailed("\(name) 未找到")
            }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertexFunction
            descriptor.fragmentFunction = fragmentFunction
            descriptor.colorAttachments[0].pixelFormat = targetPixelFormat
            do {
                return try context.device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                throw PreviewRenderError.pipelineCreationFailed(String(describing: error))
            }
        }

        bgraPipeline = try makePipeline(fragmentNamed: "previewFragment")
        nv12Pipeline = try makePipeline(fragmentNamed: "previewFragmentNV12")
        self.pixelFormat = targetPixelFormat
    }

    /// 把 `frame` 渲染进 `target`。
    ///
    /// 朝向默认取自 `frame.metadata`：它是帧的属性，录制与导出读的是同一份，
    /// 由两处分别持有就会出现「预览转了、导出没转」。`orientationOverride` 仅供过渡期，
    /// 见 `MetalPreviewSink.orientationOverride`。
    ///
    /// 接受 BGRA 与 NV12 两种输入。NV12 存在是为了预览上那条**完全不过处理链**的快路
    /// （美颜与虚拟背景都关时相机帧原样上屏）：若只收 BGRA，那条路就得先付一趟
    /// 归一化 compute，用一次全帧 GPU 写换一次在这里几乎免费的换算。
    public func encode(into commandBuffer: MTLCommandBuffer,
                       frame: VideoFrame,
                       target: MTLTexture,
                       fillMode: PreviewFillMode,
                       orientationOverride: PreviewOrientation? = nil) throws {
        let pipeline: MTLRenderPipelineState
        switch frame.format {
        case .bgra:
            pipeline = bgraPipeline
        case .nv12FullRange, .nv12VideoRange:
            pipeline = nv12Pipeline
        case .i420FullRange, .i420VideoRange:
            throw PreviewRenderError.unsupportedFrameFormat(frame.format)
        }

        let orientation = orientationOverride
            ?? PreviewOrientation(rotation: frame.metadata.rotation,
                                  isMirrored: frame.metadata.isMirrored)

        var parameters = Self.makeParameters(
            frameWidth: frame.width,
            frameHeight: frame.height,
            targetWidth: target.width,
            targetHeight: target.height,
            rotation: orientation.rotation,
            isMirrored: orientation.isMirrored,
            fillMode: fillMode
        )

        let passDescriptor = MTLRenderPassDescriptor()
        passDescriptor.colorAttachments[0].texture = target
        passDescriptor.colorAttachments[0].loadAction = .clear
        passDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0,
                                                                     blue: 0, alpha: 1)
        passDescriptor.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor)
        else {
            throw PreviewRenderError.encoderCreationFailed
        }
        defer { encoder.endEncoding() }

        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&parameters,
                               length: MemoryLayout<PreviewParameters>.stride,
                               index: 0)

        // 平面按格式逐个绑定。BGRA 一张，NV12 两张外加一份色彩参数——
        // 参数与入口归一化用的是同一个初始化器、同一组输入，因此两条路算不出不同的颜色。
        let planes = try frame.planeTextures()
        for (index, plane) in planes.enumerated() {
            encoder.setFragmentTexture(plane.texture, index: index)
        }
        if frame.format != .bgra {
            var color = YCbCrToRGBParameters(matrix: frame.metadata.colorSpace.matrix,
                                             range: frame.format.colorRange)
            encoder.setFragmentBytes(&color,
                                     length: MemoryLayout<YCbCrToRGBParameters>.stride,
                                     index: 0)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    /// 由朝向与填充模式导出取样变换。
    ///
    /// 拆成 static 且不依赖实例状态，是为了让这段几何推导能被直接单测——
    /// 填充模式与旋转的组合是最容易写反的地方（尤其 90°/270° 下宽高互换后
    /// 该跟谁比长宽比），而写反的表现是「某个方向下画面被拉长」，
    /// 不看数值只看画面很难判断是拉长还是本来就该这样。
    static func makeParameters(frameWidth: Int,
                               frameHeight: Int,
                               targetWidth: Int,
                               targetHeight: Int,
                               rotation: VideoRotation,
                               isMirrored: Bool,
                               fillMode: PreviewFillMode) -> PreviewParameters {
        let radians = Float(rotation.degrees) * .pi / 180
        let cosine = cos(radians)
        let sine = sin(radians)
        // 列主序。这是取样坐标的旋转，与画面旋转方向相反——取样转 +θ 等于画面转 −θ。
        var orientation = simd_float2x2(SIMD2<Float>(cosine, sine),
                                       SIMD2<Float>(-sine, cosine))
        if isMirrored {
            // 镜像作用在旋转**之后**的屏幕空间，与 FilterPreviewView 既有约定一致：
            // 「翻转」在观看者视角下永远是水平镜像。若作用在旋转之前的内容空间，
            // 90°/270° 的源看起来会变成垂直翻转。
            orientation = simd_mul(simd_float2x2(SIMD2<Float>(-1, 0), SIMD2<Float>(0, 1)),
                                   orientation)
        }

        var scale = SIMD2<Float>(1, 1)
        if frameWidth > 0, frameHeight > 0, targetWidth > 0, targetHeight > 0 {
            // 旋转 90/270 后，参与长宽比比较的是交换过的帧尺寸。
            let effectiveFrameWidth = rotation.swapsDimensions ? frameHeight : frameWidth
            let effectiveFrameHeight = rotation.swapsDimensions ? frameWidth : frameHeight
            let frameAspect = Double(effectiveFrameWidth) / Double(effectiveFrameHeight)
            let targetAspect = Double(targetWidth) / Double(targetHeight)
            let ratio = targetAspect / frameAspect

            switch fillMode {
            case .aspectFill:
                // 裁切：取样范围收窄（<1），未取到的部分即被裁掉。
                if ratio > 1 {
                    scale.y = Float(1 / ratio)
                } else if ratio < 1 {
                    scale.x = Float(ratio)
                }
            case .aspectFit:
                // 留黑：取样范围外扩（>1），越界处由 fragment 输出黑。
                if ratio > 1 {
                    scale.x = Float(ratio)
                } else if ratio < 1 {
                    scale.y = Float(1 / ratio)
                }
            }

            // 旋转 90/270 时取样坐标的两轴已被 orientation 交换，缩放也须随之交换，
            // 否则缩放会落在错误的轴上——表现为旋转后画面被拉长。
            if rotation.swapsDimensions {
                scale = SIMD2<Float>(scale.y, scale.x)
            }
        }

        return PreviewParameters(orientation: orientation, sampleScale: scale)
    }
}

/// 与 `Preview.metal` 的 `PreviewParameters` 逐字段对应。
struct PreviewParameters {
    var orientation: simd_float2x2
    var sampleScale: SIMD2<Float>
}
