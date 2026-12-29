import Foundation

/// Codable mirror of `ChatBlock` with explicit keys so the file format does not depend on enum synthesis.
public enum StoredBlock: Codable, Sendable, Equatable {
    case user(id: String, text: String, images: [ImageAttachment] = [])
    case assistant(id: String, text: String, modelName: String)
    case thinking(id: String, text: String)
    case notice(id: String, kind: NoticeKind, text: String)
    case tool(id: String, record: ToolBlockRecord)
    case compaction(id: String, record: CompactionRecord)

    private enum Key: String, CodingKey { case kind, id, text, modelName, noticeKind, record, images }

    struct UnknownKind: Error {}

    /// The `kind` values this build can decode; any other kind is kept verbatim as unknown.
    public static let knownKinds: Set<String> = ["user", "assistant", "thinking", "notice", "tool", "compaction"]

    public init(_ block: ChatBlock) {
        switch block {
        case .user(let id, let text, let images): self = .user(id: id, text: text, images: images)
        case .assistantText(let id, let text, let model): self = .assistant(id: id, text: text, modelName: model)
        case .thinking(let id, let text): self = .thinking(id: id, text: text)
        case .notice(let id, let kind, let text): self = .notice(id: id, kind: kind, text: text)
        case .tool(let id, let record): self = .tool(id: id, record: record)
        case .compaction(let id, let record): self = .compaction(id: id, record: record)
        }
    }

    public var chatBlock: ChatBlock {
        switch self {
        case .user(let id, let text, let images): .user(id: id, text: text, images: images)
        case .assistant(let id, let text, let model): .assistantText(id: id, text: text, modelName: model)
        case .thinking(let id, let text): .thinking(id: id, text: text)
        case .notice(let id, let kind, let text): .notice(id: id, kind: kind, text: text)
        case .tool(let id, let record): .tool(id: id, record: record)
        case .compaction(let id, let record): .compaction(id: id, record: record)
        }
    }

    public var blockID: String {
        switch self {
        case .user(let id, _, _), .assistant(let id, _, _), .thinking(let id, _), .notice(let id, _, _), .tool(let id, _),
             .compaction(let id, _): id
        }
    }

    /// Text searchable in history (user and assistant only).
    public var searchableText: String? {
        switch self {
        case .user(_, let text, _), .assistant(_, let text, _): text
        case .thinking, .notice, .tool, .compaction: nil
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        // The kind is decoded first: only an unknown kind may be skipped, any other failure must surface.
        let kind = try c.decode(String.self, forKey: .kind)
        guard Self.knownKinds.contains(kind) else { throw UnknownKind() }
        let id = try c.decode(String.self, forKey: .id)
        if kind == "tool" {
            self = .tool(id: id, record: try c.decode(ToolBlockRecord.self, forKey: .record))
            return
        }
        if kind == "compaction" {
            self = .compaction(id: id, record: try c.decode(CompactionRecord.self, forKey: .record))
            return
        }
        let text = try c.decode(String.self, forKey: .text)
        switch kind {
        case "user":
            self = .user(id: id, text: text, images: try c.decodeIfPresent([ImageAttachment].self, forKey: .images) ?? [])
        case "assistant":
            self = .assistant(id: id, text: text, modelName: try c.decodeIfPresent(String.self, forKey: .modelName) ?? "")
        case "thinking": self = .thinking(id: id, text: text)
        default:
            self = .notice(id: id, kind: try c.decode(NoticeKind.self, forKey: .noticeKind), text: text)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .user(let id, let text, let images):
            try c.encode("user", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(text, forKey: .text)
            if !images.isEmpty { try c.encode(images, forKey: .images) }
        case .assistant(let id, let text, let model):
            try c.encode("assistant", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(text, forKey: .text)
            try c.encode(model, forKey: .modelName)
        case .thinking(let id, let text):
            try c.encode("thinking", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(text, forKey: .text)
        case .notice(let id, let kind, let text):
            try c.encode("notice", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(text, forKey: .text)
            try c.encode(kind, forKey: .noticeKind)
        case .tool(let id, let record):
            try c.encode("tool", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(record, forKey: .record)
        case .compaction(let id, let record):
            try c.encode("compaction", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(record, forKey: .record)
        }
    }
}

public struct ChatRecord: Codable, Identifiable, Sendable, Equatable {
    public var id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var modelID: String?
    public var blocks: [StoredBlock]
    /// This chat's permission level; nil means the global level.
    public var permissionLevel: PermissionLevel?
    /// The chat's task card and its history; nil until the chat has one.
    public var taskCard: TaskCardState?
    /// Ids of user messages that were sent while the turn ran; nil in older files.
    public var steeredUserIDs: [String]?
    /// When each sent message and each piece of a reply arrived, by block id; nil when no block has a time.
    public var times: [String: Date]?
    /// How long each thinking block took, in seconds, by block id; nil when none was measured.
    public var thinkingSeconds: [String: Double]?
    /// True when the user collapsed this chat's tool pictures; nil otherwise.
    public var hidesToolPictures: Bool?
    /// Set when this chat belongs to Claude or Codex; nil for a local chat.
    public var agent: ChatAgent?
    /// File format version; a file without one is version 1. A chat with an agent writes `agentVersion` in its place.
    public var version = ChatRecord.currentVersion

    public static let currentVersion = 1
    /// The `version` of an agent chat's file. It is not a number, so a build that only knows numbers cannot load the file:
    /// it skips it and leaves it alone, where it would otherwise continue the chat with a local model.
    private static let agentVersion = "agent-2"
    public static let emptyTitle = "New Chat"

    public init(id: UUID = UUID(), title: String? = nil, createdAt: Date = Date(), updatedAt: Date? = nil,
                modelID: String? = nil, blocks: [StoredBlock] = []) {
        self.id = id
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.modelID = modelID
        self.blocks = blocks
        self.title = title ?? Self.title(from: blocks)
    }

    /// First 60 characters of the message, newlines collapsed to spaces; empty chats are "New Chat".
    public static func title(fromFirstUserMessage text: String?) -> String {
        guard let text else { return emptyTitle }
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? emptyTitle : String(line.prefix(60))
    }

    public static func title(from blocks: [StoredBlock]) -> String {
        for case .user(_, let text, let images) in blocks {
            // An image-only first message takes the first image's name.
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let first = images.first {
                return title(fromFirstUserMessage: first.name)
            }
            return title(fromFirstUserMessage: text)
        }
        return emptyTitle
    }

    /// Blocks of a kind this build does not know, kept verbatim so that re-saving a newer chat loses nothing. Each is
    /// anchored to the id of the known block before it (nil: the start). On save it is re-inserted after that block;
    /// if the anchor is gone (the chat was edited or truncated there) the unknown block goes with it.
    public struct UnknownBlock: Codable, Sendable, Equatable {
        public var afterBlockID: String?
        public var raw: RawJSON
    }

    public var unknownBlocks: [UnknownBlock] = []

    /// Top-level keys of the file this build does not know, written back unchanged.
    public var extraFields: [String: RawJSON] = [:]
    /// Keys inside known blocks that this build does not know, by block id, written back unchanged.
    public var blockExtras: [String: [String: RawJSON]] = [:]

    private enum CodingKeys: String, CodingKey { case id, title, createdAt, updatedAt, modelID, blocks, version, permissionLevel, taskCard, steeredUserIDs, hidesToolPictures, agent, times, thinkingSeconds }

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private static let knownTopKeys: Set<String> = ["id", "title", "createdAt", "updatedAt", "modelID", "blocks", "version", "permissionLevel", "taskCard", "steeredUserIDs", "hidesToolPictures", "agent", "times", "thinkingSeconds"]
    private static let knownBlockKeys: Set<String> = ["kind", "id", "text", "modelName", "noticeKind", "record", "images"]

    private enum Slot: Decodable {
        case known(StoredBlock, extras: [String: RawJSON])
        case unknown(RawJSON)

        private enum KindKey: String, CodingKey { case kind }

        init(from decoder: any Decoder) throws {
            let kind = try decoder.container(keyedBy: KindKey.self).decode(String.self, forKey: .kind)
            if StoredBlock.knownKinds.contains(kind) {
                let block = try StoredBlock(from: decoder)
                var extras: [String: RawJSON] = [:]
                if case .object(let fields) = try RawJSON(from: decoder) {
                    extras = fields.filter { !ChatRecord.knownBlockKeys.contains($0.key) }
                }
                self = .known(block, extras: extras)
            } else {
                self = .unknown(try RawJSON(from: decoder))
            }
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        modelID = try c.decodeIfPresent(String.self, forKey: .modelID)
        if let text = try? c.decode(String.self, forKey: .version) {
            guard text == Self.agentVersion else {
                throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "newer file format")
            }
            version = Self.currentVersion
        } else {
            version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        }
        agent = try c.decodeIfPresent(ChatAgent.self, forKey: .agent)
        permissionLevel = try c.decodeIfPresent(PermissionLevel.self, forKey: .permissionLevel)
        taskCard = try c.decodeIfPresent(TaskCardState.self, forKey: .taskCard)
        steeredUserIDs = try c.decodeIfPresent([String].self, forKey: .steeredUserIDs)
        hidesToolPictures = try c.decodeIfPresent(Bool.self, forKey: .hidesToolPictures)
        times = try c.decodeIfPresent([String: Date].self, forKey: .times)
        thinkingSeconds = try c.decodeIfPresent([String: Double].self, forKey: .thinkingSeconds)
        if case .object(let fields) = try RawJSON(from: decoder) {
            extraFields = fields.filter { !Self.knownTopKeys.contains($0.key) }
        }
        blocks = []
        for slot in try c.decode([Slot].self, forKey: .blocks) {
            switch slot {
            case .known(let block, let extras):
                blocks.append(block)
                if !extras.isEmpty { blockExtras[block.blockID] = extras }
            case .unknown(let raw): unknownBlocks.append(UnknownBlock(afterBlockID: blocks.last?.blockID, raw: raw))
            }
        }
    }

    public func encode(to encoder: any Encoder) throws {
        // One keyed container over free-form keys, so unknown top-level keys can sit beside the known ones.
        var c = encoder.container(keyedBy: AnyKey.self)
        try c.encode(id, forKey: AnyKey("id"))
        try c.encode(title, forKey: AnyKey("title"))
        try c.encode(createdAt, forKey: AnyKey("createdAt"))
        try c.encode(updatedAt, forKey: AnyKey("updatedAt"))
        try c.encodeIfPresent(modelID, forKey: AnyKey("modelID"))
        if let agent {
            try c.encode(Self.agentVersion, forKey: AnyKey("version"))
            try c.encode(agent, forKey: AnyKey("agent"))
        } else {
            try c.encode(max(version, 1), forKey: AnyKey("version"))
        }
        try c.encodeIfPresent(permissionLevel, forKey: AnyKey("permissionLevel"))
        try c.encodeIfPresent(taskCard, forKey: AnyKey("taskCard"))
        try c.encodeIfPresent(steeredUserIDs, forKey: AnyKey("steeredUserIDs"))
        try c.encodeIfPresent(hidesToolPictures, forKey: AnyKey("hidesToolPictures"))
        if let times, !times.isEmpty { try c.encode(times, forKey: AnyKey("times")) }
        if let thinkingSeconds, !thinkingSeconds.isEmpty { try c.encode(thinkingSeconds, forKey: AnyKey("thinkingSeconds")) }
        for (key, value) in extraFields where !Self.knownTopKeys.contains(key) {
            try c.encode(value, forKey: AnyKey(key))
        }
        var list = c.nestedUnkeyedContainer(forKey: AnyKey("blocks"))
        for unknown in unknownBlocks where unknown.afterBlockID == nil { try list.encode(unknown.raw) }
        for block in blocks {
            if let extras = blockExtras[block.blockID], !extras.isEmpty {
                try list.encode(Self.merged(block, extras))
            } else {
                try list.encode(block)
            }
            for unknown in unknownBlocks where unknown.afterBlockID == block.blockID { try list.encode(unknown.raw) }
        }
    }
}

extension ChatRecord {
    /// A block's own fields with the unknown ones written back in (the block's fields win).
    fileprivate static func merged(_ block: StoredBlock, _ extras: [String: RawJSON]) throws -> RawJSON {
        // The file's own encoder: a date in the block must be written as the reader takes it.
        let own = try JSONDecoder().decode(RawJSON.self, from: ChatDates.encoder().encode(block))
        guard case .object(var fields) = own else { return own }
        fields.merge(extras) { mine, _ in mine }
        return .object(fields)
    }
}

/// Minimal JSON tree used to carry unknown blocks through a load and save unchanged.
public enum RawJSON: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([RawJSON])
    case object([String: RawJSON])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let value = try? c.decode(Bool.self) { self = .bool(value) }
        else if let value = try? c.decode(Int64.self) { self = .int(value) }
        else if let value = try? c.decode(Double.self) { self = .double(value) }
        else if let value = try? c.decode(String.self) { self = .string(value) }
        else if let value = try? c.decode([RawJSON].self) { self = .array(value) }
        else { self = .object(try c.decode([String: RawJSON].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let value): try c.encode(value)
        case .int(let value): try c.encode(value)
        case .double(let value): try c.encode(value)
        case .string(let value): try c.encode(value)
        case .array(let value): try c.encode(value)
        case .object(let value): try c.encode(value)
        }
    }
}

/// ISO-8601 with fractional seconds on write; whole-second files from older builds still decode.
public enum ChatDates {
    private static func makeFormatter(fractional: Bool) -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = fractional ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return f
    }

    /// Built once and configured before first use; only read afterwards (formatting and parsing), by actor-confined callers.
    nonisolated(unsafe) private static let fractionalFormatter = makeFormatter(fractional: true)
    nonisolated(unsafe) private static let wholeFormatter = makeFormatter(fractional: false)

    private static func formatter(fractional: Bool) -> ISO8601DateFormatter {
        fractional ? fractionalFormatter : wholeFormatter
    }

    private static let writtenStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    /// A date as a file holds it, or nil. The form the encoder writes takes a parser that is over 100 times as fast as the
    /// formatter (a chat has a time for each message); rounded to the millisecond it gives the formatter's very value.
    static func date(from text: String) -> Date? {
        if text.utf8.count == 24, text.utf8.last == UInt8(ascii: "Z"), let date = try? writtenStyle.parse(text) {
            return Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
        }
        return formatter(fractional: true).date(from: text) ?? formatter(fractional: false).date(from: text)
    }

    /// The encoder chat files use: ISO-8601 dates with fractional seconds.
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(formatter(fractional: true).string(from: date))
        }
        return e
    }

    /// The decoder chat files use; whole-second dates from older builds still decode.
    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = date(from: text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad date"))
        }
        return d
    }
}

public struct ChatSummary: Identifiable, Sendable, Equatable {
    public var id: UUID
    public var title: String
    public var updatedAt: Date
    /// Whose chat it is; nil for a local one.
    public var agent: AgentKind?
    /// The last words of the chat: one line, without Markdown marks.
    public var preview: String
    /// The words around what a search found in a message; nil outside a search and when only the title matched.
    public var match: SearchMatch?

    public init(id: UUID, title: String, updatedAt: Date, agent: AgentKind? = nil, preview: String = "",
                match: SearchMatch? = nil) {
        self.preview = preview
        self.match = match
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.agent = agent
    }
}

/// A piece of a message around a search hit; `range` counts the characters of `text` that matched.
public struct SearchMatch: Sendable, Equatable {
    public var text: String
    public var range: Range<Int>

    public init(text: String, range: Range<Int>) {
        self.text = text
        self.range = range
    }
}
