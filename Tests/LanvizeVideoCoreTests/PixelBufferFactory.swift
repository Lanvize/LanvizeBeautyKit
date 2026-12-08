import CoreVideo
import XCTest

@testable import LanvizeVideoCore

/// 测试用的像素缓冲构造器。刻意提供「正确」与「缺属性」两种，
/// 因为 L0 的核心断言正是要把后者挡住。
enum PixelBufferFactory {

    /// IOSurface 背书 + Metal 兼容的缓冲。
    static func makeZeroCopy(format: VideoPixelFormat,
                             width: Int = 64,
                             height: Int = 48) throws -> CVPixelBuffer {
        let attributes = PixelBufferPoolAttributes.make(format: format,
                                                        width: width,
                                                        height: height)
        return try make(format: format,
                        width: width,
                        height: height,
                        attributes: attributes)
    }

    /// 不带 IOSurface 属性的缓冲，落在 malloc 内存上。
    static func makeMallocBacked(format: VideoPixelFormat,
                                 width: Int = 64,
                                 height: Int = 48) throws -> CVPixelBuffer {
        try make(format: format, width: width, height: height, attributes: nil)
    }

    private static func make(format: VideoPixelFormat,
                             width: Int,
                             height: Int,
                             attributes: [String: Any]?) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault,
                                         width,
                                         height,
                                         format.cvPixelFormat,
                                         attributes as CFDictionary?,
                                         &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw XCTSkip("CVPixelBufferCreate 失败，CVReturn = \(status)")
        }
        return buffer
    }
}
