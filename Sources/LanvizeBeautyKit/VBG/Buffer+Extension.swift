//
//  Buffer+Extension.swift
//  LanjingBeautyFliter
//
//  Created by snqu-587 on 2026/6/10.
//

import Foundation
import CoreVideo

extension CVPixelBuffer {
  func logBufferFormat() {
      let format = CVPixelBufferGetPixelFormatType(self)
      
      switch format {
      case kCVPixelFormatType_32BGRA:
          print("格式：BGRA 32位单平面")
      case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
          print("格式：420f 双平面YUV 全范围0-255")
      case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
          print("格式：420v 双平面YUV 视频窄范围16-235")
      case kCVPixelFormatType_OneComponent8:
          print("格式：L8 8位灰度单通道")
      case kCVPixelFormatType_32RGBA:
          print("格式：RGBA 32位")
      default:
          let fourCC = format.fourCCString()
          print("未知像素格式，FourCC：\(fourCC)，OSType值：\(format)")
      }
  }

}

// 配套OSType转字符串扩展
extension OSType {
    func fourCCString() -> String {
        let chars = [
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ]
        return String(bytes: chars, encoding: .ascii) ?? "????"
    }
}
