import BismuthCore
import Foundation

/// The slash-command host for a terminal. It forwards to the chat like the window's host does, except that what the window
/// shows in a panel or picker is handed back as the command's answer (`pending`) for the terminal to print.
@MainActor
final class RemoteCommandHost: SlashCommandHost {
    /// What a command asked to show instead of doing.
    enum Pending: Equatable {
        case card(TaskCard)
        case models
    }

    private let session: ChatSession
    private(set) var pending: Pending?
    /// Set when the command was refused (not just a line to show).
    private(set) var refusal: String?

    init(session: ChatSession) { self.session = session }

    func compact(hint: String?) -> String? { session.compact(hint: hint) }

    func openTask() { pending = .card(session.cardState.current) }

    func clearTask() { session.clearTask() }

    func newChat() { session.newChat() }

    func switchModel(matching name: String?) -> String? {
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            pending = .models
            return nil
        }
        return switchModel(named: name.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The window's `/model name`, minus its UI: a model that needs a higher GPU limit is not switched to (the window would open
    /// a sheet), and the terminal is told the command to run at the Mac instead.
    private func switchModel(named query: String) -> String? {
        guard let app = session.app else { return nil }
        guard let model = app.bestModelMatch(query) else {
            let wanted = Self.squash(query)
            if !wanted.isEmpty, let blocked = app.models.first(where: { Self.squash($0.displayName).contains(wanted) }),
               let reason = app.row(for: blocked).disabledReason {
                refusal = "\(blocked.displayName): \(reason)"
                return nil
            }
            return "No model matches \u{201C}\(query)\u{201D}."
        }
        if let mb = app.row(for: model).requiredMB {
            return "\(model.displayName) needs a higher GPU limit. On the Mac, run: "
                + LimitPrompt(model: model, requiredMB: mb).command
        }
        let stops = session.isGenerating && app.loadedModelID != model.id
        Task { await app.select(model: model) }
        return stops ? "Stopped the reply to switch to \(model.displayName)." : nil
    }

    private static func squash(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
