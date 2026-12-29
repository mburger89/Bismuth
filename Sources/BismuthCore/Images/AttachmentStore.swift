import CryptoKit
import Foundation

/// Keeps attachment files in `<root>/<chatID>/`. `root` is the `Attachments` directory.
public struct AttachmentStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    private func directory(chatID: UUID) -> URL {
        root.appendingPathComponent(chatID.uuidString, isDirectory: true)
    }

    /// Writes `data` as `<uuid>.<ext>` in the chat's folder, creating it, and returns the file name.
    public func save(_ data: Data, ext: String, chatID: UUID) throws -> String {
        let dir = directory(chatID: chatID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = "\(UUID().uuidString).\(ext)"
        try data.write(to: dir.appendingPathComponent(file), options: .atomic)
        return file
    }

    public func url(chatID: UUID, file: String) -> URL {
        directory(chatID: chatID).appendingPathComponent(file)
    }

    /// How many original images the chat's folder holds (scaled model copies are not counted).
    public func imageCount(chatID: UUID) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory(chatID: chatID).path)) ?? []
        return names.filter { !$0.contains(".model") && !$0.hasPrefix(Self.answerPrefix) && !$0.hasPrefix(Self.framePrefix) }.count
    }

    // MARK: Video frames

    static let framePrefix = "frame-"

    /// Writes one frame of a video as `frame-<uuid>.jpg` in the chat's folder and returns the file name. Frames are
    /// attachment files like any other: they go with their attachment and with the chat.
    public func saveFrame(_ jpeg: Data, chatID: UUID) throws -> String {
        let dir = directory(chatID: chatID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = "\(Self.framePrefix)\(UUID().uuidString).jpg"
        try jpeg.write(to: dir.appendingPathComponent(file), options: .atomic)
        return file
    }

    /// Removes an attachment's files: its own, every frame of its clip, and the scaled copies of each. Missing files are fine.
    public func delete(_ attachment: ImageAttachment, chatID: UUID) {
        delete(files: attachment.allFiles, chatID: chatID)
    }

    /// Removes the named files and the scaled copies of each. Missing files are fine.
    public func delete(files: some Sequence<String>, chatID: UUID) {
        let fm = FileManager.default
        let dir = directory(chatID: chatID)
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        for file in files {
            try? fm.removeItem(at: dir.appendingPathComponent(file))
            for copy in names where copy.hasPrefix(file + ".model") {
                try? fm.removeItem(at: dir.appendingPathComponent(copy))
            }
        }
    }

    /// Moves the named files, and the scaled copies of each, into another chat's folder.
    public func move(_ files: some Sequence<String>, from old: UUID, to new: UUID) throws {
        let fm = FileManager.default
        let source = directory(chatID: old), target = directory(chatID: new)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let names = (try? fm.contentsOfDirectory(atPath: source.path)) ?? []
        // A clip's first frame is also its attachment's file, so a name may come twice.
        for file in Set(files) {
            try fm.moveItem(at: source.appendingPathComponent(file), to: target.appendingPathComponent(file))
            for copy in names where copy.hasPrefix(file + ".model") {
                try? fm.moveItem(at: source.appendingPathComponent(copy), to: target.appendingPathComponent(copy))
            }
        }
    }

    /// The chats that have a folder here.
    public func chatIDs() -> [UUID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap { UUID(uuidString: $0) }
    }

    /// When the chat's folder was last changed; nil when it has none.
    public func modificationDate(chatID: UUID) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: directory(chatID: chatID).path))?[.modificationDate] as? Date
    }

    /// Removes the chat's folder. A missing folder is not an error.
    public func deleteAll(chatID: UUID) throws {
        let dir = directory(chatID: chatID)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        try FileManager.default.removeItem(at: dir)
    }

    // MARK: Pictures from answers

    static let answerPrefix = "answer-"
    private static let answerTypes = ["png": "image/png", "jpg": "image/jpeg", "gif": "image/gif", "webp": "image/webp",
                                      "heic": "image/heic"]

    private func answerStem(_ key: String) -> String {
        Self.answerPrefix + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32)
    }

    /// Writes a loaded answer picture as `answer-<hash of key>.<ext>` in the chat's folder.
    public func saveAnswerImage(_ data: Data, key: String, ext: String, chatID: UUID) throws -> URL {
        let dir = directory(chatID: chatID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(answerStem(key)).\(ext)")
        try data.write(to: url, options: .atomic)
        return url
    }

    /// The saved copy of an answer picture for `key`, if the chat has one.
    public func answerImage(key: String, chatID: UUID) -> (file: URL, mime: String)? {
        let stem = answerStem(key)
        for (ext, mime) in Self.answerTypes {
            let url = directory(chatID: chatID).appendingPathComponent("\(stem).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) { return (url, mime) }
        }
        return nil
    }
}
