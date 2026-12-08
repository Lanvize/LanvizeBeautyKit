import CoreVideo

/// 帧池属性的唯一构造与校验入口。
///
/// CoreVideo 不提供「这个 buffer 的池当初是否声明了 Metal 兼容性」的查询接口，
/// 所以这条约束只能在池创建处把住。`make` 生成规范属性，`validate` 拦截外部传入的属性。
public enum PixelBufferPoolAttributes {

    /// 生成零拷贝所需的规范池属性。
    public static func make(format: VideoPixelFormat,
                            width: Int,
                            height: Int) -> [String: Any] {
        [
            kCVPixelBufferPixelFormatTypeKey as String: format.cvPixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
    }

    /// 校验属性字典是否同时满足 IOSurface 背书与 Metal 兼容性。
    public static func validate(_ attributes: [String: Any]) throws {
        let hasIOSurface = attributes[kCVPixelBufferIOSurfacePropertiesKey as String] != nil
        let metalValue = attributes[kCVPixelBufferMetalCompatibilityKey as String] as? Bool

        guard hasIOSurface else {
            throw VideoFrameError.poolAttributesMissingIOSurface
        }
        switch metalValue {
        case .some(true):
            return
        case .some(false):
            throw VideoFrameError.poolAttributesContradictory
        case nil:
            throw VideoFrameError.poolAttributesMetalIncompatible
        }
    }

    /// 创建经校验的帧池。
    public static func makePool(format: VideoPixelFormat,
                                width: Int,
                                height: Int,
                                minimumBufferCount: Int) throws -> CVPixelBufferPool {
        let pixelBufferAttributes = make(format: format, width: width, height: height)
        try validate(pixelBufferAttributes)

        let poolAttributes: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: minimumBufferCount
        ]

        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                            poolAttributes as CFDictionary,
                                            pixelBufferAttributes as CFDictionary,
                                            &pool)
        guard status == kCVReturnSuccess, let pool else {
            throw VideoFrameError.pixelBufferPoolCreationFailed(status)
        }
        return pool
    }
}
