import Foundation

/// What a slash command may do to the chat it is typed in. `ChatSession` conforms; the composer reaches it as
/// `host as? SlashCommandHost`, so a host without it has no commands and its drafts go as messages.
@MainActor
public protocol SlashCommandHost: AnyObject {
    /// The line a command answers with in a chat that has nothing for it; nil where it works.
    var unavailableLine: String? { get }
    /// Compacts the chat now. Returns the line to show when nothing was done, nil when it ran.
    func compact(hint: String?) -> String?
    /// Opens the task card panel.
    func openTask()
    func clearTask()
    func newChat()
    /// Switches to the best model matching `name`, or opens the model picker when there is no name. Returns the line to
    /// show when nothing matched, nil otherwise.
    func switchModel(matching name: String?) -> String?
}

extension SlashCommandHost {
    public var unavailableLine: String? { nil }
}

/// One command: its name (without the `/`), its line in the list, and what it does. `run` returns a line to show, or nil.
public struct SlashCommand: Sendable {
    public let name: String
    public let help: String
    public let takesArgument: Bool
    public let run: @MainActor (String?, any SlashCommandHost) -> String?

    public init(name: String, help: String, takesArgument: Bool = false,
                run: @escaping @MainActor (String?, any SlashCommandHost) -> String?) {
        self.name = name
        self.help = help
        self.takesArgument = takesArgument
        self.run = run
    }
}

/// The commands the composer knows, in list order. The skills stage adds its own through `init`.
public struct SlashCommandRegistry: Sendable {
    public let commands: [SlashCommand]

    public init(_ commands: [SlashCommand]) { self.commands = commands }

    public func command(named name: String) -> SlashCommand? { commands.first { $0.name == name } }

    /// The commands whose name starts with `prefix` (everything for an empty prefix), in list order.
    public func matches(prefix: String) -> [SlashCommand] {
        prefix.isEmpty ? commands : commands.filter { $0.name.hasPrefix(prefix) }
    }

    public static let standard = SlashCommandRegistry([
        SlashCommand(name: "compact", help: "Compact the chat now", takesArgument: true) { argument, host in
            host.compact(hint: argument)
        },
        SlashCommand(name: "new", help: "Start a new chat") { _, host in host.newChat(); return nil },
        SlashCommand(name: "model", help: "Switch model, or open the picker", takesArgument: true) { argument, host in
            host.switchModel(matching: argument)
        },
        SlashCommand(name: "task", help: "Open the task card") { _, host in
            if let line = host.unavailableLine { return line }
            host.openTask()
            return nil
        },
        SlashCommand(name: "clear-task", help: "Empty the task card") { _, host in
            if let line = host.unavailableLine { return line }
            host.clearTask()
            return nil
        },
    ])
}

/// What a draft is: a command to run in the app, or a message for the model.
public enum SlashParse: Equatable {
    case command(name: String, argument: String?)
    case message(String)

    /// A leading `//` sends a literal `/`. A leading `/` whose first word is exactly a known name is a command, with the
    /// trimmed single-line rest as its argument. Anything else (a path, `/COMPACT`) is a message as written.
    public static func parse(_ draft: String, registry: SlashCommandRegistry) -> SlashParse {
        guard draft.hasPrefix("/") else { return .message(draft) }
        if draft.hasPrefix("//") { return .message(String(draft.dropFirst())) }
        let body = draft.dropFirst()
        let end = body.firstIndex(where: \.isWhitespace) ?? body.endIndex
        let name = String(body[..<end])
        guard let command = registry.command(named: name) else { return .message(draft) }
        let rest = body[end...].trimmingCharacters(in: .whitespacesAndNewlines)
        // Text a command cannot take (any for a command without an argument, more than one line for the rest) means the
        // draft was meant for the model: it goes as written, never lost.
        if !rest.isEmpty, !command.takesArgument || rest.contains(where: \.isNewline) { return .message(draft) }
        return .command(name: name, argument: rest.isEmpty ? nil : rest)
    }
}
