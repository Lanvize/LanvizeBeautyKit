import SwiftUI

/// 首页横向卡片的展示数据。
///
/// 曾有一个 `styleCase: RoomStyleBeautyCase?` 字段，已删。它是只写的——宿主填进来，
/// 全工程无人读取；宿主自己要用风格时走的是 `StylePresetItem.all.first { $0.id == item.id }`，
/// 由 `id` 反查，本就不需要卡片替它携带。
/// 而那个字段是 Kit 公开面上唯一暴露 gpupixel 类型的地方，删掉它，
/// `import gpupixel` 才能收成 `internal`。
public struct ContentItem: Identifiable {
    public let id: String
    public let imageName: String?
    public let imageURL: URL?
    public let title: String?

    public init(id: String = UUID().uuidString,
                imageName: String? = nil,
                imageURL: URL? = nil,
                title: String? = nil) {
        self.id = id
        self.imageName = imageName
        self.imageURL = imageURL
        self.title = title
    }
}
