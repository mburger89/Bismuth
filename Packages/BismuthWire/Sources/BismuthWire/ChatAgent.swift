/// The agents a chat can belong to instead of a local model. The raw value is what a chat file stores.
public enum AgentKind: String, Codable, Sendable, CaseIterable {
    case claude, codex

    public var name: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        }
    }

    /// What the user installs and signs in to.
    public var programName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
    }

    /// Who the messages go to.
    public var company: String {
        switch self {
        case .claude: "Anthropic"
        case .codex: "OpenAI"
        }
    }
}

/// A model an agent offers.
public struct AgentModel: Codable, Sendable, Equatable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// The agent a chat belongs to, as the chat file keeps it.
public struct ChatAgent: Codable, Sendable, Equatable {
    public var kind: AgentKind
    /// What the program is asked for, and the name shown for it; both empty when the program chooses.
    public var model: String
    public var modelName: String
    /// The program's own id for the conversation; nil until the first answer.
    public var session: String?

    public init(kind: AgentKind, model: String, modelName: String, session: String? = nil) {
        self.kind = kind
        self.model = model
        self.modelName = modelName
        self.session = session
    }

    /// "Claude Opus", "Codex".
    public var title: String { modelName.isEmpty ? kind.name : "\(kind.name) \(modelName)" }
}
