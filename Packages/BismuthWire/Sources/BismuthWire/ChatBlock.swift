import Foundation

public enum NoticeKind: String, Codable, Sendable { case info, error }

/// Where a tool call stands, from the approval prompt to its outcome.
public enum ToolStatus: String, Codable, Sendable {
    case awaitingApproval, waitingForBrowser, running, done, denied, failed, blocked, stopped, notRun
}

/// The permission level of a chat: how much the model may do without asking.
public enum PermissionLevel: String, Codable, Sendable { case chatOnly, askFirst, trusted, fullAccess }

/// One tool call as the chat log and the file keep it: the call, how it went and what the UI needs to show it.
public struct ToolBlockRecord: Codable, Sendable, Equatable {
    public var call: ToolCall
    public var status: ToolStatus
    /// What the tool returned to the model, or the failure text.
    public var result: String?
    /// The page a web tool ended on.
    public var url: String?
    /// File name inside `Snapshots/<chatID>/`.
    public var snapshotFile: String?
    /// Why the user was asked, shown on the approval prompt.
    public var askReason: String?
    /// When the call reached its outcome; nil in files from before this was kept.
    public var finishedAt: Date?
    /// Set when the call went to an MCP tool; nil in files from before this was kept.
    public var origin: ToolOrigin?

    public init(call: ToolCall, status: ToolStatus, result: String? = nil, url: String? = nil,
                snapshotFile: String? = nil, askReason: String? = nil, finishedAt: Date? = nil,
                origin: ToolOrigin? = nil) {
        self.origin = origin
        self.finishedAt = finishedAt
        self.call = call
        self.status = status
        self.result = result
        self.url = url
        self.snapshotFile = snapshotFile
        self.askReason = askReason
    }

    /// True for a finished `web_look`, whose snapshot file is also the image the model was shown.
    public var isPageLook: Bool { call.name == "web_look" && status == .done && snapshotFile != nil }

    /// True for a finished call whose saved image the model is shown: a page look or an MCP tool's picture.
    public var hasModelImage: Bool { isPageLook || (origin != nil && status == .done && snapshotFile != nil) }
}

extension ToolBlockRecord {
    /// The first string argument of an MCP call (sorted key order), on one line and cut to 60 characters with `…`.
    /// Nil for a built-in call or when no argument is a non-empty string.
    public var mcpArgumentSummary: String? {
        guard origin != nil else { return nil }
        for key in call.arguments.keys.sorted() {
            guard case .string(let value)? = call.arguments[key] else { continue }
            let line = value.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            return line.count > 60 ? String(line.prefix(60)) + "\u{2026}" : line
        }
        return nil
    }

    /// `<server> \u{00B7} <tool>` for an MCP call, `Looked up tools: <query>` for `find_tools`; nil for built-ins.
    public var mcpStepName: String? {
        if let origin { return "\(origin.server) \u{00B7} \(origin.tool)" }
        if call.name == MCPToolsInUse.findTools {
            if case .string(let query)? = call.arguments["query"] { return "Looked up tools: \(query)" }
            return "Looked up tools"
        }
        return nil
    }

    /// The whole one-line title: the step name, then a space and the argument summary when there is one.
    public var mcpStepTitle: String? {
        guard let name = mcpStepName else { return nil }
        return mcpArgumentSummary.map { "\(name) \($0)" } ?? name
    }
}

/// An inclusive run of blocks, from the block with id `first` to the one with id `last`.
public struct BlockRange: Codable, Sendable, Equatable {
    public var first: String
    public var last: String

    public init(first: String, last: String) {
        self.first = first
        self.last = last
    }
}

public enum CompactionTrigger: String, Codable, Sendable { case auto, manual, contextFull }

/// What one compaction did: the summary, the blocks it covers and the tool results sent clipped.
public struct CompactionRecord: Codable, Sendable, Equatable {
    public var summary: String
    public var summarySkipped: Bool
    public var covered: [BlockRange]
    /// Ids of tool blocks whose result is sent clipped.
    public var clipped: [String]
    /// Tool blocks covered, for the divider.
    public var coveredSteps: Int
    public var trigger: CompactionTrigger
    public var hint: String?
    public var modelName: String
    public var at: Date

    public init(summary: String, summarySkipped: Bool, covered: [BlockRange], clipped: [String], coveredSteps: Int,
                trigger: CompactionTrigger, hint: String? = nil, modelName: String, at: Date) {
        self.summary = summary
        self.summarySkipped = summarySkipped
        self.covered = covered
        self.clipped = clipped
        self.coveredSteps = coveredSteps
        self.trigger = trigger
        self.hint = hint
        self.modelName = modelName
        self.at = at
    }
}

public enum ChatBlock: Identifiable, Equatable, Sendable {
    case user(id: String, text: String, images: [ImageAttachment] = [])
    case assistantText(id: String, text: String, modelName: String)
    case thinking(id: String, text: String)
    case notice(id: String, kind: NoticeKind, text: String)
    case tool(id: String, record: ToolBlockRecord)
    case compaction(id: String, record: CompactionRecord)

    public var id: String {
        switch self {
        case .user(let id, _, _), .assistantText(let id, _, _), .thinking(let id, _), .notice(let id, _, _), .tool(let id, _), .compaction(let id, _):
            return id
        }
    }

    /// Appends to a thinking or assistant block's text. The payload is moved out by overwriting `self` before the
    /// append; measured linear on the real ChatLog path (see ChatLogPerfTests, gated by BISMUTH_PERF=1).
    public mutating func appendText(_ piece: String) {
        switch self {
        case .thinking(let id, var text):
            self = .notice(id: id, kind: .info, text: "")
            text += piece
            self = .thinking(id: id, text: text)
        case .assistantText(let id, var text, let model):
            self = .notice(id: id, kind: .info, text: "")
            text += piece
            self = .assistantText(id: id, text: text, modelName: model)
        case .user, .notice, .tool, .compaction:
            break
        }
    }
}
