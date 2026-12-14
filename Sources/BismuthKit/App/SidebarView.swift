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
        let selection = Binding<UUID?>(get: { app.current?.id }, set: { id in
            if let id { Task { await app.open(id) } }
        })
        VStack(alignment: .leading, spacing: 0) {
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
                        Column { ChatRow(chat: chat, saveFailed: failed.contains(chat.id)).equatable() }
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

    var content: some ElementGroup {
        VStack(alignment: .leading, spacing: Pixels(2)) {
            HStack(spacing: Pixels(4)) {
                Text(verbatim: chat.title).font(size: 13).lineLimit(1)
                if saveFailed {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).foregroundColor(.errorInk)
                        .accessibilityLabel("Not saved")
                        .accessibilityIdentifier("chat-save-warning")
                }
            }
            Text(verbatim: chat.updatedAt.formatted(date: .abbreviated, time: .shortened)).font(size: 11).foregroundColor(.mutedInk)
        }
        .padding(inset(10, 4))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-row-\(chat.id.uuidString)")
    }
}
