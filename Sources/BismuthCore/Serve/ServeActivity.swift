import Foundation

public enum ServeOutcome: Equatable, Sendable {
    case done
    case cancelledByClient
    case stoppedInBismuth
    case error(code: String)
}

/// One finished API request, as the Serve tab lists it. It holds no request or reply text, only counts and names.
public struct ServeActivityEntry: Sendable, Equatable {
    public var date: Date
    public var client: String
    public var model: String
    public var promptTokens: Int?
    public var outputTokens: Int?
    public var durationMs: Int
    public var outcome: ServeOutcome
    public var loadSeconds: Double?
    /// Prompt tokens the engine had to read again because its cache did not cover them.
    public var rereadTokens: Int?
    /// What the decoder ignored in the request, such as `input item additional_tools`.
    public var skipped: [String]

    public init(date: Date, client: String, model: String, promptTokens: Int?, outputTokens: Int?, durationMs: Int,
                outcome: ServeOutcome, loadSeconds: Double?, rereadTokens: Int?, skipped: [String]) {
        self.date = date
        self.client = client
        self.model = model
        self.promptTokens = promptTokens
        self.outputTokens = outputTokens
        self.durationMs = durationMs
        self.outcome = outcome
        self.loadSeconds = loadSeconds
        self.rereadTokens = rereadTokens
        self.skipped = skipped
    }
}

/// The in-memory log of the last 50 requests, with running totals. Never written to disk.
public struct ServeActivity: Sendable {
    public static let limit = 50

    /// Newest first, at most 50.
    public private(set) var entries: [ServeActivityEntry] = []
    public private(set) var requests = 0
    public private(set) var tokensIn = 0
    public private(set) var tokensOut = 0

    public init() {}

    public mutating func record(_ entry: ServeActivityEntry) {
        entries.insert(entry, at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        requests += 1
        tokensIn += entry.promptTokens ?? 0
        tokensOut += entry.outputTokens ?? 0
    }
}

public enum ServeClientName {
    /// The name the Serve tab shows for a client: a known agent by name, else the user agent's product, else `An app`.
    public static func from(userAgent: String?, originator: String?) -> String {
        let ua = (userAgent ?? "").trimmingCharacters(in: .whitespaces)
        let lowerUA = ua.lowercased()
        let origin = (originator ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if lowerUA.contains("codex") || origin.hasPrefix("codex") { return "Codex" }
        if lowerUA.contains("opencode") || origin.hasPrefix("opencode") { return "OpenCode" }
        if lowerUA.contains("goose") || origin.hasPrefix("goose") { return "Goose" }
        let product = ua.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { $0.split(separator: " ").first.map(String.init) ?? "" } ?? ""
        return product.isEmpty ? "An app" : VisibleText.name(product, atMost: 40)
    }
}
