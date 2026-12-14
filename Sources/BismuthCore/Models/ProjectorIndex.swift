import Foundation

/// A projector Bismuth knows how to download for a model that can see but ships without one.
public struct KnownProjector: Sendable, Equatable, Codable {
    /// Matched (case-insensitively) as a substring of the model's GGUF `general.name`, or as a prefix of its architecture.
    public let match: String
    public let url: URL
    public let sha256: String
    public let bytes: Int

    public init(match: String, url: URL, sha256: String, bytes: Int) {
        self.match = match
        self.url = url
        self.sha256 = sha256
        self.bytes = bytes
    }

    public func matches(_ info: GGUFInfo) -> Bool {
        let needle = match.lowercased()
        if let name = info.name?.lowercased(), name.contains(needle) { return true }
        return info.architecture.lowercased().hasPrefix(needle)
    }

    public static func matching(_ info: GGUFInfo?) -> KnownProjector? {
        guard let info else { return nil }
        return all.first { $0.matches(info) }
    }

    public static let all: [KnownProjector] = [
        // Qwen3.6 35B-A3B. Repo: ggml-org/Qwen3.6-35B-A3B-GGUF (preferred source; Qwen's own GGUF repo is not public).
        // It offers BF16 and Q8_0 but no F16, so the BF16 one is used. sha256 and size are the repo's LFS values.
        KnownProjector(
            match: "Qwen3.6-35B-A3B",
            url: URL(string: "https://huggingface.co/ggml-org/Qwen3.6-35B-A3B-GGUF/resolve/main/mmproj-Qwen3.6-35B-A3B-BF16.gguf")!,
            sha256: "360c746ddf38fb67c06f83a0a88742492aa231e59e335cd980e6302f59ea6089",
            bytes: 902_822_144),
    ]
}

/// Remembers which downloaded projector belongs to which model file (`Projectors/index.json`).
/// Keyed by the model file's real path, size and modification date, so a replaced model doesn't inherit one.
public struct ProjectorIndex: Sendable {
    private let file: URL

    public init(file: URL) { self.file = file }

    public func projector(for model: ModelEntry) -> URL? {
        guard let key = Self.key(for: model), let path = load()[key],
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    public func record(_ projector: URL, for model: ModelEntry) throws {
        guard let key = Self.key(for: model) else {
            throw CocoaError(.fileNoSuchFile)
        }
        var map = load()
        map[key] = projector.path
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(map).write(to: file, options: .atomic)
    }

    private func load() -> [String: String] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    static func key(for model: ModelEntry) -> String? {
        // Not URL resource values: a URL object caches them. And not lstat: for a symlinked model the size and date
        // must be the target's, so the attributes are read from the resolved path.
        guard let real = realpath(model.fileURL.path, nil) else { return nil }
        defer { free(real) }
        let resolved = String(cString: real)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved),
              let size = attributes[.size] as? NSNumber, let modified = attributes[.modificationDate] as? Date
        else { return nil }
        return "\(resolved)|\(size.int64Value)|\(Int64(modified.timeIntervalSince1970 * 1000))"
    }
}
