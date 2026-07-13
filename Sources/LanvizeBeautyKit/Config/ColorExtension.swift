//
//  ColorExtension.swift
//  LanjingBeautyFliter
//
//  Created by snqu-587 on 2026/6/9.
//

import Foundation
import SwiftUI

extension Color {
    static func random() -> Color {
        Color(
            red: Double.random(in: 0...1),
            green: Double.random(in: 0...1),
            blue: Double.random(in: 0...1)
        )
    }
}
