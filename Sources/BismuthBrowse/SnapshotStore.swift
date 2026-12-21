import Foundation

/// The page snapshots kept on disk, one folder per chat (`<root>/<chatID>/`). A chat's folder is kept at or under 50 MB
/// by removing the oldest files first. Saving is plain file work, so call it off the main actor.
public struct SnapshotStore: Sendable {
    /// The most a chat's folder may hold.
    public static let capBytes = 50 * 1024 * 1024

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Writes `jpeg` as `<blockID>.<fileExtension>` (`jpg` unless told otherwise) in the chat's folder (made on first save) and returns the file name. Block IDs
    /// are unique, so file names are too. Afterwards the oldest files, by modification date, go until the folder fits; the file just saved always stays.
    public func save(_ jpeg: Data, chatID: UUID, blockID: String, fileExtension: String = "jpg") throws -> String {
        let folder = folder(chatID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = Self.fileName(blockID, fileExtension)
        try jpeg.write(to: folder.appendingPathComponent(name), options: .atomic)
        trim(folder, keeping: name)
        return name
    }

    /// Where a saved file lives. Only the last path component of `file` counts.
    public func url(chatID: UUID, file: String) -> URL {
        folder(chatID).appendingPathComponent((file as NSString).lastPathComponent)
    }

    /// Removes the named files and the scaled copies made next to them (`<file>.model*`). Missing files are fine.
    public func delete(files: some Sequence<String>, chatID: UUID) {
        let fm = FileManager.default
        let folder = folder(chatID)
        let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        for file in files {
            let name = (file as NSString).lastPathComponent
            try? fm.removeItem(at: folder.appendingPathComponent(name))
            for copy in names where copy.hasPrefix(name + ".model") { try? fm.removeItem(at: folder.appendingPathComponent(copy)) }
        }
    }

    /// Removes the chat's whole folder.
    public func deleteAll(chatID: UUID) {
        try? FileManager.default.removeItem(at: folder(chatID))
    }

    private func folder(_ chatID: UUID) -> URL {
        root.appendingPathComponent(chatID.uuidString, isDirectory: true)
    }

    private static func fileName(_ blockID: String, _ ext: String) -> String {
        let safe = blockID.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }
        return String(safe).isEmpty ? "snapshot.\(ext)" : String(safe) + ".\(ext)"
    }

    private func trim(_ folder: URL, keeping kept: String) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return }
        var files = urls.map { url -> (url: URL, date: Date, size: Int) in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return (url, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0)
        }
        files.sort { ($0.date, $0.url.lastPathComponent) < ($1.date, $1.url.lastPathComponent) }
        var total = files.reduce(0) { $0 + $1.size }
        for file in files where total > Self.capBytes && file.url.lastPathComponent != kept {
            try? FileManager.default.removeItem(at: file.url)
            total -= file.size
        }
    }
}
