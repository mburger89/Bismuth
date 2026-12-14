import Foundation

public enum RemoteProtocol {
    public static let version = 1

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func line<T: Encodable>(_ value: T) throws -> Data {
        var data = try makeEncoder().encode(value)
        data.append(0x0A)
        return data
    }
}

/// What the terminal sends: one request with a client-chosen id the reply echoes.
public struct ClientMessage: Codable, Sendable, Equatable {
    public var id: Int
    public var request: RemoteRequest

    public init(id: Int, request: RemoteRequest) {
        self.id = id
        self.request = request
    }

    public func encodedLine() throws -> Data { try RemoteProtocol.line(self) }
}

public enum RemoteRequest: Codable, Sendable, Equatable {
    case hello(version: Int)
    case chats, models
    case open(chatID: UUID), newChat, delete(chatID: UUID)
    case attach(lastBlocks: Int), detach
    case send(text: String, imagePaths: [String])
    case stop, rerun, edit(blockID: String, text: String)
    case approve(blockID: String, always: Bool), deny(blockID: String)
    case editCard(CardEdit), clearTask, undoClearTask
    case thinking(Bool), model(String)
    case olderBlocks(before: String, count: Int), fullBlock(blockID: String)
    case quit
}

public enum CardEdit: Codable, Sendable, Equatable {
    case goal(String), plan([String]), now(String), next(String)
}

public enum ServerMessage: Codable, Sendable, Equatable {
    case reply(id: Int, RemoteReply)
    case event(RemoteEvent)

    public func encodedLine() throws -> Data { try RemoteProtocol.line(self) }
}

public enum RemoteReply: Codable, Sendable, Equatable {
    case ok
    case refused(String)
    /// A command's line to print.
    case line(String)
    /// `commands` is the app's slash-command list, for the terminal's `/help`.
    case hello(version: Int, appVersion: String, commands: [RemoteCommandInfo])
    case chats([RemoteChat])
    case models(RemoteModels)
    case snapshot(RemoteSnapshot)
    case blocks([RemoteBlock], hasMoreBefore: Bool)
    /// The answer to `/task`.
    case card(TaskCard)
}

public struct RemoteCommandInfo: Codable, Sendable, Equatable {
    public var name: String
    public var help: String
    public var takesArgument: Bool

    public init(name: String, help: String, takesArgument: Bool) {
        self.name = name
        self.help = help
        self.takesArgument = takesArgument
    }
}

public struct RemoteBlock: Codable, Sendable, Equatable {
    public var block: StoredBlock
    public var resultClipped: Bool

    public init(block: StoredBlock, resultClipped: Bool = false) {
        self.block = block
        self.resultClipped = resultClipped
    }

    /// Cuts only a tool block's result to its first `lines` lines.
    public static func clipped(_ block: StoredBlock, lines: Int = 20) -> RemoteBlock {
        guard case .tool(let id, var record) = block, let result = record.result else {
            return RemoteBlock(block: block)
        }
        let all = result.split(separator: "\n", omittingEmptySubsequences: false)
        guard all.count > lines else { return RemoteBlock(block: block) }
        record.result = all.prefix(lines).joined(separator: "\n")
        return RemoteBlock(block: .tool(id: id, record: record), resultClipped: true)
    }
}

public enum RemoteChatState: Codable, Sendable, Equatable {
    case idle, generating
    /// `limit` 0 means no step limit.
    case runningStep(step: Int, limit: Int)
    case awaitingApproval, compacting, saveFailed
}

public struct RemoteChat: Codable, Sendable, Equatable {
    public var id: UUID
    public var title: String
    public var updatedAt: Date
    public var state: RemoteChatState
    public var isCurrent: Bool

    public init(id: UUID, title: String, updatedAt: Date, state: RemoteChatState, isCurrent: Bool) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.state = state
        self.isCurrent = isCurrent
    }
}

public struct RemoteModelRow: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var badge: String?
    public var disabledReason: String?
    public var isLoaded: Bool

    public init(id: String, name: String, badge: String? = nil, disabledReason: String? = nil, isLoaded: Bool) {
        self.id = id
        self.name = name
        self.badge = badge
        self.disabledReason = disabledReason
        self.isLoaded = isLoaded
    }
}

public struct RemoteModels: Codable, Sendable, Equatable {
    public var rows: [RemoteModelRow]
    public var loadLine: String?

    public init(rows: [RemoteModelRow], loadLine: String? = nil) {
        self.rows = rows
        self.loadLine = loadLine
    }
}

public struct RemoteFlags: Codable, Sendable, Equatable {
    public var generating: Bool
    public var stopping: Bool
    public var compacting: Bool
    public var thinking: Bool

    public init(generating: Bool = false, stopping: Bool = false, compacting: Bool = false, thinking: Bool = false) {
        self.generating = generating
        self.stopping = stopping
        self.compacting = compacting
        self.thinking = thinking
    }
}

public struct RemoteSnapshot: Codable, Sendable, Equatable {
    public var chatID: UUID
    public var title: String
    public var modelName: String?
    public var card: TaskCard
    public var blocks: [RemoteBlock]
    public var hasMoreBefore: Bool
    public var flags: RemoteFlags
    public var permissionLevel: PermissionLevel?
    public var loadLine: String?
    /// True while the global sandbox switch is off. Absent from older servers, which decode as nil.
    public var sandboxOff: Bool?

    public init(chatID: UUID, title: String, modelName: String?, card: TaskCard, blocks: [RemoteBlock],
                hasMoreBefore: Bool, flags: RemoteFlags, permissionLevel: PermissionLevel?, loadLine: String?,
                sandboxOff: Bool? = nil) {
        self.chatID = chatID
        self.title = title
        self.modelName = modelName
        self.card = card
        self.blocks = blocks
        self.hasMoreBefore = hasMoreBefore
        self.flags = flags
        self.permissionLevel = permissionLevel
        self.loadLine = loadLine
        self.sandboxOff = sandboxOff
    }
}

public enum RemoteEvent: Codable, Sendable, Equatable {
    case blockAppended(RemoteBlock)
    case textAppended(blockID: String, text: String)
    case blockChanged(RemoteBlock)
    case blocksTruncated(after: String?)
    case blockRemoved(String)
    case cardChanged(TaskCard)
    case flagsChanged(RemoteFlags)
    case loadChanged(String?)
    case approvalNeeded(blockID: String, tool: String, arguments: String)
    case chatSwitched(chatID: UUID, title: String)
    case chatListChanged
    case fellBehind
}
