import CoreVideo
import Metal

/// 承载 `CVMetalTexture` 的生命周期锚点。
///
/// `CVMetalTexture` 才是持有 IOSurface 引用的那一层；它一旦释放，纹理与像素缓冲之间的
/// 关联即失去保证。所以它必须与派生出的 `MTLTexture` 一起持有，不允许只留后者。
final class MetalPlaneBinding {
    let cvTexture: CVMetalTexture
    let texture: MTLTexture
    let planeIndex: Int

    init?(cvTexture: CVMetalTexture, planeIndex: Int) {
        guard let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        self.cvTexture = cvTexture
        self.texture = texture
        self.planeIndex = planeIndex
    }
}

/// 一个平面的纹理视图。
///
/// 本类型强引用底层 `CVMetalTexture`，因此只要 `PlaneTexture` 存活，纹理到 IOSurface 的
/// 绑定就成立——即便产出它的 `VideoFrame` 已经释放。这消除了「帧没了纹理还在用」这一类问题。
///
/// 它不解决另一个问题：帧归还池后像素可能被下一帧覆写，此时纹理依然有效但内容已变（撕裂）。
/// 那属于租约与池深的职责，由调度层保证。
public struct PlaneTexture {
    private let binding: MetalPlaneBinding

    public var texture: MTLTexture { binding.texture }
    public var planeIndex: Int { binding.planeIndex }
    public var width: Int { binding.texture.width }
    public var height: Int { binding.texture.height }
    public var pixelFormat: MTLPixelFormat { binding.texture.pixelFormat }

    init(binding: MetalPlaneBinding) {
        self.binding = binding
    }
}

/// `CVMetalTextureCache` 的持有者，负责把 IOSurface 背书的像素缓冲绑定为 Metal 纹理。
///
/// ## 为什么加锁
///
/// `CVMetalTextureCache` 的线程安全性没有文档保证，而本类天然会被并发进入：
/// 人像分割在自己的队列上绑 mask（`bindMask`），处理链同时在处理队列上绑帧
/// （`bind`），两者共用同一个 `GPUContext`、因而共用同一个缓存。
///
/// 锁是无竞争路径上的几十纳秒，换掉的是一类只在真机上偶发、且症状为纹理内容错乱
/// 或缓存内部结构损坏的故障——那种问题无法在单测里复现，也无法从崩溃栈回推成因。
final class MetalTextureBinder {
    private let cache: CVMetalTextureCache
    private let lock = createLock()
    let device: MTLDevice

    init(device: MTLDevice) throws {
        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else {
            throw VideoFrameError.metalTextureCacheCreationFailed(status)
        }
        self.cache = cache
        self.device = device
    }

    /// 把指定平面绑定为纹理。不发生像素拷贝：纹理与像素缓冲共享同一块 IOSurface 内存。
    func bind(pixelBuffer: CVPixelBuffer,
              format: VideoPixelFormat,
              planeIndex: Int) throws -> MetalPlaneBinding {
        let planes = format.planes
        guard planes.indices.contains(planeIndex) else {
            throw VideoFrameError.planeIndexOutOfRange(requested: planeIndex,
                                                       planeCount: planes.count)
        }
        let descriptor = planes[planeIndex]

        // 平面尺寸取自缓冲自身而非按除数推算：CoreVideo 对奇数尺寸的取整规则
        // 未必与整除一致，按推算值绑定会在边缘产生偏移。
        let width: Int
        let height: Int
        if format.isPlanar {
            width = CVPixelBufferGetWidthOfPlane(pixelBuffer, planeIndex)
            height = CVPixelBufferGetHeightOfPlane(pixelBuffer, planeIndex)
        } else {
            width = CVPixelBufferGetWidth(pixelBuffer)
            height = CVPixelBufferGetHeight(pixelBuffer)
        }

        var cvTexture: CVMetalTexture?
        let status = lock.sync {
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                cache,
                pixelBuffer,
                nil,
                descriptor.metalPixelFormat,
                width,
                height,
                planeIndex,
                &cvTexture
            )
        }
        guard status == kCVReturnSuccess,
              let cvTexture,
              let binding = MetalPlaneBinding(cvTexture: cvTexture, planeIndex: planeIndex)
        else {
            throw VideoFrameError.metalTextureBindingFailed(status: status,
                                                            planeIndex: planeIndex)
        }
        return binding
    }

    /// 把单通道缓冲绑成 `.r8Unorm` 纹理。
    ///
    /// 分割 mask（Vision 产出 `kCVPixelFormatType_OneComponent8`）走这条独立路径，
    /// 不复用 `bind(pixelBuffer:format:planeIndex:)`：那需要先给 `VideoPixelFormat`
    /// 添一个单通道成员，而 `colorRange`、`planes`、`bytesPerFrame` 对 mask 都无意义，
    /// 加进去只会让那个枚举出现一批「不适用」的分支。
    func bindMask(pixelBuffer: CVPixelBuffer) throws -> MetalPlaneBinding {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard format == kCVPixelFormatType_OneComponent8 else {
            throw VideoFrameError.unsupportedMaskFormat(format)
        }

        var cvTexture: CVMetalTexture?
        let status = lock.sync {
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                cache,
                pixelBuffer,
                nil,
                .r8Unorm,
                CVPixelBufferGetWidth(pixelBuffer),
                CVPixelBufferGetHeight(pixelBuffer),
                0,
                &cvTexture
            )
        }
        guard status == kCVReturnSuccess,
              let cvTexture,
              let binding = MetalPlaneBinding(cvTexture: cvTexture, planeIndex: 0)
        else {
            throw VideoFrameError.metalTextureBindingFailed(status: status, planeIndex: 0)
        }
        return binding
    }

    /// 释放缓存中已无外部引用的纹理。须在帧归还池的路径上调用，
    /// 否则缓存会一直扣着 IOSurface，池被迫不断新分配，内存持续上涨。
    func flush() {
        lock.sync { CVMetalTextureCacheFlush(cache, 0) }
    }
}
