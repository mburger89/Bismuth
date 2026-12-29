import BismuthCore
import Foundation

/// A picture sent with a message.
public struct AgentPicture: Sendable, Equatable {
    public var mediaType: String
    public var data: Data

    public init(mediaType: String, data: Data) {
        self.mediaType = mediaType
        self.data = data
    }
}

/// What the user sends to an agent.
public struct AgentMessage: Sendable, Equatable {
    public var text: String
    public var pictures: [AgentPicture]

    public init(text: String, pictures: [AgentPicture] = []) {
        self.text = text
        self.pictures = pictures
    }
}

public enum AgentEvent: Sendable, Equatable {
    /// The id to resume with; comes before any text.
    case session(String)
    case models([AgentModel])
    case text(String)
    case thinking(String)
    case toolStarted(id: String, name: String, input: [String: JSONValue])
    case toolFinished(id: String, result: String, failed: Bool)
    /// A permission request Bismuth said no to.
    case refused(tool: String)
    case finished
    case stopped
    case failed(AgentFailure)
}

/// Why a reply ended without an answer. `line` is what the chat shows.
public enum AgentFailure: Error, Sendable, Equatable {
    case notInstalled, notSignedIn, sessionGone, offline, notStarting, crashed, silent
    /// The agent's own words about its usage limit, and which limit it is when that is known.
    case limit(String, reached: AgentLimit? = nil)
    case forbiddenTool(String)
    case other(String)

    public func line(_ kind: AgentKind) -> String {
        switch self {
        case .notInstalled: "\(kind.programName) isn't installed. See Settings."
        case .notSignedIn: Self.notSignedInLine(kind)
        case .sessionGone: "\(kind.programName) no longer has this chat. Send again to continue."
        case .offline: "Couldn't reach \(kind.company). Check your connection."
        case .notStarting: "\(kind.programName) isn't starting. macOS may be waiting for you to allow it."
        case .crashed: "\(kind.programName) stopped unexpectedly. Send again to restart it."
        case .silent: "\(kind.name) sent nothing for 10 minutes, so the reply was stopped."
        case .forbiddenTool: "\(kind.name) tried to use a tool that isn't allowed in chats, so the reply was stopped."
        case .limit(let text, let reached): Self.limitLine(reached) ?? text
        case .other(let text): text
        }
    }

    private static func limitLine(_ reached: AgentLimit?) -> String? {
        guard let reached, let resets = reached.resetsAt, resets > Date() else { return nil }
        return "\(reached.name) reached. \(AgentLimits.savedStartsAgain(resets))."
    }

    private static func notSignedInLine(_ kind: AgentKind) -> String {
        switch kind {
        case .claude: "\(kind.programName) isn't signed in. Run `claude auth login` in Terminal."
        case .codex: "\(kind.programName) isn't signed in. Run `codex login` in Terminal."
        }
    }
}

/// One chat's connection to an agent.
public protocol AgentConversation: Actor {
    /// Ends with exactly one of `finished`, `stopped` or `failed`.
    func send(_ message: AgentMessage) -> AsyncStream<AgentEvent>
    /// False when it can't join the running reply.
    func steer(_ message: AgentMessage) async -> Bool
    func stop() async
    /// Ends the program and waits for it (terminate, then kill after 2 s).
    func close() async
}

/// How long a conversation waits.
public struct AgentTiming: Sendable {
    /// The program is closed this long after a reply.
    public var idle: Duration
    /// A reply with nothing from the program for this long is stopped.
    public var silent: Duration
    /// The longest wait for a program's first line.
    public var starting: Duration
    /// After an answer with an added message still open, how long the program may take to start on it.
    public var settle: Duration

    public init(idle: Duration = .seconds(300), silent: Duration = .seconds(600), starting: Duration = .seconds(20),
                settle: Duration = .seconds(2)) {
        self.idle = idle
        self.silent = silent
        self.starting = starting
        self.settle = settle
    }
}

public enum AgentText {
    /// All that Bismuth tells an agent about itself: where its answers are shown.
    static let systemPrompt = "You are chatting with someone in a Mac app. Your answers are shown as Markdown."

    /// The text as Claude Code takes it for text only. It carries out messages that start with "/" after trimming
    /// them, so such a message gets a zero width space in front, which its trimming keeps. Codex's app server has no such
    /// commands and takes the text as it is.
    public static func plain(_ text: String) -> String {
        // U+FEFF is space to the programs, but not to Foundation.
        let space = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
        guard text.unicodeScalars.first(where: { !space.contains($0) }) == "/" else { return text }
        return "\u{200B}" + text
    }
}
