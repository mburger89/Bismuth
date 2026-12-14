import Foundation

public actor ChatStore {
    private struct Entry {
        var summary: ChatSummary
        var haystack: String
    }

    private let directory: URL
    private var index: [UUID: Entry] = [:]
    /// How many chat files were skipped at launch because they could not be read. They stay on disk untouched.
    public private(set) var unreadableCount = 0

    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var built: [UUID: Entry] = [:]
        var skipped = 0
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let record = try? Self.decoder().decode(ChatRecord.self, from: data) else {
                // Left untouched on disk; never rewritten. No content or path in the log.
                BismuthLog.logger(.storage).warning("skipped a chat file that could not be loaded")
                skipped += 1
                continue
            }
            built[record.id] = Self.entry(for: record)
        }
        index = built
        unreadableCount = skipped
    }

    private static func encoder() -> JSONEncoder { ChatDates.encoder() }
    private static func decoder() -> JSONDecoder { ChatDates.decoder() }

    private static func entry(for record: ChatRecord) -> Entry {
        let body = record.blocks.compactMap(\.searchableText)
        let text = ([record.title] + body).joined(separator: "\n").lowercased()
        return Entry(summary: ChatSummary(id: record.id, title: record.title, updatedAt: record.updatedAt),
                     haystack: text)
    }

    private func fileURL(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).json") }

    private func sorted(_ entries: [Entry]) -> [ChatSummary] {
        entries.map(\.summary).sorted {
            $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.id.uuidString < $1.id.uuidString
        }
    }

    /// The ids of every chat file in the folder, readable or not; nil when the folder can't be listed.
    public func fileIDs() -> Set<UUID>? {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return nil }
        return Set(files.filter { $0.pathExtension == "json" }.compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) })
    }

    public func list() -> [ChatSummary] { sorted(Array(index.values)) }

    public func load(_ id: UUID) throws -> ChatRecord {
        try Self.decoder().decode(ChatRecord.self, from: Data(contentsOf: fileURL(id)))
    }

    public func save(_ record: ChatRecord) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var record = record
        let url = fileURL(record.id)
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                let existing = try Self.decoder().decode(ChatRecord.self, from: Data(contentsOf: url))
                // A record rebuilt from live blocks carries no unknown blocks; keep the ones already on disk.
                if record.unknownBlocks.isEmpty { record.unknownBlocks = existing.unknownBlocks }
                if record.extraFields.isEmpty { record.extraFields = existing.extraFields }
                if record.blockExtras.isEmpty { record.blockExtras = existing.blockExtras }
                record.version = max(record.version, existing.version)
            } catch {
                // Unreadable or undecodable: keep the old bytes aside, and refuse to write if that fails.
                try setAside(url)
            }
        }
        let data = try Self.encoder().encode(record)
        try data.write(to: url, options: .atomic)
        index[record.id] = Self.entry(for: record)
    }

    private func setAside(_ url: URL) throws {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let target = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp)")
        do {
            try FileManager.default.moveItem(at: url, to: target)
            BismuthLog.logger(.storage).warning("an unloadable chat file was set aside before saving")
        } catch {
            BismuthLog.logger(.storage).error("an unloadable chat file could not be set aside; save refused")
            throw error
        }
    }

    public func delete(_ id: UUID) throws {
        let url = fileURL(id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        index[id] = nil
    }

    public func search(_ query: String) -> [ChatSummary] {
        let needle = query.lowercased()
        guard !needle.isEmpty else { return list() }
        return sorted(index.values.filter { $0.haystack.contains(needle) })
    }
}
