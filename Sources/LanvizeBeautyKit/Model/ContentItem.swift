import SwiftUI

public struct ContentItem: Identifiable {
    public let id: String
    public let imageName: String?
    public let imageURL: URL?
    public let title: String?
    public let styleCase: RoomStyleBeautyCase?

    public init(id: String = UUID().uuidString, imageName: String? = nil, imageURL: URL? = nil, title: String? = nil, styleCase: RoomStyleBeautyCase? = nil) {
        self.id = id
        self.imageName = imageName
        self.imageURL = imageURL
        self.title = title
        self.styleCase = styleCase
    }
}
