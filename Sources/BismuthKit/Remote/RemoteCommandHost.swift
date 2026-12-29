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

    /// Replaces `/new` (a phone's chat is its own, not the window's); nil means the window's.
    private let newChatOverride: (() -> Void)?

    init(session: ChatSession, newChat: (() -> Void)? = nil) {
        self.session = session
        newChatOverride = newChat
    }

    var unavailableLine: String? { session.unavailableLine }

    func compact(hint: String?) -> String? { session.compact(hint: hint) }

    func openTask() { pending = .card(session.cardState.current) }

    func clearTask() { session.clearTask() }

    func newChat() {
        if let newChatOverride { newChatOverride() } else { session.newChat() }
    }

    func switchModel(matching name: String?) -> String? {
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            pending = .models
            return nil
        }
        return switchModel(named: name.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// What a model name resolves to, shared by the terminal's `/model`, a phone's `/model` and its model picker.
    enum ModelResolution {
        case model(ModelEntry)
        /// A line to show.
        case line(String)
        case refused(String)
    }

    /// The model `query` names, or why none can be picked. A model that needs a higher GPU limit is not picked (the window
    /// would open a sheet); the client is told the command to run at the Mac instead.
    static func resolveModel(_ query: String, in app: AppModel) -> ModelResolution {
        guard let model = app.bestModelMatch(query) else {
            let wanted = squash(query)
            if !wanted.isEmpty, let blocked = app.models.first(where: { squash($0.displayName).contains(wanted) }),
               let reason = app.row(for: blocked).disabledReason {
                return .refused("\(blocked.displayName): \(reason)")
            }
            return .line("No model matches \u{201C}\(query)\u{201D}.")
        }
        if let mb = app.row(for: model).requiredMB {
            return .line("\(model.displayName) needs a higher GPU limit. On the Mac, run: "
                + LimitPrompt(model: model, requiredMB: mb).command)
        }
        return .model(model)
    }

    /// The window's `/model name`, minus its UI.
    private func switchModel(named query: String) -> String? {
        guard let app = session.app else { return nil }
        if let line = session.localModelRefusal {
            refusal = line
            return nil
        }
        switch Self.resolveModel(query, in: app) {
        case .refused(let reason):
            refusal = reason
            return nil
        case .line(let line):
            return line
        case .model(let model):
            let stops = session.isGenerating && app.loadedModelID != model.id
            Task { await app.select(model: model) }
            return stops ? "Stopped the reply to switch to \(model.displayName)." : nil
        }
    }

    static func squash(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
