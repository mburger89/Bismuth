import Foundation

/// What the `bismuth` command was asked to do.
public enum Command: Equatable, Sendable {
    case attachCurrent
    case chats(json: Bool)
    case open(String)
    case new(String?)
    case delete(String)
    case models(json: Bool)
    case quit
}

public struct UsageError: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

public enum Arguments {
    public static let usage = """
        usage: bismuth                      attach to the current chat
               bismuth chats [--json]       list chats
               bismuth open <n|title>       open a chat by number or title prefix
               bismuth new [message]        start a new chat
               bismuth delete <n|title>     delete a chat
               bismuth models [--json]      list models
               bismuth quit                 quit the Bismuth app

        open, new and delete ask first when they would stop a running chat or delete one. With no terminal to answer
        they refuse; add --yes to go ahead.
        """

    /// What the command line asked for, and whether `--yes` answered the "are you sure" questions in advance.
    public struct Invocation: Equatable, Sendable {
        public var command: Command
        public var assumeYes: Bool
    }

    /// `args` is the command line without the program name.
    public static func parse(_ args: [String]) -> Result<Command, UsageError> {
        parseInvocation(args).map(\.command)
    }

    public static func parseInvocation(_ args: [String]) -> Result<Invocation, UsageError> {
        guard let first = args.first else { return .success(Invocation(command: .attachCurrent, assumeYes: false)) }
        var rest = Array(args.dropFirst())
        var yes = false
        switch first {
        case "open", "delete":
            // `--yes` may stand anywhere; a chat title never is one.
            yes = rest.contains("--yes")
            rest.removeAll { $0 == "--yes" }
        case "new":
            // Only before the message: a message may say "--yes" itself.
            while rest.first == "--yes" {
                yes = true
                rest.removeFirst()
            }
        default:
            break
        }
        let command: Command
        switch first {
        case "chats", "models":
            guard rest.allSatisfy({ $0 == "--json" }), rest.count <= 1 else { return .failure(UsageError(usage)) }
            command = first == "chats" ? .chats(json: !rest.isEmpty) : .models(json: !rest.isEmpty)
        case "open", "delete":
            let target = rest.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            if target.isEmpty { return .failure(UsageError(usage)) }
            command = first == "open" ? .open(target) : .delete(target)
        case "new":
            let message = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            command = .new(message.isEmpty ? nil : message)
        case "quit":
            guard rest.isEmpty else { return .failure(UsageError(usage)) }
            command = .quit
        default:
            return .failure(UsageError(usage))
        }
        return .success(Invocation(command: command, assumeYes: yes))
    }
}
