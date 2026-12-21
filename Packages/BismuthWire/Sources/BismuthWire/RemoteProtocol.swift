import Foundation

public enum RemoteProtocol {
    /// The terminal client requires an exact match.
    public static let version = 4
    /// The protocol versions a phone may speak; `negotiate` picks the highest both sides share.
    public static let phoneVersions: ClosedRange<Int> = 2...4

    /// The highest version both sides speak, or which side must update.
    public static func negotiate(phone: ClosedRange<Int>, mac: ClosedRange<Int>) -> Result<Int, VersionGap> {
        if phone.upperBound < mac.lowerBound { return .failure(.updatePhone) }
        if mac.upperBound < phone.lowerBound { return .failure(.updateMac) }
        return .success(min(phone.upperBound, mac.upperBound))
    }

    /// The encoder wire lines use: ISO-8601 dates, slashes unescaped.
    public static func makeEncoder() -> JSONEncoder {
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

    /// One wire line: the value as JSON followed by a newline.
    public static func line<T: Encodable>(_ value: T) throws -> Data {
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
    // Phone requests (protocol v2).
    case pair(code: String, device: PhoneDeviceInfo, minVersion: Int, maxVersion: Int)
    case helloPhone(deviceID: UUID, key: String, minVersion: Int, maxVersion: Int)
    case registerPush(token: String, environment: PushEnvironment, topic: String)
    case foreground(Bool)
    case sendImages(text: String, images: [ImageUpload])
    case stopChat(chatID: UUID)
    case switchModel(name: String, stopRunning: Bool)
    /// The phone is being unpaired on its side: the Mac removes this device (key revoked, connections closed) and replies .ok.
    case forgetThisPhone
    // Queue requests (protocol v3).
    case steerQueued(itemID: String), deleteQueued(itemID: String), takeQueued(itemID: String), confirmTaken(itemID: String)
    /// Resume a reply paused for repeating itself. Clients send it only while the flags carry `pausedNoticeID`.
    case continueReply
    // Tool picture requests (protocol v4).
    case toolPicture(blockID: String)
    case setPictureHidden(blockID: String, hidden: Bool)
}

/// Where a queued message stands.
public enum QueueItemState: String, Codable, Sendable { case queued, steering, taken }

/// One message waiting in a chat's queue.
public struct RemoteQueueItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var text: String
    public var imageCount: Int
    public var state: QueueItemState
    /// "iPhone" or "Terminal" while another client has taken the message to edit it.
    public var takenBy: String?

    public init(id: String, text: String, imageCount: Int, state: QueueItemState, takenBy: String? = nil) {
        self.id = id
        self.text = text
        self.imageCount = imageCount
        self.state = state
        self.takenBy = takenBy
    }
}

public enum VersionGap: Error, Equatable, Sendable { case updatePhone, updateMac }

public enum PushEnvironment: String, Codable, Sendable { case development, production }

public struct PhoneDeviceInfo: Codable, Sendable, Equatable {
    public var name: String
    public var topic: String
    public var pushToken: String?
    public var pushEnvironment: PushEnvironment?

    public init(name: String, topic: String, pushToken: String? = nil, pushEnvironment: PushEnvironment? = nil) {
        self.name = name
        self.topic = topic
        self.pushToken = pushToken
        self.pushEnvironment = pushEnvironment
    }
}

public struct ImageUpload: Codable, Sendable, Equatable {
    public var data: Data
    public var typeHint: String?

    public init(data: Data, typeHint: String? = nil) {
        self.data = data
        self.typeHint = typeHint
    }
}

public enum CardEdit: Codable, Sendable, Equatable {
    case goal(String), plan([String]), now(String), next(String)
}

public enum ServerMessage: Codable, Sendable, Equatable {
    case reply(id: Int, RemoteReply)
    case event(RemoteEvent)

    public func encodedLine() throws -> Data { try RemoteProtocol.line(self) }

    private enum CodingKeys: String, CodingKey { case reply, event }
    private enum ReplyKeys: String, CodingKey { case id, body = "_1" }

    /// Never fails on an unknown reply or event case: those decode as `.unknown`, keeping the reply's id.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.reply) {
            let inner = try container.nestedContainer(keyedBy: ReplyKeys.self, forKey: .reply)
            let id = try inner.decode(Int.self, forKey: .id)
            let body = try inner.decodeTolerant(RemoteReply.self, forKey: .body, knownCases: RemoteReply.knownCases, fallback: .unknown)
            self = .reply(id: id, body)
        } else {
            self = .event(try container.decodeTolerant(RemoteEvent.self, forKey: .event, knownCases: RemoteEvent.knownCases, fallback: .unknown))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .reply(let id, let body):
            var inner = container.nestedContainer(keyedBy: ReplyKeys.self, forKey: .reply)
            try inner.encode(id, forKey: .id)
            try inner.encode(body, forKey: .body)
        case .event(let event):
            try container.encode(event, forKey: .event)
        }
    }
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
    // Phone replies (protocol v2).
    case paired(deviceID: UUID, key: String, macName: String)
    case helloPhone(version: Int, appVersion: String, macName: String, commands: [RemoteCommandInfo])
    /// `updatePhone` is true when the phone's max version is below the Mac's min.
    case versionMismatch(updatePhone: Bool)
    case wouldStop(count: Int)
    // Queue replies (protocol v3).
    /// The sent message was queued behind the running turn.
    case queued(itemID: String)
    /// A queued message handed over for editing.
    case takenMessage(itemID: String, text: String, imageCount: Int)
    // Tool picture reply (protocol v4).
    /// A tool step's saved picture as JPEG data.
    case picture(blockID: String, jpeg: Data)
    /// Decoding fallback for a case this build does not know; never sent.
    case unknown

    static let knownCases: Set<String> = [
        "ok", "refused", "line", "hello", "chats", "models", "snapshot", "blocks", "card",
        "paired", "helloPhone", "versionMismatch", "wouldStop", "queued", "takenMessage", "picture", "unknown",
    ]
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
    /// True for a user message sent while the turn ran. Absent from older servers, which decode as nil.
    public var steered: Bool?

    public init(block: StoredBlock, resultClipped: Bool = false, steered: Bool? = nil) {
        self.block = block.withoutLocalPaths
        self.resultClipped = resultClipped
        self.steered = steered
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

    private enum CodingKeys: String, CodingKey { case idle, generating, runningStep, awaitingApproval, compacting, saveFailed }
    private enum StepKeys: String, CodingKey { case step, limit }

    /// An unknown value decodes as `.idle`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let key = container.allKeys.first else { self = .idle; return }
        switch key {
        case .idle: self = .idle
        case .generating: self = .generating
        case .runningStep:
            let inner = try container.nestedContainer(keyedBy: StepKeys.self, forKey: .runningStep)
            self = .runningStep(step: try inner.decode(Int.self, forKey: .step), limit: try inner.decode(Int.self, forKey: .limit))
        case .awaitingApproval: self = .awaitingApproval
        case .compacting: self = .compacting
        case .saveFailed: self = .saveFailed
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .idle: _ = container.nestedContainer(keyedBy: StepKeys.self, forKey: .idle)
        case .generating: _ = container.nestedContainer(keyedBy: StepKeys.self, forKey: .generating)
        case .runningStep(let step, let limit):
            var inner = container.nestedContainer(keyedBy: StepKeys.self, forKey: .runningStep)
            try inner.encode(step, forKey: .step)
            try inner.encode(limit, forKey: .limit)
        case .awaitingApproval: _ = container.nestedContainer(keyedBy: StepKeys.self, forKey: .awaitingApproval)
        case .compacting: _ = container.nestedContainer(keyedBy: StepKeys.self, forKey: .compacting)
        case .saveFailed: _ = container.nestedContainer(keyedBy: StepKeys.self, forKey: .saveFailed)
        }
    }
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
    /// 0...1 while compacting. Absent from older servers, which decode as nil.
    public var compactionProgress: Double?
    /// The model's display name. Absent from older servers, which decode as nil.
    public var modelName: String?
    /// Share of the context window the last prompt filled, 0...100. Absent from older servers.
    public var contextPercent: Int?
    /// Whole tokens per second of the last reply. Absent from older servers.
    public var tokensPerSecond: Int?
    /// The pause notice's block id while the reply is paused for repeating itself. Absent from older servers.
    public var pausedNoticeID: String?

    public init(generating: Bool = false, stopping: Bool = false, compacting: Bool = false, thinking: Bool = false,
                compactionProgress: Double? = nil, modelName: String? = nil, contextPercent: Int? = nil,
                tokensPerSecond: Int? = nil, pausedNoticeID: String? = nil) {
        self.pausedNoticeID = pausedNoticeID
        self.modelName = modelName
        self.contextPercent = contextPercent
        self.tokensPerSecond = tokensPerSecond
        self.compactionProgress = compactionProgress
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
    /// The chat's queued messages. Absent from older servers, which decode as nil.
    public var queue: [RemoteQueueItem]?

    public init(chatID: UUID, title: String, modelName: String?, card: TaskCard, blocks: [RemoteBlock],
                hasMoreBefore: Bool, flags: RemoteFlags, permissionLevel: PermissionLevel?, loadLine: String?,
                sandboxOff: Bool? = nil, queue: [RemoteQueueItem]? = nil) {
        self.queue = queue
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
    /// The chat's queue changed (protocol v3).
    case queueChanged([RemoteQueueItem])
    /// Decoding fallback for a case this build does not know; never sent.
    case unknown

    static let knownCases: Set<String> = [
        "blockAppended", "textAppended", "blockChanged", "blocksTruncated", "blockRemoved", "cardChanged",
        "flagsChanged", "loadChanged", "approvalNeeded", "chatSwitched", "chatListChanged", "fellBehind", "queueChanged", "unknown",
    ]
}
