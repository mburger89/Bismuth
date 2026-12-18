import Foundation

/// Why a place the user picked can't be added; `message` is one sentence for the user.
public struct ModelLocationProblem: Error, Sendable, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

/// The places the user added by hand, saved in `model-locations.json`. A file that can't be read (damaged, or written by a
/// newer build) is set aside and never overwritten; when it can't be set aside either, writes are refused.
public actor ModelLocationStore {
    public enum StoreError: Error, LocalizedError {
        case unsafeToWrite
        public var errorDescription: String? { "the saved list could not be read, so it is kept as it is" }
    }

    private struct FileContents: Codable { var locations: [ModelLocation] }

    private let file: URL
    private var locations: [ModelLocation] = []
    private var loaded = false
    /// Set when the existing file could not be read or set aside: writing would destroy it.
    private var writeBlocked = false

    public init(file: URL) { self.file = file }

    /// The saved places (read once, on the first call). Empty when there is no file or it was set aside.
    public func load() -> [ModelLocation] {
        if loaded { return locations }
        loaded = true
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        guard let data = try? Data(contentsOf: file) else {
            BismuthLog.logger(.storage).error("model locations file exists but could not be read; writes disabled")
            writeBlocked = true
            return []
        }
        if let decoded = Self.decode(data) {
            locations = decoded
        } else if !Self.setAside(file) {
            writeBlocked = true
        }
        return locations
    }

    /// Strict: anything this build doesn't know (another kind, another key) means a newer build or damage.
    private static func decode(_ data: Data) -> [ModelLocation]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(root.keys) == ["locations"], let list = root["locations"] as? [[String: Any]] else { return nil }
        for item in list where Set(item.keys) != ["path", "kind"] { return nil }
        return (try? JSONDecoder().decode(FileContents.self, from: data))?.locations
    }

    private static func setAside(_ file: URL) -> Bool {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let target = file.deletingLastPathComponent().appendingPathComponent("\(file.lastPathComponent).corrupt-\(stamp)")
        do {
            try FileManager.default.moveItem(at: file, to: target)
            BismuthLog.logger(.storage).warning("model locations file was unreadable and has been set aside")
            return true
        } catch {
            BismuthLog.logger(.storage).error("model locations file was unreadable and could not be set aside; writes disabled")
            return false
        }
    }

    public func save(_ next: [ModelLocation]) throws {
        _ = load()
        if writeBlocked { throw StoreError.unsafeToWrite }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(FileContents(locations: next)).write(to: file, options: .atomic)
        locations = next
    }

    // MARK: - Checking a pick

    /// Whether `url` can be added. Does file I/O. A part of a split model comes back as its first part.
    public static func check(_ url: URL, existing: [ModelLocation], home: URL) -> Result<ModelLocation, ModelLocationProblem> {
        let fm = FileManager.default
        let name = url.lastPathComponent
        let quoted = "\u{201C}\(name)\u{201D}"
        var isDirectory: ObjCBool = false
        let exists = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
        let isFolder = exists && isDirectory.boolValue
        let lower = name.lowercased()

        if !isFolder {
            if lower.contains("mmproj"), lower.hasSuffix(".gguf") {
                return .failure(.init("\(quoted) only adds image support to another model. Add the model file it belongs to."))
            }
            if exists, !lower.hasSuffix(".gguf") {
                return .failure(.init("\(quoted) isn\u{2019}t a GGUF file. For an MLX model, add its folder."))
            }
        }
        let real = realPath(url)
        let broad: Set<String> = ["/", "/Users", "/Volumes", realPath(home), home.standardizedFileURL.path]
        if broad.contains(real) || broad.contains(url.standardizedFileURL.path) {
            return .failure(.init("\(quoted) is too broad to search. Choose the folder your models are in."))
        }
        func isAdded(_ candidate: URL) -> Bool {
            let path = realPath(candidate)
            return existing.contains { realPath($0.url) == path || $0.path == candidate.path }
        }
        if isAdded(url) { return .failure(.init("\(quoted) is already added.")) }
        guard exists else { return .failure(.init("\(quoted) isn\u{2019}t there any more.")) }
        if isFolder { return .success(ModelLocation(path: url.path, kind: .folder)) }

        var target = url
        if let range = name.range(of: #"-(\d{5})-of-(\d{5})\.gguf$"#, options: [.regularExpression, .caseInsensitive]) {
            let tail = String(name[range])
            if !tail.lowercased().hasPrefix("-00001-of-") {
                let count = String(tail.dropFirst(10).prefix(5))   // "-NNNNN-of-" is 10 characters
                let first = name[..<range.lowerBound] + "-00001-of-\(count).gguf"
                target = url.deletingLastPathComponent().appendingPathComponent(String(first))
                guard fm.fileExists(atPath: target.path) else {
                    return .failure(.init("The first part of \(quoted) is missing."))
                }
                if isAdded(target) { return .failure(.init("\(quoted) is already added.")) }
            }
        }
        return .success(ModelLocation(path: target.path, kind: .file))
    }

    private static func realPath(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
}
