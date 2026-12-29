import BismuthCore
import Foundation

struct DraftRow {
    var summary: ChatSummary
    /// What a search looks through: all that was typed, else the row's words.
    var text: String
    var id: UUID { summary.id }
}

/// The window's rows for chats with nothing sent but something in them. The terminal and the phone list only saved chats,
/// so they never see these or their text.
extension AppModel {
    /// What the window's list shows: the saved chats and the drafts, newest first.
    var listedChats: [ChatSummary] {
        guard !draftRows.isEmpty else { return chatList }
        let saved = Set(chatList.map(\.id))
        let drafts = draftRows.compactMap { draft -> ChatSummary? in
            guard !saved.contains(draft.id) else { return nil }
            var row = draft.summary
            if !listQuery.isEmpty {
                guard let match = SearchMatch.find(listQuery, in: draft.text) else { return nil }
                row.match = match
            }
            return row
        }
        return (chatList + drafts.map(shownChats.shown)).sorted { ChatGroups.newer($0, than: $1, started: [:]) }
    }

    /// Gives, renews or takes away the row of a chat the window no longer shows. A row keeps its words while its chat is
    /// open, so that typing redraws no list.
    func noteDraftRow(_ session: ChatSession) {
        // A chat being deleted empties on its way out and must not get its row back.
        guard current !== session, !discarded.contains(session.id) else { return }
        let index = draftRows.firstIndex { $0.id == session.id }
        guard let words = session.draftWords else {
            if let index { draftRows.remove(at: index) }
            return
        }
        let typed = session.ui.composer.draft
        let text = typed.contains { !$0.isWhitespace } ? typed : String(words.dropFirst(ChatSession.draftPrefix.count))
        // Left again unchanged, it keeps its place.
        if let index, draftRows[index].summary.preview == words {
            draftRows[index].text = text
            return
        }
        let row = ChatSummary(id: session.id, title: "New chat", updatedAt: Date(), agent: session.agent?.kind, preview: words)
        let draft = DraftRow(summary: row, text: text)
        if let index { draftRows[index] = draft } else { draftRows.append(draft) }
    }
}

extension ChatSession {
    static let draftPrefix = "Draft: "

    /// The second line of a draft's row; nil for a chat that has a message or holds nothing.
    var draftWords: String? {
        guard !log.blocks.contains(where: { if case .user = $0 { true } else { false } }), holdsUnsentInput else { return nil }
        func line(_ text: String?) -> String? {
            let words = (text ?? "").prefix(400).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return words.isEmpty ? nil : String(words.prefix(80))
        }
        let composer = ui.composer
        if let typed = line(composer.draft) { return "\(Self.draftPrefix)\(typed)" }
        let videos = composer.attachments.count(where: { $0.clip != nil }) + composer.pendingAttachments.count(where: \.isVideo)
        let count = composer.attachments.count + composer.pendingAttachments.count
        if count > 0 {
            let kind = videos == 0 ? "picture" : videos == count ? "video" : "attachment"
            return "\(Self.draftPrefix)\(count) \(kind)\(count == 1 ? "" : "s")"
        }
        let card = cardState.current
        let drafted = ui.cardDraftKeys.sorted().compactMap { line(ui.cardDraft($0)) }.first
        let written = [card.goal, card.now, card.next].compactMap { line($0?.text) }.first ?? line(card.plan.first?.text)
        return "\(Self.draftPrefix)\(drafted ?? written ?? "task card")"
    }
}
