import BismuthCore
import Foundation

/// The numbered chat and model lists.
public enum ListRenderer {
    /// `paused` is a chat known to wait for a person with nothing to approve. The list's rows don't say which do, so
    /// only the chat the terminal is attached to can be named.
    public static func chats(_ chats: [RemoteChat], width: Int, style: Style, now: Date, paused: UUID? = nil) -> [String] {
        if chats.isEmpty { return [style.apply(.dim, to: "No chats yet.")] }
        let width = max(Wrap.minimumWidth, width)
        let digits = String(chats.count).count
        var lines: [String] = []
        for (index, chat) in chats.enumerated() {
            let number = String(index + 1)
            let lead = (chat.isCurrent ? "* " : "  ") + String(repeating: " ", count: digits - number.count) + number + "  "
            let (state, attrs) = stateText(chat, now: now, paused: chat.id == paused)
            let title = Wrap.sanitizedLine(chat.title)
            let room = width - displayWidth(lead) - displayWidth(state) - 2
            if room >= 8 {
                let shown = Wrap.truncated(title, to: room)
                let pad = String(repeating: " ", count: room - displayWidth(shown) + 2)
                lines.append(lead + shown + pad + style.apply(attrs.union(.dim), to: state))
            } else {
                let hang = String(repeating: " ", count: displayWidth(lead))
                lines.append(lead + Wrap.truncated(title, to: width - displayWidth(lead)))
                lines.append(hang + style.apply(attrs.union(.dim), to: Wrap.truncated(state, to: width - displayWidth(hang))))
            }
        }
        return lines
    }

    public static func models(_ models: RemoteModels, width: Int, style: Style) -> [String] {
        let width = max(Wrap.minimumWidth, width)
        let digits = String(models.rows.count).count
        var lines: [String] = []
        for (index, row) in models.rows.enumerated() {
            let number = String(index + 1)
            let lead = (row.isLoaded ? "* " : "  ") + String(repeating: " ", count: digits - number.count) + number + "  "
            var text = Wrap.sanitizedLine(row.name)
            if let badge = row.badge { text += "  [\(Wrap.sanitizedLine(badge))]" }
            if let reason = row.disabledReason { text += "  (\(Wrap.sanitizedLine(reason)))" }
            let hang = String(repeating: " ", count: displayWidth(lead))
            let words = text.split(separator: " ").map { Wrap.Word(text: String($0), attrs: row.disabledReason == nil ? [] : .dim) }
            lines += Wrap.fill(words, width: width, first: lead, rest: hang, style: style)
        }
        if let load = models.loadLine {
            lines += Wrap.fill(Wrap.sanitizedLine(load).split(separator: " ").map { Wrap.Word(text: String($0), attrs: .dim) },
                               width: width, first: "", rest: "", style: style)
        }
        return lines
    }

    private static func stateText(_ chat: RemoteChat, now: Date, paused: Bool) -> (String, TextAttrs) {
        switch chat.state {
        case .idle: ("idle · " + ago(chat.updatedAt, now: now), [])
        case .generating: ("generating", [])
        case .runningStep(let step, let limit): (limit > 0 ? "running · step \(step)/\(limit)" : "running · step \(step)", [])
        case .awaitingApproval: (paused ? "waiting for you" : "waiting for approval", .yellow)
        case .compacting: ("compacting", [])
        case .saveFailed: ("save failed", .red)
        }
    }

    static func ago(_ date: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        if seconds < 3_600 { return "\(seconds / 60)m ago" }
        if seconds < 86_400 { return "\(seconds / 3_600)h ago" }
        return "\(seconds / 86_400)d ago"
    }
}
