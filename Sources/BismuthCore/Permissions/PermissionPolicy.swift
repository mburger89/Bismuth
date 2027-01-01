import Foundation

/// What the user said about one tool.
public enum ToolRule: String, Codable, Sendable { case always, ask, never }

/// Everything the user set about permissions, saved in `permissions.json`.
public struct PermissionSettings: Codable, Sendable, Equatable {
    public var level: PermissionLevel
    /// Rules by tool name.
    public var rules: [String: ToolRule]
    public var scopes: Scopes
    public var searchEngine: SearchEngine
    public var browserDataStoreID: UUID
    /// Tool steps one run may take before it stops; 0 means no limit.
    public var maxToolSteps: Int
    /// Whether web pictures in an answer load as the answer shows them, instead of on a click. Off by default: the
    /// model picks the address, so a prompt-injected page could use it to send out what is in the chat.
    public var autoLoadImages: Bool = false

    public static let defaultMaxToolSteps = 50

    /// The rule key of one MCP tool, by the server and the tool's own name.
    public static func toolRuleKey(server: String, tool: String) -> String { "mcp:\(server)/\(tool)" }
    /// The rule key of a whole MCP server.
    public static func serverRuleKey(_ server: String) -> String { "mcp:\(server)" }

    /// The rule for a spec. A server `never` beats every tool rule; otherwise the tool's own rule beats its server's.
    public func rule(for spec: ToolSpec) -> ToolRule? {
        let server = spec.origin.flatMap { rules[Self.serverRuleKey($0.server)] }
        if server == .never { return .never }
        return rules[spec.ruleKey] ?? server
    }
    public static let stepLimitChoices = [20, 50, 100, 200, 0]

    public init(level: PermissionLevel, rules: [String: ToolRule], scopes: Scopes, searchEngine: SearchEngine,
                browserDataStoreID: UUID, maxToolSteps: Int = PermissionSettings.defaultMaxToolSteps) {
        self.maxToolSteps = maxToolSteps
        self.level = level
        self.rules = rules
        self.scopes = scopes
        self.searchEngine = searchEngine
        self.browserDataStoreID = browserDataStoreID
    }

    /// Keys a file lacks take the defaults, and a rule with a value this build does not know is dropped. A new
    /// `browserDataStoreID` is made only when the key is absent.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        level = try c.decodeIfPresent(PermissionLevel.self, forKey: .level) ?? .askFirst
        let raw = try c.decodeIfPresent([String: String].self, forKey: .rules) ?? [:]
        rules = raw.compactMapValues { ToolRule(rawValue: $0) }
        scopes = try c.decodeIfPresent(Scopes.self, forKey: .scopes)
            ?? .defaults(home: FileManager.default.homeDirectoryForCurrentUser)
        searchEngine = try c.decodeIfPresent(SearchEngine.self, forKey: .searchEngine) ?? .default
        browserDataStoreID = try c.decodeIfPresent(UUID.self, forKey: .browserDataStoreID) ?? UUID()
        maxToolSteps = try c.decodeIfPresent(Int.self, forKey: .maxToolSteps) ?? Self.defaultMaxToolSteps
        autoLoadImages = try c.decodeIfPresent(Bool.self, forKey: .autoLoadImages) ?? false
    }

    /// Ask first, no rules, the default scopes and a fresh browser data store.
    public static func defaults(home: URL) -> PermissionSettings {
        PermissionSettings(level: .askFirst, rules: [:], scopes: .defaults(home: home),
                           searchEngine: .default, browserDataStoreID: UUID())
    }
}

/// What to do with one tool call.
public enum Decision: Equatable {
    case run
    case ask(reason: String?)
    case deny(reason: String)
}

/// Decides which tools the model is offered and what happens to each call it makes.
public enum PermissionPolicy {
    public static let localReason = "Asking because this opens an address on your Mac or local network."
    public static let quotedReason = "Asking because this exact call stands in something this chat read."
    public static let composedReason = "Asking because this chat read local files and the model wrote this address itself."
    public static let outsideServerReason = "Asking because this chat read local files and this server works with outside content."
    public static let shellReason = "Asking once in this chat because it read local files."

    /// `reason` with where a followed link goes: the call itself holds only the link's number.
    public static func naming(_ link: URL, _ reason: String?) -> String {
        var address = link.host ?? ""
        if let port = link.port { address += ":\(port)" }
        address += link.path(percentEncoded: true) + (link.query(percentEncoded: true).map { "?" + $0 } ?? "")
        let shown = address.count > 160 ? address.prefix(160) + "…" : address[...]
        return [reason, "The link goes to \(shown)"].compactMap { $0 }.joined(separator: " ")
    }

    /// The tools the model may see at `level`: none in chat-only, no web or shell tools when that scope is off,
    /// and none the user ruled `never`.
    /// Tools that need vision are offered only when `canSeeImages` is true.
    public static func offeredTools(_ all: [ToolSpec], settings: PermissionSettings, level: PermissionLevel,
                                    canSeeImages: Bool = false) -> [ToolSpec] {
        guard level != .chatOnly else { return [] }
        return all.filter { spec in
            (canSeeImages || !spec.needsVision) && groupDisabledReason(spec.group, scopes: settings.scopes) == nil && settings.rule(for: spec) != .never
        }
    }

    /// The first matching line wins. `tainted` is true while web content is in the history (R19). `readLocalData` is
    /// true when the history holds a files or shell tool result (R20). `opensLocalAddress` is true when the call opens an
    /// address on this Mac or the local network (R21). `quotedCall`: the call stands in something the chat read.
    /// `composedAddress`: the model wrote the address itself; `allowedSite`: the user allowed its host after that question.
    /// `shellAllowedOnce`: the user said yes to the shell question in this chat.
    public static func decide(_ spec: ToolSpec, settings: PermissionSettings, level: PermissionLevel,
                              tainted: Bool, readLocalData: Bool = false, opensLocalAddress: Bool = false,
                              taintedByWeb: Bool = true, quotedCall: Bool = false, composedAddress: Bool = false,
                              allowedSite: Bool = false, shellAllowedOnce: Bool = false) -> Decision {
        if level == .chatOnly { return .deny(reason: "Tools are off in this chat.") }
        if let off = groupDisabledReason(spec.group, scopes: settings.scopes) { return .deny(reason: off) }
        let rule = settings.rule(for: spec)
        if rule == .never {
            if let origin = spec.origin, settings.rules[PermissionSettings.serverRuleKey(origin.server)] == .never {
                return .deny(reason: "Blocked by your rule for the \(origin.server) server.")
            }
            return .deny(reason: "Blocked by your rule for \(spec.name).")
        }
        if level == .fullAccess { return .run }
        if opensLocalAddress {
            return .ask(reason: localReason)
        }
        if quotedCall { return .ask(reason: quotedReason) }
        if composedAddress && readLocalData && !allowedSite { return .ask(reason: composedReason) }
        if tainted && readLocalData && spec.choosesTarget && !allowedSite {
            return .ask(reason: "Asking because this chat read web content and a local file.")
        }
        // An MCP tool the user marked safe still asks once the chat is tainted.
        if tainted && (!spec.isReadOnly || spec.group == .mcp) {
            return .ask(reason: taintedByWeb ? "Asking because this reply read web content."
                : "Asking because this reply read outside content.")
        }
        if readLocalData && spec.origin?.outsideContent == true { return .ask(reason: outsideServerReason) }
        if readLocalData && spec.group == .shell && rule == .always && !shellAllowedOnce { return .ask(reason: shellReason) }
        if rule == .always { return .run }
        if rule == .ask { return .ask(reason: nil) }
        if level == .askFirst { return .ask(reason: nil) }
        return spec.isReadOnly ? .run : .ask(reason: nil)
    }

    private static func groupDisabledReason(_ group: ToolGroup, scopes: Scopes) -> String? {
        switch group {
        case .web: scopes.network ? nil : "Network is off."
        case .shell: scopes.shell ? nil : "Shell is off."
        case .files, .chat, .mcp: nil
        }
    }
}
