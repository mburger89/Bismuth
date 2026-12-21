import BismuthCore
import Foundation

/// The `/` commands the terminal handles itself. Everything else, including an unknown `/word`, goes to the server.
enum LocalCommand: Equatable {
    case approve, always, deny
    case stop, rerun
    case continueReply
    case edit(String?)
    case thinking(Bool)
    case showThinking(Bool)
    case show(Int)
    case more
    case attach(String)
    case chats
    case open(String)
    case new(String?)
    case delete(String?)
    case goal(String)
    case plan([String])
    case now(String)
    case next(String)
    case undoClear
    case queue
    case steer(Int?)
    case drop(Int?)
    case pull(Int?)
    /// `/model` alone (print the numbered list) or `/model N` (pick from the list last printed); a name goes to the
    /// server like any other command.
    case model(Int?)
    case exit
    case help
    /// A known command with a missing or bad argument: say how, and send nothing.
    case usage(String)
}

enum LocalCommands {
    /// Matches the exact first word only, so `/approvex` and `/stopping` are messages.
    static func parse(_ line: String) -> LocalCommand? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("/") else { return nil }
        let word: String
        let argument: String
        if let space = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            word = String(trimmed[..<space])
            argument = trimmed[space...].trimmingCharacters(in: .whitespaces)
        } else {
            word = trimmed
            argument = ""
        }
        switch word {
        case "/approve", "/a": return .approve
        case "/always": return .always
        case "/deny", "/d": return .deny
        case "/stop": return .stop
        case "/rerun": return .rerun
        case "/continue": return .continueReply
        case "/edit": return .edit(argument.isEmpty ? nil : argument)
        case "/thinking":
            switch argument {
            case "on": return .thinking(true)
            case "off": return .thinking(false)
            case "show": return .showThinking(true)
            case "hide": return .showThinking(false)
            default: return .usage("Use /thinking on, off, show or hide.")
            }
        case "/show": return Int(argument).map(LocalCommand.show) ?? .usage("Use /show <step number>.")
        case "/more": return .more
        case "/attach": return argument.isEmpty ? .usage("Use /attach <path to an image or video>.") : .attach(argument)
        case "/chats": return .chats
        case "/open": return argument.isEmpty ? .usage("Use /open <number or title>. /chats lists them.") : .open(argument)
        case "/new": return .new(argument.isEmpty ? nil : argument)
        case "/delete":
            return argument.isEmpty ? .delete(nil) : .delete(argument)
        case "/goal": return argument.isEmpty ? .usage("Use /goal <text>.") : .goal(argument)
        case "/now": return argument.isEmpty ? .usage("Use /now <text>.") : .now(argument)
        case "/next": return argument.isEmpty ? .usage("Use /next <text>.") : .next(argument)
        case "/plan":
            let steps = argument.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return steps.isEmpty ? .usage("Use /plan <step>; <step>; … (one step per semicolon).") : .plan(steps)
        case "/undo-clear": return .undoClear
        case "/queue": return .queue
        case "/steer": return optionalNumber(argument).map(LocalCommand.steer) ?? .usage("Use /steer [n].")
        case "/drop": return optionalNumber(argument).map(LocalCommand.drop) ?? .usage("Use /drop [n].")
        case "/pull": return optionalNumber(argument).map(LocalCommand.pull) ?? .usage("Use /pull [n].")
        case "/model":
            if argument.isEmpty { return .model(nil) }
            return Int(argument).map { .model($0) }
        case "/exit": return .exit
        case "/help": return .help
        default: return nil
        }
    }

    /// No argument gives `.some(nil)`, a number gives `.some(n)`, anything else gives `nil`.
    private static func optionalNumber(_ argument: String) -> Int?? {
        if argument.isEmpty { return .some(nil) }
        return Int(argument).map { .some($0) }
    }

    /// One command as `/help` shows it. The names are what `parse` accepts, so a test keeps the two in step.
    struct Entry {
        var names: [String]
        var argument: String
        var help: String

        var usage: String {
            var text = names[0] + (argument.isEmpty ? "" : " " + argument)
            if names.count > 1 { text += " (" + names.dropFirst().joined(separator: ", ") + ")" }
            return text
        }
    }

    /// Every command this terminal handles itself. `/help` is generated from this list.
    static let catalog: [Entry] = [
        Entry(names: ["/approve", "/a"], argument: "", help: "approve the tool waiting for approval"),
        Entry(names: ["/always"], argument: "", help: "approve it, and stop asking for this tool"),
        Entry(names: ["/deny", "/d"], argument: "", help: "deny it"),
        Entry(names: ["/stop"], argument: "", help: "stop the reply"),
        Entry(names: ["/continue"], argument: "", help: "resume a reply paused for repeating itself"),
        Entry(names: ["/rerun"], argument: "", help: "run the last message again"),
        Entry(names: ["/edit"], argument: "<text>", help: "replace your last message"),
        Entry(names: ["/thinking"], argument: "on|off", help: "the model thinks, or not"),
        Entry(names: ["/thinking"], argument: "show|hide", help: "show the thinking text here, or a count"),
        Entry(names: ["/show"], argument: "N", help: "the full result of step N"),
        Entry(names: ["/more"], argument: "", help: "earlier messages"),
        Entry(names: ["/attach"], argument: "<path>", help: "add an image or video to your next message"),
        Entry(names: ["/chats"], argument: "", help: "list chats, numbered"),
        Entry(names: ["/open"], argument: "<n|title>", help: "switch to a chat"),
        Entry(names: ["/new"], argument: "[message]", help: "start a new chat"),
        Entry(names: ["/delete"], argument: "[n|title]", help: "delete this chat, or chat n; asks first"),
        Entry(names: ["/goal"], argument: "<text>", help: "set the task card's goal"),
        Entry(names: ["/plan"], argument: "<step>; <step>", help: "set the plan, one step per semicolon"),
        Entry(names: ["/now"], argument: "<text>", help: "set what is being done now"),
        Entry(names: ["/next"], argument: "<text>", help: "set what comes next"),
        Entry(names: ["/undo-clear"], argument: "", help: "bring back the card that /clear-task emptied"),
        Entry(names: ["/queue"], argument: "", help: "list the messages waiting to be sent"),
        Entry(names: ["/steer"], argument: "[n]", help: "send queued message n now (the oldest), steering the reply"),
        Entry(names: ["/drop"], argument: "[n]", help: "delete queued message n (the newest)"),
        Entry(names: ["/pull"], argument: "[n]", help: "take queued message n (the newest) back to edit"),
        Entry(names: ["/model"], argument: "[n|name]", help: "list models, numbered; switch by number or name"),
        Entry(names: ["/exit"], argument: "", help: "leave (Bismuth keeps running)"),
        Entry(names: ["/help"], argument: "", help: "this list"),
    ]

    /// The server's command list, then the terminal's own. A server command the terminal handles itself is listed once.
    static func helpLines(server: [RemoteCommandInfo]) -> [String] {
        let local = Set(catalog.flatMap(\.names))
        var lines = ["From Bismuth:"]
        for command in server where !local.contains("/" + command.name) {
            lines.append("  /\(command.name)\(command.takesArgument ? " [text]" : "")   \(command.help)")
        }
        lines.append("In this terminal:")
        let usages = catalog.map(\.usage)
        let pad = (usages.map(\.count).max() ?? 0) + 2
        for (entry, usage) in zip(catalog, usages) {
            lines.append("  " + usage + String(repeating: " ", count: pad - usage.count) + entry.help)
        }
        return lines
    }
}
