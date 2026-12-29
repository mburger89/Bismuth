import BismuthCore
import Foundation

/// How `claude` is started for one chat.
public struct ClaudeSetup: Sendable {
    public var model: String
    public var session: UUID
    /// True when `session` already exists and is continued.
    public var resume: Bool
    public var webSearch: Bool
    /// Tool servers by name, as `--mcp-config` takes them. None in this version.
    public var mcpServers: [String: JSONValue] = [:]

    public init(model: String, session: UUID, resume: Bool, webSearch: Bool, mcpServers: [String: JSONValue] = [:]) {
        self.model = model
        self.session = session
        self.resume = resume
        self.webSearch = webSearch
        self.mcpServers = mcpServers
    }

    static let systemPrompt = AgentText.systemPrompt
    /// Added to the environment of the chat's program. Claude Code reads a file named with "@" in a message and sends it
    /// along, with no tool call that could be refused; this stops everything it attaches by itself.
    static let environment = ["CLAUDE_CODE_DISABLE_ATTACHMENTS": "1"]
    private static let webTools = "WebSearch,WebFetch"

    private static let opening = [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
        "--safe-mode", "--strict-mcp-config",
    ]
    private static let closing = ["--thinking-display", "summarized", "--permission-prompt-tool", "stdio"]

    /// For a check of the limits: slash commands work, so "/usage" is answered by the program itself, and nothing is kept.
    /// No tool and no tool server. The model is the small one, should the program ever ask one after all.
    static let usageArguments = opening + closing
        + ["--tools", "", "--model", "haiku", "--system-prompt", systemPrompt, "--no-session-persistence"]

    public func arguments() -> [String] { arguments(session: session.uuidString.lowercased(), resume: resume) }

    /// With the id the program itself reported, once it has been started.
    func arguments(session: String, resume: Bool) -> [String] {
        var all = Self.opening + ["--disable-slash-commands"] + Self.closing
        all += webSearch ? ["--tools", Self.webTools, "--allowedTools", Self.webTools] : ["--tools", ""]
        all += ["--model", model, "--system-prompt", Self.systemPrompt]
        if !mcpServers.isEmpty {
            all += ["--mcp-config", String(decoding: ClaudeWire.json(.object(["mcpServers": .object(mcpServers)])), as: UTF8.self)]
        }
        return all + [resume ? "--resume" : "--session-id", session]
    }
}

struct ClaudeToolResult: Equatable, Sendable {
    var id: String
    var text: String
    var failed: Bool
}

/// One line from `claude`, as far as a chat needs it.
enum ClaudeLine: Equatable, Sendable {
    enum Part: Equatable, Sendable {
        case text(String)
        case toolUse(id: String, name: String, input: [String: JSONValue])
    }

    /// `system/init`, which comes at the start of every answer.
    case start(session: String, tools: [String])
    case messageStart(id: String)
    case text(String)
    case thinking(String)
    /// A tool call that starts to stream in, before its input is complete.
    case toolBlock(name: String)
    /// A whole message. `synthetic` ones are the program's own words, not the model's.
    case assistant(message: String, synthetic: Bool, parts: [Part], error: String?)
    case toolResults([ClaudeToolResult])
    case permission(request: String, tool: String)
    case otherRequest(request: String)
    /// `limit` is the window the event is about, when it names one and says something of it.
    case rateLimit(rejected: Bool?, type: String? = nil, limit: AgentLimit? = nil)
    case result(failed: Bool, text: String)
    case ignored

    /// True for the lines a turn of the model is made of.
    var isOfATurn: Bool {
        switch self {
        case .start, .messageStart, .text, .thinking, .toolBlock, .assistant, .toolResults, .permission, .result: true
        case .otherRequest, .rateLimit, .ignored: false
        }
    }
}

/// Splits the program's output into lines and reads them.
struct ClaudeLineReader {
    private var lines: AgentLines

    init(lineLimit: Int = NDJSONLineDecoder.maxLineBytes) { lines = AgentLines(lineLimit: lineLimit) }

    /// Throws on a line longer than the limit.
    mutating func append(_ data: Data) throws -> [ClaudeLine] { try lines.append(data).map(ClaudeWire.decode) }
}

/// The lines of `claude -p` with stream-json in and out.
enum ClaudeWire {
    /// Never fails: whatever isn't understood is `ignored`.
    static func decode(_ line: Data) -> ClaudeLine {
        guard let root = JSONValue.parse(line), let type = root["type"]?.stringValue else { return .ignored }
        switch type {
        case "system":
            guard root["subtype"]?.stringValue == "init", let session = root["session_id"]?.stringValue else { return .ignored }
            return .start(session: session, tools: (root["tools"]?.arrayValue ?? []).compactMap(\.stringValue))
        case "stream_event": return streamEvent(root["event"])
        case "assistant": return assistant(root)
        case "user": return user(root)
        case "control_request":
            guard let id = root["request_id"]?.stringValue else { return .ignored }
            guard root["request"]?["subtype"]?.stringValue == "can_use_tool" else { return .otherRequest(request: id) }
            return .permission(request: id, tool: root["request"]?["tool_name"]?.stringValue ?? "")
        case "rate_limit_event":
            let info = root["rate_limit_info"]
            // Nil: a missing or unknown status says neither.
            let rejected: Bool? = switch info?["status"]?.stringValue {
            case "rejected": true
            case "allowed", "allowed_warning": false
            default: nil
            }
            return .rateLimit(rejected: rejected, type: info?["rateLimitType"]?.stringValue, limit: limit(info))
        case "result": return result(root)
        default: return .ignored
        }
    }

    private static func streamEvent(_ event: JSONValue?) -> ClaudeLine {
        switch event?["type"]?.stringValue {
        case "message_start":
            return .messageStart(id: event?["message"]?["id"]?.stringValue ?? "")
        case "content_block_start":
            let block = event?["content_block"]
            guard block?["type"]?.stringValue == "tool_use" else { return .ignored }
            return .toolBlock(name: block?["name"]?.stringValue ?? "")
        case "content_block_delta":
            let delta = event?["delta"]
            switch delta?["type"]?.stringValue {
            case "text_delta": return .text(delta?["text"]?.stringValue ?? "")
            case "thinking_delta": return .thinking(delta?["thinking"]?.stringValue ?? "")
            default: return .ignored
            }
        default: return .ignored
        }
    }

    private static func assistant(_ root: JSONValue) -> ClaudeLine {
        let message = root["message"]
        let parts: [ClaudeLine.Part] = (message?["content"]?.arrayValue ?? []).compactMap { item in
            switch item["type"]?.stringValue {
            case "text": .text(item["text"]?.stringValue ?? "")
            case "tool_use": .toolUse(id: item["id"]?.stringValue ?? "", name: item["name"]?.stringValue ?? "",
                                      input: item["input"]?.objectValue ?? [:])
            default: nil
            }
        }
        return .assistant(message: message?["id"]?.stringValue ?? "", synthetic: message?["model"]?.stringValue == "<synthetic>",
                          parts: parts, error: root["error"]?.stringValue)
    }

    private static func user(_ root: JSONValue) -> ClaudeLine {
        let results: [ClaudeToolResult] = (root["message"]?["content"]?.arrayValue ?? []).compactMap { block in
            guard block["type"]?.stringValue == "tool_result", let id = block["tool_use_id"]?.stringValue else { return nil }
            let content = block["content"]
            let text = content?.stringValue
                ?? (content?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
            return ClaudeToolResult(id: id, text: text, failed: block["is_error"]?.boolValue ?? false)
        }
        return results.isEmpty ? .ignored : .toolResults(results)
    }

    private static func limit(_ info: JSONValue?) -> AgentLimit? {
        let name: String? = switch info?["rateLimitType"]?.stringValue {
        case "five_hour": AgentLimits.name(minutes: 300)
        case "seven_day": AgentLimits.name(minutes: 10080)
        case "seven_day_opus": "Weekly Opus limit"
        case "seven_day_sonnet": "Weekly Sonnet limit"
        default: nil
        }
        var percent: Int?
        var unreadable = false
        let status = info?["status"]?.stringValue
        let allowed = status == "allowed" || status == "allowed_warning"
        if status == "rejected" {
            // Turned down for this window: the program says it is full.
            percent = 100
        } else if let sent = info?["utilization"], sent != .null {
            // The fraction used, 0 through 1.
            if case .number(let used) = sent, used >= 0, used <= 1 { percent = AgentLimits.shown(used * 100) } else { unreadable = true }
        }
        var resetsAt: Date?
        if case .number(let seconds)? = info?["resetsAt"], seconds > 0 { resetsAt = Date(timeIntervalSince1970: seconds) }
        guard let name, percent != nil || resetsAt != nil || unreadable || allowed else { return nil }
        var limit = AgentLimit(name: name, percent: percent, resetsAt: resetsAt)
        limit.percentUnreadable = unreadable
        limit.percentFromRejection = status == "rejected"
        limit.endsRejection = allowed
        return limit
    }

    private static func result(_ root: JSONValue) -> ClaudeLine {
        var text = root["result"]?.stringValue ?? ""
        if text.isEmpty {
            text = (root["errors"]?.arrayValue ?? []).compactMap(\.stringValue)
                .filter { !$0.hasPrefix("[ede_diagnostic]") }.joined(separator: "\n")
        }
        return .result(failed: root["is_error"]?.boolValue ?? false, text: text)
    }

    // MARK: - Limits

    /// What a line of a check of the limits says. The program's own words about the person's use are never read.
    enum Usage: Equatable {
        /// The program's greeting, or a notice that no model is behind: read on.
        case harmless
        /// The local answer of `/usage`.
        case report(UsageReport)
        case done(failed: Bool)
        /// Anything else: a model may have been asked, so the check ends here and is not run again.
        case blocks
    }

    /// Notices the program may send around a command; none of them is the answer.
    private static let notices: Set<String> = [
        "informational", "session_writes_lost", "session_state_changed", "commands_changed", "plugin_install",
        "hook_started", "hook_progress", "hook_response",
    ]

    static func usage(_ line: Data) -> Usage {
        guard let root = JSONValue.parse(line), let type = root["type"]?.stringValue else { return .blocks }
        switch type {
        case "system":
            let subtype = root["subtype"]?.stringValue ?? ""
            if notices.contains(subtype) || subtype == "status" && root["status"] == .null { return .harmless }
            guard subtype == "init" else { return .blocks }
            // A program that doesn't know the command would hand it to a model.
            let commands = root["slash_commands"]?.arrayValue?.compactMap(\.stringValue)
            return commands.map { $0.contains("usage") } == false ? .blocks : .harmless
        case "assistant":
            guard root["local_command_run"]?["command"]?.stringValue == "usage" else { return .blocks }
            return .report(usageReport(root["usage_report"]))
        case "result":
            if case .number(let turns)? = root["num_turns"], turns > 0 { return .blocks }
            return .done(failed: root["is_error"]?.boolValue ?? false)
        default: return .blocks
        }
    }

    /// The command as it stands. A chat's message is kept from being read as one (`AgentText.plain`).
    static let usageCommand = line(.object([
        "type": .string("user"), "parent_tool_use_id": .null,
        "message": .object(["role": .string("user"), "content": .string("/usage")]),
    ]))

    /// What the report of `/usage` holds.
    enum UsageReport: Equatable {
        case unreadable
        /// `rate_limits` is null or missing: Claude Code couldn't get them.
        case absent
        /// No report, as with an API key, or a report that says there are none.
        case noLimits
        case limits([AgentLimit])
    }

    static func usageReport(_ report: JSONValue?) -> UsageReport {
        guard let report else { return .noLimits }
        guard report.objectValue != nil else { return .unreadable }
        let rateLimits = report["rate_limits"] ?? .null
        if rateLimits == .null { return .absent }
        guard rateLimits.objectValue != nil else { return .unreadable }
        let sent = rateLimits["limits"] ?? .null
        if sent == .null { return .noLimits }
        guard let entries = sent.arrayValue else { return .unreadable }
        var limits: [AgentLimit] = []
        for entry in entries {
            guard let name = usageName(entry) else { continue }
            var percent: Int?
            if case .number(let used)? = entry["percent"], used >= 0 { percent = AgentLimits.shown(used) }
            let resetsAt = entry["resets_at"]?.stringValue.flatMap(date)
            guard percent != nil || resetsAt != nil else { continue }
            let limit = AgentLimit(name: name, percent: percent, resetsAt: resetsAt)
            // Two entries for one window: the fuller one.
            guard let at = limits.firstIndex(where: { $0.name == name }) else {
                limits.append(limit)
                continue
            }
            if (percent ?? -1) > (limits[at].percent ?? -1) { limits[at] = limit }
        }
        // A list of which nothing can be read is not an account without limits.
        return limits.isEmpty && !entries.isEmpty ? .unreadable : .limits(limits)
    }

    private static let families = ["Opus", "Sonnet", "Haiku", "Fable"]

    /// The names `rate_limit_event` gives the same windows, so the two merge.
    private static func usageName(_ entry: JSONValue) -> String? {
        switch entry["kind"]?.stringValue {
        case "session": return AgentLimits.name(minutes: 300)
        case "weekly_all": return AgentLimits.name(minutes: 10080)
        case "weekly_scoped":
            // The model's name comes from outside: one line, short.
            let sent = entry["scope"]?["model"]?["display_name"]?.stringValue ?? ""
            let model = VisibleText.spelledLine(sent.trimmingCharacters(in: .whitespaces))
            guard !model.isEmpty else { return nil }
            // One window for a family, however its model is called: the name `rate_limit_event` uses.
            let words = model.lowercased().split { !$0.isLetter }.map(String.init)
            if let family = families.first(where: { words.contains($0.lowercased()) }) { return "Weekly \(family) limit" }
            return "Weekly " + (model.count > 30 ? model.prefix(30) + "\u{2026}" : model) + " limit"
        default: return nil
        }
    }

    private static func date(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle().parse(text))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
    }

    // MARK: - Failures

    static let limitLine = "You've reached your Claude usage limit."

    /// What went wrong, from the program's words (a failed result, or its error output when it ended). A limit shows only
    /// the line that says so, never the rest of the text.
    static func failure(text: String, kind: String?, rateLimited: Bool) -> AgentFailure {
        func plain(_ text: String) -> String { text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'") }
        let words = plain(text)
        func says(_ any: String...) -> Bool { any.contains { words.contains($0) } }
        if says("no conversation found") { return .sessionGone }
        if kind == "authentication_failed"
            || says("not logged in", "please run /login", "failed to authenticate", "invalid api key", "oauth token revoked",
                    "oauth token has expired", "authentication_error") {
            return .notSignedIn
        }
        let saysLimit = text.split(whereSeparator: \.isNewline).first { line in
            let words = plain(String(line))
            return words.contains("you've hit your") || words.contains("usage limit reached")
        }
        if let saysLimit { return .limit(saysLimit.trimmingCharacters(in: .whitespaces)) }
        if kind == "rate_limit" { return .limit(limitLine) }
        if says("unable to connect to api", "connection error", "request timed out", "can't reach the api server", "enotfound",
                "econnrefused", "econnreset", "etimedout", "eai_again") {
            return .offline
        }
        if rateLimited { return .limit(limitLine) }
        return .other(text.isEmpty ? "Claude Code reported an error." : text)
    }

    // MARK: - Lines to the program

    static func userLine(_ message: AgentMessage, priority: String? = nil) -> Data {
        let text = AgentText.plain(message.text)
        var content = JSONValue.string(text)
        if !message.pictures.isEmpty {
            var blocks: [JSONValue] = text.isEmpty ? [] : [.object(["type": .string("text"), "text": .string(text)])]
            blocks += message.pictures.map {
                .object(["type": .string("image"), "source": .object([
                    "type": .string("base64"), "media_type": .string($0.mediaType), "data": .string($0.data.base64EncodedString()),
                ])])
            }
            content = .array(blocks)
        }
        var line: [String: JSONValue] = [
            "type": .string("user"), "parent_tool_use_id": .null,
            "message": .object(["role": .string("user"), "content": content]),
        ]
        if let priority { line["priority"] = .string(priority) }
        return Self.line(.object(line))
    }

    static func interruptLine(request: String) -> Data {
        line(.object(["type": .string("control_request"), "request_id": .string(request),
                      "request": .object(["subtype": .string("interrupt")])]))
    }

    /// The answer to every permission request.
    static func denyLine(request: String) -> Data {
        response(["subtype": .string("success"), "request_id": .string(request), "response": .object([
            "behavior": .string("deny"), "message": .string("Not available in this chat."),
        ])])
    }

    /// The answer to a request Bismuth doesn't handle, so the program never waits for one.
    static func errorLine(request: String) -> Data {
        response(["subtype": .string("error"), "request_id": .string(request), "error": .string("Not supported.")])
    }

    private static func response(_ response: [String: JSONValue]) -> Data {
        line(.object(["type": .string("control_response"), "response": .object(response)]))
    }

    static func json(_ value: JSONValue) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    private static func line(_ value: JSONValue) -> Data { json(value) + Data("\n".utf8) }
}
