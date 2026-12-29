import BismuthCore
import Foundation

/// One titled part of the chat list.
struct ChatGroup: Equatable {
    enum Kind: String, CaseIterable {
        case needsYou, working, idle

        var title: String {
            switch self {
            case .needsYou: "Needs you"
            case .working: "Working"
            case .idle: "Idle"
            }
        }
    }

    var kind: Kind
    var chats: [ChatSummary]
}

enum ChatGroups {
    /// Needs you, Working, Idle, empty groups left out. A chat with no state is idle, and idle chats stay as given (the
    /// store lists them newest first). The others go by when their reply started, newest first: they are saved every few
    /// seconds, and by their dates they would keep trading places under the pointer.
    static func groups(_ chats: [ChatSummary], states: [UUID: ChatRowState], started: [UUID: Date] = [:]) -> [ChatGroup] {
        var parts: [ChatGroup.Kind: [ChatSummary]] = [:]
        for chat in chats {
            let kind: ChatGroup.Kind = switch states[chat.id] ?? .idle {
            case .awaitingApproval: .needsYou
            case .running, .waiting: .working
            case .idle: .idle
            }
            parts[kind, default: []].append(chat)
        }
        for kind in [ChatGroup.Kind.needsYou, .working] {
            parts[kind]?.sort { newer($0, than: $1, started: started) }
        }
        return ChatGroup.Kind.allCases.compactMap { kind in parts[kind].map { ChatGroup(kind: kind, chats: $0) } }
    }

    /// By the reply's start where there is one, else the chat's date; the id settles a tie.
    static func newer(_ a: ChatSummary, than b: ChatSummary, started: [UUID: Date]) -> Bool {
        (started[a.id] ?? a.updatedAt, a.id.uuidString) > (started[b.id] ?? b.updatedAt, b.id.uuidString)
    }
}
