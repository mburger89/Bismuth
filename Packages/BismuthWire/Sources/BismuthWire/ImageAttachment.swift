import Foundation

/// An image the user attached to a message. The pixels live in `Attachments/<chatID>/<file>`.
public struct ImageAttachment: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// Shown to the user and the model.
    public var name: String
    /// File name inside `Attachments/<chatID>/`.
    public var file: String
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var byteCount: Int
    /// Text read from the image; nil until recognised.
    public var recognizedText: String?
    /// What this image's message last carried to the model: true when the image itself went, false when only the text
    /// read from it did. nil until a send has decided (and in chats from before images). Stored with the block, so the
    /// thumbnail's `seen` / `text only` badge survives reopening the chat. Encoded only when set.
    public var sentAsImage: Bool?

    public init(id: UUID = UUID(), name: String, file: String, pixelWidth: Int, pixelHeight: Int, byteCount: Int,
                recognizedText: String? = nil, sentAsImage: Bool? = nil) {
        self.id = id
        self.name = name
        self.file = file
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.byteCount = byteCount
        self.recognizedText = recognizedText
        self.sentAsImage = sentAsImage
    }
}
