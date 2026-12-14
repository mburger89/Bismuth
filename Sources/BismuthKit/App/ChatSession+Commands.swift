import Foundation

extension ChatSession: SlashCommandHost {
    public func openTask() { ui.cardExpanded = true }

    public func newChat() { app?.newChat() }

    public func switchModel(matching name: String?) -> String? {
        guard let app else { return nil }
        let query = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !query.isEmpty else {
            app.pickerOpen = true
            return nil
        }
        guard let model = app.bestModelMatch(query) else { return "No model matches \u{201C}\(query)\u{201D}." }
        let stops = isGenerating && app.loadedModelID != model.id
        Task { await app.choose(model) }
        return stops ? "Stopped the reply to switch to \(model.displayName)." : nil
    }
}
