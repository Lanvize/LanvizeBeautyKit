<div align="center">

# LanvizeBeautyKit

**A self-contained, real-time beauty & makeup engine for iOS — camera capture, Metal rendering, editor UI and video export in one Swift Package.**

<br/>

[![Platform](https://img.shields.io/badge/platform-iOS%2015%2B-blue.svg)](https://developer.apple.com)
[![Swift](https://img.shields.io/badge/Swift-5.9-orange.svg)](https://swift.org)
[![SPM](https://img.shields.io/badge/Swift%20Package%20Manager-compatible-brightgreen.svg)](https://swift.org/package-manager)
[![License](https://img.shields.io/badge/license-Commercial-lightgrey.svg)](#license--授权)

**English** · [简体中文](#简体中文)

</div>

---

## Overview

**LanvizeBeautyKit** is an iOS SDK that ships a complete real-time beauty pipeline: camera capture, GPU-accelerated (Metal) rendering, a full editor UI, an in-call overlay panel, and photo/video export — all packaged as a single Swift Package. The host app never touches the low-level render engine; it only presents a `UIViewController` (or a SwiftUI view) and calls a bootstrap function.

It is powered by [`gpupixel`](https://github.com/) under the hood, but that dependency is **declared exactly once inside this package** (the "single-declaration" seam), so multiple host apps can share one engine instance without conflict.

## Features

| Capability | What it does |
|---|---|
| **Face beautify** | Whitening, smoothing, ruddy, face-slim, big-eye, narrow face, chin, mouth, teeth whitening, nose slim/length, eye distance |
| **Style presets** | Sweet, fair-skinned, temperament, flicker, pale, smoky-eyes |
| **Makeup** | Lipstick, blush, eyebrow, eyeliner, eyeshadow, eyelash |
| **Filters & Stickers** | Catalog-driven filters and AR stickers |
| **Effects** | Mirror, soul-out, shake, glitch, moiré, zoom, mosaic, sketch, oil-paint, split-screen, nostalgia, and more |
| **Color / quality** | Hue, tint, temperature, exposure, contrast, saturation, brightness, shadow, vignette |
| **Virtual background** | Blur or custom image background |
| **Capture & export** | Camera source, photo export (configurable resolution), video export (configurable quality) |
| **Two-tier authorization** | Module-level + item-level licensing, evaluated live against the engine |

## Requirements

- iOS **15.0+**
- Swift **5.9+** / Xcode 15+
- A valid **license key** and **appID** (see [Authorization](#authorization))

## Installation

Add the package in **Xcode → File → Add Package Dependencies…**, or declare it in your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/<your-org>/LanvizeBeautyKit.git", from: "1.0.0")
]
```

Then add the product to your target:

```swift
.target(
    name: "YourApp",
    dependencies: [
        .product(name: "LanvizeBeautyKit", package: "LanvizeBeautyKit")
    ]
)
```

> **Note:** This package also links `gpupixel`, `Kingfisher`, `TZImagePickerController`, and `SVProgressHUD`. `gpupixel` is declared **only** inside this package — do **not** declare it again in your host app. If your app already uses `SVProgressHUD` via CocoaPods, remove that Pod to avoid a duplicate Objective-C symbol clash.

## Quick Start

### 1. Bootstrap (once, at launch)

```swift
import LanvizeBeautyKit

Task {
    let ok = await LanvizeBeauty.bootstrap(
        licenseKey: "YOUR_LICENSE_KEY",
        appID: "YOUR_APP_ID"
    )
    print("LanvizeBeauty ready: \(ok)")
}
```

### 2. Present the full camera editor

```swift
let editor = LanvizeBeautyEditor.makeCameraEditor {
    // called when the user taps back
    self.dismiss(animated: true)
}
present(editor, animated: true)
```

### 3. Overlay panel for calls / live streaming

```swift
let overlay = LanvizeBeautyOverlay.present(
    in: containerView,     // any UIView above your video preview
    context: .call,        // hides capture/export buttons
    previewBridge: nil
)
overlay.controller.onMessage = { message in
    // show your own toast for locked / unauthorized items
}
```

### SwiftUI

`EditorScreen` conforms to `UIViewControllerRepresentable`, so you can drop the editor straight into a SwiftUI hierarchy.

## Architecture

```
Host App ──import──▶ Public API ──▶ Internal UI / State / Auth / Render ──▶ gpupixel (single declaration)
```

- **`LanvizeBeauty`** — bootstrap, readiness gate, debug logging.
- **`LanvizeBeautyEditor`** — the full, self-contained camera editor.
- **`LanvizeBeautyOverlay`** / **`LanvizeBeautyPanelController`** — "selector-first" overlay for AV/call contexts.
- **`BeautyPreviewBridge`** — seam that decouples the beauty module from any specific camera/AV pipeline (virtual-background dual-path).

## Authorization

`LanvizeBeauty.bootstrap(licenseKey:appID:)` authenticates the engine. Both a license key and an appID are required. Authorization is evaluated at two tiers (module and item) and re-checked live, so entitlement changes reflect in the UI without a restart. Enable verbose auth logs with:

```swift
LanvizeBeauty.setAuthDebugLog(true)
```

## License / 授权

Commercial SDK. Usage requires a valid license issued by the Lanvize team. See `LICENSE` or contact the maintainers.

<br/>

---

<div align="center">

## 简体中文

**面向 iOS 的一体化实时美颜与美妆引擎 —— 相机采集、Metal 渲染、编辑器 UI 与视频导出，尽在一个 Swift Package。**

[English](#lanvizebeautykit) · **简体中文**

</div>

## 概述

**LanvizeBeautyKit** 是一个 iOS SDK，将完整的实时美颜链路封装为单个 Swift Package：相机采集、GPU（Metal）渲染、完整编辑器 UI、通话内浮层面板，以及拍照 / 视频导出。宿主 App 无需触碰底层渲染引擎，只需 present 一个 `UIViewController`（或 SwiftUI 视图）并调用一次引导方法。

底层由 [`gpupixel`](https://github.com/) 驱动，但该依赖在**整个依赖图中仅由本包声明一次**（「单点声明」接缝），因此多个宿主 App 可共享同一引擎实例而不冲突。

## 功能特性

| 能力 | 说明 |
|---|---|
| **美颜** | 美白、磨皮、红润、瘦脸、大眼、窄脸、下巴、嘴型、白牙、瘦鼻、长鼻、眼距 |
| **风格妆** | 甜美、白皙、气质、微闪、淡颜、烟熏 |
| **美妆** | 口红、腮红、眉毛、眼线、眼影、睫毛 |
| **滤镜 & 贴纸** | 基于素材目录的滤镜与 AR 贴纸 |
| **特效** | 镜像、灵魂出窍、抖动、闪白、毛刺、水波纹、缩放、马赛克、素描、油画、浮雕描边、分屏、怀旧等 |
| **画质调整** | 色相、色调、色温、曝光、对比度、饱和度、亮度、阴影、暗角 |
| **虚拟背景** | 背景模糊或自定义图片背景 |
| **采集与导出** | 相机源、拍照导出（分辨率可配）、视频导出（质量可配） |
| **两级鉴权** | 模块级 + 功能项级授权，实时对引擎在线复核 |

## 环境要求

- iOS **15.0+**
- Swift **5.9+** / Xcode 15+
- 有效的 **License Key** 与 **appID**（见 [授权](#授权)）

## 安装

在 **Xcode → File → Add Package Dependencies…** 中添加，或在 `Package.swift` 中声明：

```swift
dependencies: [
    .package(url: "https://github.com/<your-org>/LanvizeBeautyKit.git", from: "1.0.0")
]
```

随后将产物加入你的 target：

```swift
.target(
    name: "YourApp",
    dependencies: [
        .product(name: "LanvizeBeautyKit", package: "LanvizeBeautyKit")
    ]
)
```

> **注意：** 本包还会链接 `gpupixel`、`Kingfisher`、`TZImagePickerController`、`SVProgressHUD`。其中 `gpupixel` **只在本包内声明**——请勿在宿主 App 中重复声明。若你的 App 已通过 CocoaPods 引入 `SVProgressHUD`，请移除该 Pod，以避免同名 Objective-C 类重复链接。

## 快速开始

### 1. 引导（启动时执行一次）

```swift
import LanvizeBeautyKit

Task {
    let ok = await LanvizeBeauty.bootstrap(
        licenseKey: "你的_LICENSE_KEY",
        appID: "你的_APP_ID"
    )
    print("LanvizeBeauty 就绪: \(ok)")
}
```

### 2. 呈现完整相机编辑器

```swift
let editor = LanvizeBeautyEditor.makeCameraEditor {
    // 用户点击返回时回调
    self.dismiss(animated: true)
}
present(editor, animated: true)
```

### 3. 通话 / 直播场景浮层面板

```swift
let overlay = LanvizeBeautyOverlay.present(
    in: containerView,     // 视频预览之上的任意 UIView
    context: .call,        // 隐藏拍照 / 导出按钮
    previewBridge: nil
)
overlay.controller.onMessage = { message in
    // 对未授权 / 锁定项，展示你自己的 toast
}
```

### SwiftUI

`EditorScreen` 遵循 `UIViewControllerRepresentable`，可直接嵌入 SwiftUI 视图层级。

## 架构

```
宿主 App ──import──▶ Public API ──▶ 内部 UI / 状态 / 鉴权 / 渲染 ──▶ gpupixel（单点声明）
```

- **`LanvizeBeauty`** —— 引导、就绪门控、调试日志。
- **`LanvizeBeautyEditor`** —— 完整、自包含的相机编辑器。
- **`LanvizeBeautyOverlay`** / **`LanvizeBeautyPanelController`** —— 面向通话 / AV 场景的「选择器优先」浮层。
- **`BeautyPreviewBridge`** —— 将美颜模块与具体相机 / AV 管线解耦的接缝（虚拟背景双路径）。

## 授权

`LanvizeBeauty.bootstrap(licenseKey:appID:)` 完成引擎鉴权，License Key 与 appID 二者必填。鉴权分为模块级与功能项级两层，并在线实时复核，因此权益变化无需重启即可反映到 UI。开启鉴权调试日志：

```swift
LanvizeBeauty.setAuthDebugLog(true)
```

## License / 授权

商用 SDK。使用需持有 Lanvize 团队签发的有效授权。详见 `LICENSE` 或联系维护者。
