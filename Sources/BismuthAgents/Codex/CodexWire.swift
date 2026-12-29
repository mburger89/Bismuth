import BismuthCore
import Foundation

/// One line from `codex app-server`: JSON-RPC without the "jsonrpc" field.
enum CodexLine: Equatable, Sendable {
    /// The answer to one of Bismuth's requests.
    case response(id: Int, result: JSONValue, error: String?)
    case request(id: JSONValue)
    case notification(method: String, params: JSONValue)
    case ignored
}

/// One window of a rate limit as Codex sends it. A field it doesn't send is nil.
struct CodexWindow: Equatable, Sendable {
    var percent: Int?
    var minutes: Int?
    var resetsAt: Date?
    /// `usedPercent` was sent and can't be read.
    var percentUnreadable = false

    mutating func merge(_ update: CodexWindow, now: Date) {
        // What was known belonged to the old length.
        if let old = AgentLimits.name(minutes: minutes), let new = AgentLimits.name(minutes: update.minutes), old != new {
            (percent, resetsAt) = (nil, nil)
        }
        (percent, resetsAt) = AgentLimits.carried((percent, resetsAt), percent: update.percent,
                                                  unreadable: update.percentUnreadable, resetsAt: update.resetsAt, now: now)
        minutes = update.minutes ?? minutes
        percentUnreadable = false
    }

    /// Nil without a length to name it by, or with nothing to say.
    var limit: AgentLimit? {
        guard let name = AgentLimits.name(minutes: minutes), percent != nil || resetsAt != nil else { return nil }
        return AgentLimit(name: name, percent: percent, resetsAt: resetsAt)
    }
}

struct CodexLimitSnapshot: Equatable, Sendable {
    /// Which of the account's limits these are; Codex may report others for single models.
    var id: String?
    var primary: CodexWindow?
    var secondary: CodexWindow?

    var limits: [AgentLimit] { [primary?.limit, secondary?.limit].compactMap(\.self) }

    /// Takes in a sparse update. Returns what it said of the windows it named, without what was known before (that may
    /// be older than what others know), and the names no window goes by any more.
    mutating func merge(_ update: CodexLimitSnapshot, now: Date = Date()) -> (changed: [AgentLimit], removed: [String]) {
        guard update.id == nil || update.id == (id ?? "codex") else { return ([], []) }
        var changed: [AgentLimit] = []
        var old: [String] = []
        for slot in [\CodexLimitSnapshot.primary, \.secondary] {
            guard let new = update[keyPath: slot] else { continue }
            var window = self[keyPath: slot] ?? CodexWindow()
            if let name = AgentLimits.name(minutes: window.minutes) { old.append(name) }
            window.merge(new, now: now)
            self[keyPath: slot] = window
            guard let name = AgentLimits.name(minutes: window.minutes) else { continue }
            var limit = AgentLimit(name: name, percent: new.percent, resetsAt: new.resetsAt)
            limit.percentUnreadable = new.percentUnreadable
            changed.append(limit)
        }
        let names = [primary, secondary].compactMap { AgentLimits.name(minutes: $0?.minutes) }
        return (changed, old.filter { !names.contains($0) })
    }
}

/// The protocol of `codex app-server`, as far as a chat needs it. `codex app-server generate-json-schema` prints its types.
enum CodexWire {
    /// Never fails: whatever isn't understood is `ignored`.
    static func decode(_ line: Data) -> CodexLine {
        guard let root = JSONValue.parse(line) else { return .ignored }
        if let method = root["method"]?.stringValue {
            if let id = root["id"], id != .null { return .request(id: id) }
            return .notification(method: method, params: root["params"] ?? .null)
        }
        guard case .number(let number)? = root["id"], let id = Int(exactly: number) else { return .ignored }
        let error = root["error"].map { $0["message"]?.stringValue ?? "" }
        return .response(id: id, result: root["result"] ?? .null, error: error)
    }

    // MARK: - Lines to the program

    static func requestLine(id: Int, method: String, params: [String: JSONValue]) -> Data {
        line(["id": .number(Double(id)), "method": .string(method), "params": .object(params)])
    }

    static func notificationLine(method: String) -> Data { line(["method": .string(method)]) }

    /// The answer to every request from the program.
    static func refusalLine(id: JSONValue) -> Data {
        line(["id": id, "error": .object(["code": .number(-32601), "message": .string("Not available in this chat.")])])
    }

    private static func line(_ fields: [String: JSONValue]) -> Data { ClaudeWire.json(.object(fields)) + Data("\n".utf8) }

    /// What `thread/start` and `thread/resume` share. Nothing Codex does is ever asked about, and it may not write. The
    /// system prompt is added to Codex's own instructions, which say how its tools work, rather than replacing them.
    static func threadParams(model: String?, folder: String) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "cwd": .string(folder), "approvalPolicy": .string("never"), "sandbox": .string("read-only"),
            "developerInstructions": .string(AgentText.systemPrompt),
        ]
        if let model { params["model"] = .string(model) }
        return params
    }

    /// The names in the answer to `skills/list`; nil when it can't be read as a list of them, or says nothing about the
    /// folder asked about.
    static func skillNames(_ result: JSONValue) -> [String]? {
        guard let folders = result["data"]?.arrayValue, !folders.isEmpty else { return nil }
        var names: [String] = []
        for folder in folders {
            guard let skills = folder["skills"]?.arrayValue else { return nil }
            for skill in skills {
                guard let name = skill["name"]?.stringValue else { return nil }
                if !names.contains(name) { names.append(name) }
            }
        }
        return names
    }

    /// The thread's settings that switch these skills off. "$name" in a message puts a skill's file in front of the model,
    /// with no item to show for it, and there is no one switch for all of them.
    static func skillsOff(_ names: [String]) -> JSONValue {
        .object(["skills.config": .array(names.map { .object(["name": .string($0), "enabled": .bool(false)]) })])
    }

    /// A message as `turn/start` and `turn/steer` take it. The text goes as it is: the app server has no "/" commands.
    static func input(_ message: AgentMessage) -> JSONValue {
        var items: [JSONValue] = []
        if !message.text.isEmpty { items.append(.object(["type": .string("text"), "text": .string(message.text)])) }
        items += message.pictures.map {
            .object(["type": .string("image"),
                     "url": .string("data:\($0.mediaType);base64,\($0.data.base64EncodedString())")])
        }
        return .array(items)
    }

    // MARK: - From the program

    /// The models of one page of `model/list`, without the hidden ones.
    static func models(_ result: JSONValue) -> [AgentModel] {
        (result["data"]?.arrayValue ?? []).compactMap { entry in
            guard entry["hidden"]?.boolValue != true, let id = entry["model"]?.stringValue else { return nil }
            return AgentModel(id: id, name: entry["displayName"]?.stringValue ?? id)
        }
    }

    /// What a `webSearch` item looked for: the query, or the address it opened.
    static func query(_ item: JSONValue) -> String {
        [item["query"], item["action"]?["query"], item["action"]?["url"]].lazy
            .compactMap { $0?.stringValue }.first { !$0.isEmpty } ?? ""
    }

    /// The results are opaque to the protocol; their titles and addresses are shown.
    static func results(_ item: JSONValue) -> String {
        (item["results"]?.arrayValue ?? []).flatMap { [$0["title"]?.stringValue, $0["url"]?.stringValue].compactMap(\.self) }
            .joined(separator: "\n")
    }

    // MARK: - Limits

    /// Whether an error of `account/rateLimits/read` says the account has none, as with an API key. Every other one, such
    /// as "failed to fetch codex rate limits", only says that it couldn't tell.
    static func saysNoLimits(_ error: String) -> Bool {
        error.lowercased().contains("authentication required to read rate limits")
    }

    /// The `rateLimits` snapshot of an answer or an update; nil when there is none.
    static func limits(_ value: JSONValue?) -> CodexLimitSnapshot? {
        guard let value, value.objectValue != nil else { return nil }
        func number(_ value: JSONValue?) -> Double? {
            guard case .number(let number)? = value, number.isFinite, number >= 0 else { return nil }
            return number
        }
        func window(_ value: JSONValue?) -> CodexWindow? {
            guard let value, value.objectValue != nil else { return nil }
            let used = number(value["usedPercent"])
            return CodexWindow(percent: used.map(AgentLimits.shown),
                               minutes: number(value["windowDurationMins"]).flatMap { Int(exactly: $0) },
                               resetsAt: number(value["resetsAt"]).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil },
                               percentUnreadable: used == nil && (value["usedPercent"] ?? .null) != .null)
        }
        return CodexLimitSnapshot(id: value["limitId"]?.stringValue, primary: window(value["primary"]),
                                  secondary: window(value["secondary"]))
    }

    /// The snapshot of a full answer. Nil when it can't be read: none there, or a window that can't be named. That is a
    /// failed check, not an account without limits.
    static func fullLimits(_ value: JSONValue?) -> CodexLimitSnapshot? {
        guard let snapshot = limits(value) else { return nil }
        for (key, window) in [("primary", snapshot.primary), ("secondary", snapshot.secondary)]
            where (value?[key] ?? .null) != .null && AgentLimits.name(minutes: window?.minutes) == nil {
            return nil
        }
        return snapshot
    }

    // MARK: - Failures

    static let unknownFailure = "Codex reported an error."

    /// What went wrong, from an error of a turn or of a request. `info` is its `codexErrorInfo`: a name, or an object named
    /// by its one key.
    static func failure(message: String, info: JSONValue? = nil, details: String? = nil) -> AgentFailure {
        let kind = info?.stringValue ?? info?.objectValue?.keys.first ?? ""
        var status: Int?
        if case .number(let code)? = info?[kind]?["httpStatusCode"] { status = Int(exactly: code) }
        let words = (message + " " + (details ?? "")).lowercased()
        if words.contains("no rollout found") || words.contains("invalid session id") || words.contains("thread not found") {
            return .sessionGone
        }
        if kind == "unauthorized" || status == 401 || words.contains("not logged in") { return .notSignedIn }
        if ["usageLimitExceeded", "rateLimitExceeded", "sessionBudgetExceeded"].contains(kind)
            || kind.hasSuffix("SpendLimitExceeded") {
            return .limit(message.isEmpty ? unknownFailure : message)
        }
        if status == nil, lostConnection(words) { return .offline }
        return .other(message.isEmpty ? unknownFailure : message)
    }

    /// True for the words Codex has for a server it can't reach (seen, not in the schema).
    static func lostConnection(_ words: String) -> Bool {
        let words = words.lowercased()
        return words.contains("connection failed") || words.contains("waiting for network")
            || words.contains("error sending request")
    }
}
