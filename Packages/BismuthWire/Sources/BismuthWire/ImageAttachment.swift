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
    /// Text read from the image; nil until recognised, and when the read failed.
    public var recognizedText: String?
    /// True when reading the text failed, which is not the same as finding none. Encoded only when set.
    public var textUnreadable: Bool?
    /// What this image's message last carried to the model: true when the image itself went, false when only the text
    /// read from it did. nil until a send has decided (and in chats from before images). Stored with the block, so the
    /// thumbnail's `seen` / `text only` badge survives reopening the chat. Encoded only when set.
    public var sentAsImage: Bool?
    /// Set when this attachment is a video: `file` is then its first frame, and the clip holds the chosen moments.
    /// Encoded only when set, so older apps open the chat with a picture.
    public var clip: VideoClip?

    public init(id: UUID = UUID(), name: String, file: String, pixelWidth: Int, pixelHeight: Int, byteCount: Int,
                recognizedText: String? = nil, textUnreadable: Bool? = nil, sentAsImage: Bool? = nil, clip: VideoClip? = nil) {
        self.clip = clip
        self.textUnreadable = textUnreadable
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

/// One moment of a video: one or two frame files (names inside `Attachments/<chatID>/`), the second a moment after the first.
public struct VideoMoment: Codable, Sendable, Equatable {
    public var seconds: Double
    public var files: [String]
    /// True when a new scene begins just before this moment.
    public var startsScene: Bool

    public init(seconds: Double, files: [String], startsScene: Bool) {
        self.seconds = seconds
        self.files = files
        self.startsScene = startsScene
    }
}

/// The frames Bismuth kept of a video. The fields live in one shared, copy-on-write box, so a clip takes one pointer in the blocks
/// that hold it: a chat with no video pays nothing for the field when its blocks are copied.
public struct VideoClip: Codable, Sendable, Equatable {
    private final class Fields: @unchecked Sendable {
        var seconds: Double
        var start: Double
        var end: Double
        var sourcePath: String?
        var moments: [VideoMoment]
        var pixelWidth: Int?
        var pixelHeight: Int?

        init(seconds: Double, start: Double, end: Double, sourcePath: String?, moments: [VideoMoment], pixelWidth: Int?, pixelHeight: Int?) {
            self.seconds = seconds
            self.start = start
            self.end = end
            self.sourcePath = sourcePath
            self.moments = moments
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
        }

        func copy() -> Fields {
            Fields(seconds: seconds, start: start, end: end, sourcePath: sourcePath, moments: moments, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        }
    }

    private var fields: Fields

    private mutating func write<T>(_ change: (Fields) -> T) -> T {
        if !isKnownUniquelyReferenced(&fields) { fields = fields.copy() }
        return change(fields)
    }

    /// The whole length of the video.
    public var seconds: Double {
        get { fields.seconds }
        set { write { $0.seconds = newValue } }
    }
    /// The part shown, in seconds.
    public var start: Double {
        get { fields.start }
        set { write { $0.start = newValue } }
    }
    public var end: Double {
        get { fields.end }
        set { write { $0.end = newValue } }
    }
    /// Where the video was when it was added; stays in the local chat file and never goes to a phone.
    public var sourcePath: String? {
        get { fields.sourcePath }
        set { write { $0.sourcePath = newValue } }
    }
    public var moments: [VideoMoment] {
        get { fields.moments }
        set { write { $0.moments = newValue } }
    }
    /// The video's upright size in pixels; nil in clips from before this was kept. Encoded only when set.
    public var pixelWidth: Int? {
        get { fields.pixelWidth }
        set { write { $0.pixelWidth = newValue } }
    }
    public var pixelHeight: Int? {
        get { fields.pixelHeight }
        set { write { $0.pixelHeight = newValue } }
    }

    public init(seconds: Double, start: Double, end: Double, sourcePath: String? = nil, moments: [VideoMoment],
                pixelWidth: Int? = nil, pixelHeight: Int? = nil) {
        fields = Fields(seconds: seconds, start: start, end: end, sourcePath: sourcePath, moments: moments,
                        pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }

    private enum CodingKeys: String, CodingKey {
        case seconds, start, end, sourcePath, moments, pixelWidth, pixelHeight
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(seconds: try c.decode(Double.self, forKey: .seconds), start: try c.decode(Double.self, forKey: .start),
                  end: try c.decode(Double.self, forKey: .end), sourcePath: try c.decodeIfPresent(String.self, forKey: .sourcePath),
                  moments: try c.decode([VideoMoment].self, forKey: .moments),
                  pixelWidth: try c.decodeIfPresent(Int.self, forKey: .pixelWidth),
                  pixelHeight: try c.decodeIfPresent(Int.self, forKey: .pixelHeight))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(seconds, forKey: .seconds)
        try c.encode(start, forKey: .start)
        try c.encode(end, forKey: .end)
        try c.encodeIfPresent(sourcePath, forKey: .sourcePath)
        try c.encode(moments, forKey: .moments)
        try c.encodeIfPresent(pixelWidth, forKey: .pixelWidth)
        try c.encodeIfPresent(pixelHeight, forKey: .pixelHeight)
    }

    public static func == (l: VideoClip, r: VideoClip) -> Bool {
        l.fields === r.fields || (l.seconds == r.seconds && l.start == r.start && l.end == r.end && l.sourcePath == r.sourcePath
            && l.moments == r.moments && l.pixelWidth == r.pixelWidth && l.pixelHeight == r.pixelHeight)
    }

    /// Every frame file the clip keeps.
    public var frameFiles: [String] { moments.flatMap(\.files) }

    /// The clip without the user's own path, for anything that leaves this Mac.
    public var withoutSourcePath: VideoClip {
        var copy = self
        copy.sourcePath = nil
        return copy
    }
}

extension ImageAttachment {
    /// Keeps what a read of the text gave; nil means it failed.
    public mutating func keepText(_ text: String?) {
        recognizedText = text
        textUnreadable = text == nil ? true : nil
    }

    /// Every file this attachment keeps: its own and each frame of its clip.
    public var allFiles: [String] { [file] + (clip?.frameFiles ?? []).filter { $0 != file } }
}

extension StoredBlock {
    /// The block as it may leave this Mac: a video's source path is dropped.
    public var withoutLocalPaths: StoredBlock {
        switch self {
        case .user(let id, let text, let images) where images.contains(where: { $0.clip?.sourcePath != nil }):
            return .user(id: id, text: text, images: images.map { image in
                var copy = image
                copy.clip = image.clip?.withoutSourcePath
                return copy
            })
        case .tool(let id, var record) where record.clip?.sourcePath != nil:
            record.clip = record.clip?.withoutSourcePath
            return .tool(id: id, record: record)
        default:
            return self
        }
    }
}
