import BismuthCore
import Foundation

/// Listing, opening and starting chats.
extension TerminalSession {
    // MARK: - Chats

    func chatList() async throws -> [RemoteChat]? {
        switch try await request(.chats) {
        case .chats(let chats): return chats
        case let reply:
            showReplyContent(reply)
            return nil
        }
    }

    /// When the open chat is running, asks before leaving it; anything but `y` stays.
    func confirmSwitch() async throws -> Bool {
        guard flags.generating else { return true }
        let number = (try await chatList())?.firstIndex(where: { $0.isCurrent }).map { $0 + 1 }
        finishLine()
        return try await confirm("Chat \(number.map(String.init) ?? "This") is still running; switching stops it. Switch?")
    }

    /// Asks `question` with `[y/N]`; only `y` is a yes.
    func confirm(_ question: String) async throws -> Bool {
        finishLine()
        output.write(question + " [y/N] ")
        let answer = try await inputLine()
        return answer?.trimmingCharacters(in: .whitespaces).lowercased() == "y"
    }

    static func isRunning(_ state: RemoteChatState) -> Bool {
        switch state {
        case .generating, .runningStep, .awaitingApproval, .compacting: true
        case .idle, .saveFailed: false
        }
    }

    /// From the shell, `open` and `new` leave the current chat. When it is running, ask (with a terminal), refuse
    /// (without one), or go ahead (`--yes`). Opening the chat that is already open leaves nothing.
    func mayLeaveRunningChat(opening target: String?) async throws -> Bool {
        guard let chats = try await chatList() else { return false }
        guard let index = chats.firstIndex(where: { $0.isCurrent }), Self.isRunning(chats[index].state) else { return true }
        if let target, case .success(let found) = Self.resolve(target, in: chats), found.isCurrent { return true }
        if assumeYes { return true }
        let message = "Chat \(index + 1) is still running; switching stops it."
        if interactive { return try await confirm(message + " Switch?") }
        output.writeError(message + " Run it again with --yes to switch anyway.\n")
        return false
    }

    /// Deletes the chat with this number or title prefix, or the open chat. In the session it always asks. From the shell it
    /// asks with a terminal, refuses without one, and goes ahead with `--yes`. True when the chat is gone.
    func deleteChat(_ target: String?, fromShell: Bool) async throws -> Bool {
        guard let chats = try await chatList() else { return false }
        let chat: RemoteChat
        if let target {
            switch Self.resolve(target, in: chats) {
            case .success(let found): chat = found
            case .failure(let problem):
                reportProblem(problem.message)
                return false
            }
        } else if let open = chats.first(where: { $0.id == chatID }) ?? chats.first(where: { $0.isCurrent }) {
            chat = open
        } else {
            reportProblem("No chat is open.")
            return false
        }
        let number = (chats.firstIndex(where: { $0.id == chat.id }) ?? 0) + 1
        var question = "Delete chat \(number), \"\(Wrap.sanitizedLine(chat.title))\"?"
        if Self.isRunning(chat.state) { question += " It is still running." }
        question += " This can't be undone."
        if !(fromShell && assumeYes) {
            if fromShell, !interactive {
                output.writeError(question + " Run it again with --yes to delete.\n")
                return false
            }
            guard try await confirm(question) else { return false }
        }
        if case .refused(let message) = try await request(.delete(chatID: chat.id)) {
            reportProblem(message)
            return false
        }
        say("Deleted chat \(number).")
        // The open chat is gone; the app has opened a fresh one.
        if !fromShell, chat.id == chatID { try await attach() }
        return true
    }

    /// A line of the terminal's own: on the screen once attached, else on stdout.
    func say(_ line: String) {
        if chatID == nil { output.write(Wrap.sanitizedLine(line) + "\n") } else { printLines([style.apply(.dim, to: Wrap.sanitizedLine(line))]) }
    }

    /// Opens the chat with this number or title prefix; false (after saying why) when there is none.
    func openChat(_ target: String) async throws -> Bool {
        guard let chats = try await chatList() else { return false }
        let chat: RemoteChat
        switch Self.resolve(target, in: chats) {
        case .success(let found): chat = found
        case .failure(let problem):
            reportProblem(problem.message)
            return false
        }
        switch try await request(.open(chatID: chat.id)) {
        case .refused(let message):
            reportProblem(message)
            return false
        default:
            return true
        }
    }

    func newChat() async throws -> Bool {
        if case .refused(let message) = try await request(.newChat) {
            reportProblem(message)
            return false
        }
        return true
    }

    struct Unresolved: Error { let message: String }

    static func resolve(_ target: String, in chats: [RemoteChat]) -> Result<RemoteChat, Unresolved> {
        if let number = Int(target), (1...max(1, chats.count)).contains(number), number <= chats.count {
            return .success(chats[number - 1])
        }
        let prefix = target.lowercased()
        let matches = chats.filter { $0.title.lowercased().hasPrefix(prefix) }
        if matches.count == 1, let only = matches.first { return .success(only) }
        if matches.isEmpty { return .failure(Unresolved(message: "No chat is numbered or titled \"\(target)\".")) }
        return .failure(Unresolved(message: "More than one chat starts with \"\(target)\"; use its number from `bismuth chats`."))
    }

    func reportProblem(_ message: String) {
        if chatID == nil { output.writeError(Wrap.sanitizedLine(message) + "\n") } else { printLines([Wrap.sanitizedLine(message)]) }
    }

    // MARK: - Helpers

    static func absolute(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    func writeJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(value) { output.write(String(decoding: data, as: UTF8.self) + "\n") }
    }
}
