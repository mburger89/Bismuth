import Foundation

/// What a push is about. Only these kinds exist; none carries chat text.
enum PushKind: Equatable {
    case approval(chatID: UUID, blockID: String)
    case finished(UUID)
    case stopped(UUID)
    case failed(UUID)

    var chatID: UUID {
        switch self {
        case .approval(let chat, _): chat
        case .finished(let chat), .stopped(let chat), .failed(let chat): chat
        }
    }

    var text: String {
        switch self {
        case .approval: "Bismuth needs your OK"
        case .finished: "Run finished"
        case .stopped: "Run stopped"
        case .failed: "Something went wrong"
        }
    }
}

/// How a reply ended, as far as push cares.
enum ReplyOutcome: Equatable {
    case finished, stoppedByUser, stoppedOther, failed

    /// The one place a run's ending becomes an outcome. A user Stop is `.stoppedByUser`; a model switch, a full context or
    /// the tool-step limit is `.stoppedOther`; an error notice (engine crash, out of memory, a failed reply) is `.failed`.
    /// Nil for a shutdown stop, which never pushes.
    static func map(stopOrigin: ChatSession.StopOrigin?, hitLimit: Bool, endedWithError: Bool) -> ReplyOutcome? {
        switch stopOrigin {
        case .shutdown?: return nil
        case .user?: return .stoppedByUser
        case .modelSwitch?: return .stoppedOther
        case nil: break
        }
        if hitLimit { return .stoppedOther }
        return endedWithError ? .failed : .finished
    }

    /// The push for this ending; nil when it never pushes (a user Stop).
    func pushKind(chatID: UUID) -> PushKind? {
        switch self {
        case .finished: .finished(chatID)
        case .stoppedOther: .stopped(chatID)
        case .failed: .failed(chatID)
        case .stoppedByUser: nil
        }
    }
}

enum PushRules {
    /// Whether to push now. An approval always goes unless a phone has that chat open in the foreground. The rest go when the
    /// run started on a phone or the Mac has been idle for 2 minutes, and no phone app is in the foreground.
    static func shouldSend(_ kind: PushKind, startedFromPhone: Bool, macIdleSeconds: TimeInterval,
                           foregroundPhones: [UUID: UUID?]) -> Bool {
        switch kind {
        case .approval(let chatID, _):
            return !foregroundPhones.values.contains { $0 == chatID }
        case .finished, .stopped, .failed:
            return (startedFromPhone || macIdleSeconds >= 120) && foregroundPhones.isEmpty
        }
    }
}
