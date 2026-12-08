import CoreVideo

/// 帧构造与纹理绑定的失败原因。每个 case 的 `description` 都指向具体的修复动作，
/// 因为这些失败在历史上都表现为「画面异常但无报错」。
public enum VideoFrameError: Error, CustomStringConvertible {
    /// 底层 `CVPixelBuffer` 没有 IOSurface 背书，无法零拷贝绑定为纹理。
    case notIOSurfaceBacked(pixelFormat: OSType)
    /// 像素格式不在支持列表内。
    case unsupportedPixelFormat(OSType)
    /// 池属性缺少 `kCVPixelBufferIOSurfacePropertiesKey`。
    case poolAttributesMissingIOSurface
    /// 池属性未声明 `kCVPixelBufferMetalCompatibilityKey: true`。
    case poolAttributesMetalIncompatible
    /// 池属性自相矛盾：声明了 IOSurface 但显式拒绝 Metal 兼容。
    case poolAttributesContradictory
    case planeIndexOutOfRange(requested: Int, planeCount: Int)
    case pixelBufferPoolCreationFailed(CVReturn)
    case metalTextureCacheCreationFailed(CVReturn)
    case metalTextureBindingFailed(status: CVReturn, planeIndex: Int)
    case metalDeviceUnavailable
    /// 分割 mask 的像素格式不是单通道。
    case unsupportedMaskFormat(OSType)

    public var description: String {
        switch self {
        case .notIOSurfaceBacked(let pixelFormat):
            return """
            VideoFrame 拒绝构造：CVPixelBuffer 无 IOSurface 背书（格式 \
            \(Self.fourCCDescription(pixelFormat))）。创建其池时须设置 \
            kCVPixelBufferIOSurfacePropertiesKey，否则无法零拷贝绑定为纹理。\
            不静默降级为 CPU 拷贝是有意为之。
            """
        case .unsupportedPixelFormat(let pixelFormat):
            return """
            VideoFrame 不支持像素格式 \(Self.fourCCDescription(pixelFormat))。\
            当前支持 32BGRA、420f、420v、I420。
            """
        case .poolAttributesMissingIOSurface:
            return """
            池属性缺少 kCVPixelBufferIOSurfacePropertiesKey。缺少它分配的是 malloc \
            内存，CVPixelBufferGetIOSurface() 将返回 NULL。
            """
        case .poolAttributesMetalIncompatible:
            return """
            池属性未声明 kCVPixelBufferMetalCompatibilityKey: true。CoreVideo 可能挑选 \
            Metal 无法使用的 stride 或对齐，表现为「当前分辨率碰巧可用、换分辨率或机型即失效」。
            """
        case .poolAttributesContradictory:
            return """
            池属性自相矛盾：声明了 kCVPixelBufferIOSurfacePropertiesKey 却把 \
            kCVPixelBufferMetalCompatibilityKey 设为 false。二者须一致为真。
            """
        case .planeIndexOutOfRange(let requested, let planeCount):
            return "平面索引越界：请求 \(requested)，该格式共 \(planeCount) 个平面。"
        case .pixelBufferPoolCreationFailed(let status):
            return "CVPixelBufferPoolCreate 失败，CVReturn = \(status)。"
        case .metalTextureCacheCreationFailed(let status):
            return "CVMetalTextureCacheCreate 失败，CVReturn = \(status)。"
        case .metalTextureBindingFailed(let status, let planeIndex):
            return """
            平面 \(planeIndex) 的 Metal 纹理绑定失败，CVReturn = \(status)。\
            常见原因是所属池未声明 Metal 兼容性。
            """
        case .metalDeviceUnavailable:
            return "无可用 MTLDevice。"
        case .unsupportedMaskFormat(let pixelFormat):
            return """
            分割 mask 须为单通道 kCVPixelFormatType_OneComponent8，收到 \
            \(Self.fourCCDescription(pixelFormat))。mask 以 .r8Unorm 直接参与合成 pass，\
            多通道缓冲无法按此绑定。
            """
        }
    }

    private static func fourCCDescription(_ value: OSType) -> String {
        let bytes = [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ]
        let printable = bytes.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
        guard printable, let text = String(bytes: bytes, encoding: .ascii) else {
            return "0x\(String(value, radix: 16))"
        }
        return "'\(text)'"
    }
}
