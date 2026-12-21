import BismuthCore
import Foundation
import MetalUI

/// Search field, New Chat, and the chats newest first. Delete is in each row's context menu. Reads the chat list only, never the log.
struct SidebarView: Component {
    let app: AppModel

    var content: some ElementGroup {
        let app = app
        let search = Binding(get: { app.searchText }, set: { app.searchText = $0 })
        let failed = app.saveFailedChatIDs
        let running = app.runningChatIDs
        let awaiting = app.awaitingApprovalChatIDs
        let selection = Binding<UUID?>(get: { app.current?.id }, set: { id in
            if let id { Task { await app.open(id) } }
        })
        VStack(alignment: .leading, spacing: 0) {
            // Only the banner child reads the update state, so the sidebar does not re-run when it changes.
            if let updates = app.updates { VStack(spacing: 0) { UpdateBanner(model: updates).equatable() }.padding(inset(10, 6)) }
            HStack(spacing: Pixels(6)) {
                TextField("Search chats", text: search)
                    .padding(inset(8, 5))
                    .background(Color.cardFill)
                    .cornerRadius(Pixels(6))
                    .accessibilityIdentifier("chat-search")
                Button { app.newChat() } label: {
                    Image(systemName: "square.and.pencil").font(.system(size: 14)).padding(Pixels(4))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("n")
                .help("New Chat")
                .accessibilityLabel("New Chat")
                .accessibilityIdentifier("new-chat")
                Button { app.openSettingsWindow?() } label: {
                    Image(systemName: "gear").font(.system(size: 14)).padding(Pixels(4))
                }
                .buttonStyle(.plain)
                .help("Settings")
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("open-settings")
            }
            .padding(inset(10, 10))
            if app.chatList.isEmpty {
                Text(verbatim: app.searchText.isEmpty ? "No chats yet." : "No matching chats.")
                    .font(size: 12).foregroundColor(.mutedInk)
                    .padding(inset(12, 6))
                    .accessibilityIdentifier("chat-list-empty")
                Spacer()
            } else {
                ScrollView {
                    List(app.chatList, selection: selection, rowHeight: Pixels(48)) { chat in
                        let state = ChatRowState(chat.id, running: running, awaitingApproval: awaiting)
                        Column {
                            ChatRow(chat: chat, saveFailed: failed.contains(chat.id), state: state,
                                    stop: { app.stopReply(in: chat.id) }).equatable()
                        }
                    }
                    .contextMenu(forSelectionType: UUID.self) { ids in
                        Button("Delete", role: .destructive) {
                            for id in ids { Task { await app.delete(id) } }
                        }
                        .accessibilityIdentifier("chat-delete")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !failed.isEmpty {
                Text(verbatim: "A chat couldn\u{2019}t be saved \u{2014} it\u{2019}s still open. Check disk space.")
                    .font(size: 11).foregroundColor(.errorInk)
                    .padding(inset(12, 4))
                    .accessibilityIdentifier("save-failed-footer")
            }
            if app.unreadableChatCount > 0 {
                Text(verbatim: Self.unreadableText(app.unreadableChatCount))
                    .font(size: 11).foregroundColor(.mutedInk)
                    .padding(inset(12, 6))
                    .accessibilityIdentifier("unreadable-chats")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension SidebarView {
    static func unreadableText(_ count: Int) -> String {
        "\(count) \(count == 1 ? "chat" : "chats") couldn't be read \u{2014} kept on disk"
    }
}

struct ChatRow: Component, Equatable {
    let chat: ChatSummary
    var saveFailed = false
    var state: ChatRowState = .idle
    /// Stops this chat's reply; not part of equality (it always does the same thing for the same chat).
    var stop: @MainActor () -> Void = {}
    /// `.increased` on the selected row, whose fill is the accent: in the light scheme every part of the row is then white (`ink`), because the
    /// red and the muted grey are made for the plain list fill and unreadable on the accent.
    @Environment(\.backgroundProminence) var prominence
    @Environment(\.colorScheme) var scheme

    nonisolated static func == (a: ChatRow, b: ChatRow) -> Bool {
        a.chat == b.chat && a.saveFailed == b.saveFailed && a.state == b.state
    }

    enum Role { case title, date, state, stop }

    /// The colour of one part of the row; nil keeps the colour it inherits. On the selected row's strong accent fill the light
    /// scheme draws everything in white, as macOS does; the dark scheme (light text on a lighter blue) is left as it is. An
    /// unselected row keeps the grey date and the red or grey state.
    nonisolated static func ink(_ role: Role, state: ChatRowState, selected: Bool, scheme: ColorScheme) -> Color? {
        if selected { return scheme == .light ? .white : nil }
        switch role {
        case .date: return .mutedInk
        case .state: return state == .awaitingApproval ? .errorInk : .mutedInk
        case .title, .stop: return nil
        }
    }

    var content: some ElementGroup {
        let selected = prominence == .increased
        let stateText = state == .awaitingApproval ? "Needs OK" : "Running"
        let state = state, scheme = scheme
        let title = Self.ink(.title, state: state, selected: selected, scheme: scheme)
        let date = Self.ink(.date, state: state, selected: selected, scheme: scheme)
        let word = Self.ink(.state, state: state, selected: selected, scheme: scheme)
        let stopInk = Self.ink(.stop, state: state, selected: selected, scheme: scheme)
        VStack(alignment: .leading, spacing: Pixels(2)) {
            HStack(spacing: Pixels(4)) {
                Text(verbatim: chat.title).font(size: 13).lineLimit(1).foregroundColor(title)
                if state != .idle {
                    Spacer()
                    Text(verbatim: stateText).font(size: 11).fontWeight(state == .awaitingApproval && selected ? .semibold : .regular)
                        .foregroundColor(word)
                        .accessibilityIdentifier("chat-state-\(chat.id.uuidString)")
                    Button { stop() } label: {
                        Image(systemName: "stop.fill").font(.system(size: 10)).padding(Pixels(3)).foregroundColor(stopInk)
                    }
                    .buttonStyle(.plain)
                    .help("Stop")
                    .accessibilityLabel("Stop")
                    .accessibilityIdentifier("chat-stop-\(chat.id.uuidString)")
                }
                if saveFailed {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).foregroundColor(.errorInk)
                        .accessibilityLabel("Not saved")
                        .accessibilityIdentifier("chat-save-warning")
                }
            }
            Text(verbatim: chat.updatedAt.formatted(date: .abbreviated, time: .shortened)).font(size: 11).foregroundColor(date)
        }
        .padding(inset(10, 4))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-row-\(chat.id.uuidString)")
    }
}
