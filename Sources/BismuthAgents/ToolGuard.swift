import BismuthCore

/// What an agent may start in a chat: searching and reading the web. Anything else ends the reply. Claude names its tools,
/// Codex the type of each thing it starts, so its list also has what isn't a tool: the messages and notes of a turn.
public struct ToolGuard: Sendable {
    /// Read by the test that compares the check script with it.
    let allowed: Set<String>

    /// With web search off, no tool at all.
    public init(kind: AgentKind, webSearch: Bool = true) {
        let web: Set<String> = switch kind {
        case .claude: ["WebSearch", "WebFetch"]
        case .codex: ["webSearch"]
        }
        let quiet: Set<String> = switch kind {
        case .claude: []
        case .codex: ["userMessage", "agentMessage", "reasoning", "plan", "contextCompaction"]
        }
        allowed = quiet.union(webSearch ? web : [])
    }

    public func allows(_ tool: String) -> Bool { allowed.contains(tool) }
}
