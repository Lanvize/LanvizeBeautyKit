import CoreVideo
import Metal
import XCTest

@testable import LanvizeVideoCore

/// 直接读写像素缓冲，用于端到端断言「GPU 真的搬了像素，且搬对了」。
///
/// 读写一律按紧凑打包比较：stride 通常大于 width×bpp，把行尾填充算进去会得到
/// 与内容无关的假失败。
enum PixelBufferInspector {

    static func fillWithPattern(_ buffer: CVPixelBuffer, seed: UInt8) {
        forEachPlane(buffer, readOnly: false) { base, bytesPerRow, rowBytes, height, plane in
            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow)
                for x in 0..<rowBytes {
                    let value = (x &* 31 &+ y &* 17 &+ Int(seed) &+ plane &* 7) & 0xFF
                    row.storeBytes(of: UInt8(value), toByteOffset: x, as: UInt8.self)
                }
            }
        }
    }

    static func fill(_ buffer: CVPixelBuffer, withByte byte: UInt8) {
        forEachPlane(buffer, readOnly: false) { base, bytesPerRow, rowBytes, height, _ in
            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow)
                for x in 0..<rowBytes {
                    row.storeBytes(of: byte, toByteOffset: x, as: UInt8.self)
                }
            }
        }
    }

    /// 用单一颜色填满 BGRA 缓冲。内存里的字节序是 B、G、R、A。
    static func fillSolidBGRA(_ buffer: CVPixelBuffer,
                              red: UInt8,
                              green: UInt8,
                              blue: UInt8,
                              alpha: UInt8 = 255) {
        forEachPlane(buffer, readOnly: false) { base, bytesPerRow, rowBytes, height, _ in
            let components: [UInt8] = [blue, green, red, alpha]
            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow)
                for x in 0..<rowBytes {
                    row.storeBytes(of: components[x % 4], toByteOffset: x, as: UInt8.self)
                }
            }
        }
    }

    /// 用重复的字节模式填满指定平面。
    ///
    /// `bytes` 按平面内的分量循环：Y 平面传 `[y]`，NV12 的 UV 平面传 `[cb, cr]`。
    static func fillPlane(_ buffer: CVPixelBuffer, plane wanted: Int, withBytes bytes: [UInt8]) {
        precondition(!bytes.isEmpty)
        forEachPlane(buffer, readOnly: false) { base, bytesPerRow, rowBytes, height, plane in
            guard plane == wanted else { return }
            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow)
                for x in 0..<rowBytes {
                    row.storeBytes(of: bytes[x % bytes.count], toByteOffset: x, as: UInt8.self)
                }
            }
        }
    }

    /// 取某个平面的紧凑字节序列。
    static func planeBytes(_ buffer: CVPixelBuffer, plane wanted: Int) -> [UInt8] {
        var result: [UInt8] = []
        forEachPlane(buffer, readOnly: true) { base, bytesPerRow, rowBytes, height, plane in
            guard plane == wanted else { return }
            result.reserveCapacity(rowBytes * height)
            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow)
                for x in 0..<rowBytes {
                    result.append(row.load(fromByteOffset: x, as: UInt8.self))
                }
            }
        }
        return result
    }

    // MARK: -

    private static func forEachPlane(
        _ buffer: CVPixelBuffer,
        readOnly: Bool,
        body: (_ base: UnsafeMutableRawPointer,
               _ bytesPerRow: Int,
               _ rowBytes: Int,
               _ height: Int,
               _ plane: Int) -> Void
    ) {
        let flags: CVPixelBufferLockFlags = readOnly ? .readOnly : []
        guard CVPixelBufferLockBaseAddress(buffer, flags) == kCVReturnSuccess else {
            return XCTFail("CVPixelBufferLockBaseAddress 失败")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, flags) }

        guard let format = VideoPixelFormat(
            cvPixelFormat: CVPixelBufferGetPixelFormatType(buffer)
        ) else {
            return XCTFail("未知像素格式")
        }

        if CVPixelBufferIsPlanar(buffer) {
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else {
                    return XCTFail("平面 \(plane) 无基址")
                }
                let width = CVPixelBufferGetWidthOfPlane(buffer, plane)
                let bpp = bytesPerPixel(format.planes[plane].metalPixelFormat)
                body(base,
                     CVPixelBufferGetBytesPerRowOfPlane(buffer, plane),
                     width * bpp,
                     CVPixelBufferGetHeightOfPlane(buffer, plane),
                     plane)
            }
        } else {
            guard let base = CVPixelBufferGetBaseAddress(buffer) else {
                return XCTFail("缓冲无基址")
            }
            let bpp = bytesPerPixel(format.planes[0].metalPixelFormat)
            body(base,
                 CVPixelBufferGetBytesPerRow(buffer),
                 CVPixelBufferGetWidth(buffer) * bpp,
                 CVPixelBufferGetHeight(buffer),
                 0)
        }
    }

    private static func bytesPerPixel(_ format: MTLPixelFormat) -> Int {
        switch format {
        case .r8Unorm: return 1
        case .rg8Unorm: return 2
        case .bgra8Unorm: return 4
        default:
            XCTFail("未覆盖的平面格式 \(format)")
            return 1
        }
    }
}

extension PixelBufferFactory {
    /// 从池里取一个缓冲。
    static func dequeue(from pool: CVPixelBufferPool) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw XCTSkip("从池取缓冲失败，CVReturn = \(status)")
        }
        return buffer
    }
}
