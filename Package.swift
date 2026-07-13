// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "LanvizeBeautyKit",
  defaultLocalization: "zh-Hans",
  platforms: [
    .iOS(.v15)
  ],
  products: [
    .library(
      name: "LanvizeBeautyKit",
      targets: ["LanvizeBeautyKit"]
    ),
  ],
  dependencies: [
    .package(url: "https://github.com/quickvo/gpupixel-iOS.git", exact: "1.2.2"),
    .package(url: "https://github.com/onevcat/Kingfisher.git", "7.0.0"..<"9.0.0"),
    .package(url: "https://github.com/quickvo/ImagePicker-IOS.git", from: "1.0.0"),
    .package(url: "https://github.com/SVProgressHUD/SVProgressHUD.git", exact: "2.3.1"),
  ],
  targets: [
    .target(
      name: "LanvizeBeautyKit",
      dependencies: [
        .product(name: "gpupixel", package: "gpupixel-iOS"),
        "Kingfisher",
        .product(name: "TZImagePickerController", package: "ImagePicker-IOS"),
        .product(name: "SVProgressHUD", package: "SVProgressHUD"),
      ],
      resources: [
        .process("Resources")
      ]
    ),
  ],
  swiftLanguageVersions: [.v5]
)
