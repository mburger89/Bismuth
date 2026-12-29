import Foundation

public actor SettingsStore {
    /// One saved entry. An entry that does not decode as the current `ModelSettings` (for example one written by a
    /// newer build) keeps its raw JSON and is written back unchanged.
    private struct Entry: Codable {
        var settings: ModelSettings?
        var raw: RawJSON

        init(settings: ModelSettings, keeping raw: RawJSON) {
            self.settings = settings
            self.raw = raw
        }

        init(from decoder: any Decoder) throws {
            raw = try RawJSON(from: decoder)
            settings = try? ModelSettings(from: decoder)
        }

        func encode(to encoder: any Encoder) throws {
            guard let settings else { return try raw.encode(to: encoder) }
            // Keys from a newer build that this one does not know are kept; known keys take the current values.
            let current = try JSONDecoder().decode(RawJSON.self, from: JSONEncoder().encode(settings))
            if case .object(var merged) = raw, case .object(let fields) = current {
                for key in ModelSettings.keysOmittedAtDefault { merged[key] = nil }
                merged.merge(fields) { _, new in new }
                try RawJSON.object(merged).encode(to: encoder)
            } else {
                try current.encode(to: encoder)
            }
        }
    }

    private struct FileContents: Codable {
        var lastModelID: String?
        var models: [String: Entry] = [:]
        var glass: Bool?
        var hideToolPicturesInNewChats: Bool?
        var keepReadChats: Bool?
        var agentsOn: Bool?
        var agentWebSearch: Bool?
        var codexModels: [AgentModel]?

        init() {}

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            lastModelID = try? c.decodeIfPresent(String.self, forKey: .lastModelID)
            models = try c.decodeIfPresent([String: Entry].self, forKey: .models) ?? [:]
            glass = try? c.decodeIfPresent(Bool.self, forKey: .glass)
            hideToolPicturesInNewChats = try? c.decodeIfPresent(Bool.self, forKey: .hideToolPicturesInNewChats)
            keepReadChats = try? c.decodeIfPresent(Bool.self, forKey: .keepReadChats)
            agentsOn = try? c.decodeIfPresent(Bool.self, forKey: .agentsOn)
            agentWebSearch = try? c.decodeIfPresent(Bool.self, forKey: .agentWebSearch)
            codexModels = try? c.decodeIfPresent([AgentModel].self, forKey: .codexModels)
        }
    }

    private let file: URL
    private var contents: FileContents
    /// Set when the existing file could not be read or set aside: writing would destroy it.
    private var writeBlocked = false

    public enum StoreError: Error { case unsafeToWrite }

    public init(file: URL) {
        self.file = file
        contents = FileContents()
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        guard let data = try? Data(contentsOf: file) else {
            BismuthLog.logger(.storage).error("settings file exists but could not be read; writes disabled")
            writeBlocked = true
            return
        }
        if let decoded = try? JSONDecoder().decode(FileContents.self, from: data) {
            contents = decoded
        } else if !Self.setAside(file) {
            writeBlocked = true
        }
    }

    /// Renames an unparseable settings file so a fresh start never overwrites it.
    private static func setAside(_ file: URL) -> Bool {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let target = file.deletingLastPathComponent().appendingPathComponent("\(file.lastPathComponent).corrupt-\(stamp)")
        do {
            try FileManager.default.moveItem(at: file, to: target)
            BismuthLog.logger(.storage).warning("settings file was unreadable and has been set aside")
            return true
        } catch {
            BismuthLog.logger(.storage).error("settings file was unreadable and could not be set aside; writes disabled")
            return false
        }
    }

    public func settings(for modelID: String, info: GGUFInfo?) -> ModelSettings {
        contents.models[modelID]?.settings ?? ModelSettings.defaults(for: info)
    }

    public func update(_ settings: ModelSettings, for modelID: String) throws {
        var next = contents
        next.models[modelID] = Entry(settings: settings, keeping: next.models[modelID]?.raw ?? .null)
        try write(next)
        contents = next
    }

    public var lastModelID: String? { contents.lastModelID }

    public func setLastModelID(_ id: String?) throws {
        var next = contents
        next.lastModelID = id
        try write(next)
        contents = next
    }

    /// The Glass setting: a see-through window and blurred controls. Off when never saved.
    public var glass: Bool { contents.glass ?? false }

    /// The saved Glass setting read synchronously from `file` (off when absent or unreadable), so the first frame can use it.
    public static func savedGlass(in file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file), let decoded = try? JSONDecoder().decode(FileContents.self, from: data) else { return false }
        return decoded.glass ?? false
    }

    public func setGlass(_ on: Bool) throws {
        var next = contents
        next.glass = on
        try write(next)
        contents = next
    }

    /// Whether a new chat starts with the pictures from tools hidden. Off when never saved.
    public var hideToolPicturesInNewChats: Bool { contents.hideToolPicturesInNewChats ?? false }

    public func setHideToolPicturesInNewChats(_ on: Bool) throws {
        var next = contents
        next.hideToolPicturesInNewChats = on
        try write(next)
        contents = next
    }

    /// Whether what a model has read of each chat is kept on disk. On when never saved.
    public var keepReadChats: Bool { contents.keepReadChats ?? true }

    public func setKeepReadChats(_ on: Bool) throws {
        var next = contents
        next.keepReadChats = on
        try write(next)
        contents = next
    }

    /// Whether chats with Claude and Codex are switched on. Off when never saved.
    public var agentsOn: Bool { contents.agentsOn ?? false }

    public func setAgentsOn(_ on: Bool) throws {
        var next = contents
        next.agentsOn = on
        try write(next)
        contents = next
    }

    /// Whether Claude and Codex may search the web. On when never saved.
    public var agentWebSearch: Bool { contents.agentWebSearch ?? true }

    public func setAgentWebSearch(_ on: Bool) throws {
        var next = contents
        next.agentWebSearch = on
        try write(next)
        contents = next
    }

    /// The models Codex last reported; empty until it has been started once.
    public var codexModels: [AgentModel] { contents.codexModels ?? [] }

    public func setCodexModels(_ models: [AgentModel]) throws {
        var next = contents
        next.codexModels = models
        try write(next)
        contents = next
    }

    private func write(_ value: FileContents) throws {
        if writeBlocked { throw StoreError.unsafeToWrite }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: file, options: .atomic)
    }
}
