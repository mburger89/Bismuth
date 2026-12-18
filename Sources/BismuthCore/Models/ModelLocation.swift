import Foundation

/// A place the user added by hand: one GGUF file, an MLX model folder, or a folder of models. Bismuth only remembers the path.
public struct ModelLocation: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable { case file, folder }
    /// Absolute path as chosen (links not resolved).
    public var path: String
    public var kind: Kind
    public var id: String { path }
    public var url: URL { URL(fileURLWithPath: path, isDirectory: kind == .folder) }

    public init(path: String, kind: Kind) {
        self.path = path
        self.kind = kind
    }
}

/// What the last scan found at an added place.
public enum ModelLocationStatus: Sendable, Equatable {
    /// `models` listed or already listed by another place; `leftOut` GGUF files skipped (no chat template, or unreadable).
    case found(models: Int, leftOut: Int)
    /// The place isn't there now.
    case missing
    /// Nothing usable, with a sentence saying why.
    case problem(String)
}

/// One scan's result.
public struct ModelScan: Sendable {
    public var entries: [ModelEntry]
    /// By `ModelLocation.id`, one for each added place passed to the scan.
    public var locations: [String: ModelLocationStatus]

    public init(entries: [ModelEntry] = [], locations: [String: ModelLocationStatus] = [:]) {
        self.entries = entries
        self.locations = locations
    }
}
