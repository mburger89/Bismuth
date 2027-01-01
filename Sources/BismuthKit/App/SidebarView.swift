import BismuthCore
import Foundation
import MetalUI

/// One entry of the chat list: a group's heading, which the selection and the arrow keys step over, or a chat.
enum ChatListItem: Identifiable {
    case header(id: String, words: String)
    case chat(ChatSummary)

    /// The list selects a row by its id when that is a `UUID`: a chat's is, a heading's is not.
    var id: AnyHashable {
        switch self {
        case .header(let id, _): id
        case .chat(let chat): chat.id
        }
    }
}

/// The list's entries, made again only when what they are made from changes.
@MainActor
final class ChatListMemo {
    private struct Key: Equatable {
        var chats: [ChatSummary]
        var searched: Bool
        var running: Set<UUID>
        var awaiting: Set<UUID>
        var started: [UUID: Date]
    }
    private var key: Key?
    private var made: [ChatListItem] = []
    private(set) var computations = 0

    func items(_ chats: [ChatSummary], searched: Bool, running: Set<UUID>, awaiting: Set<UUID>,
               started: [UUID: Date]) -> [ChatListItem] {
        let live = running.union(awaiting)
        // Only live chats' starts order anything.
        let next = Key(chats: chats, searched: searched, running: running, awaiting: awaiting,
                       started: started.filter { live.contains($0.key) })
        if next != key {
            key = next
            made = SidebarView.items(chats, searched: searched, running: running, awaiting: awaiting, started: next.started)
            computations += 1
        }
        return made
    }
}

/// The search field when open, the chats in their groups (or what a search found), and Settings at the bottom. Delete and
/// Stop are in each row's context menu. Reads the chat list only, never the log.
struct SidebarView: Component {
    let app: AppModel
    @FocusState private var typing: Bool

    var content: some ElementGroup {
        let app = app
        let search = Binding(get: { app.searchText }, set: { app.searchText = $0 })
        let searching = app.searchOpen || !app.searchText.isEmpty
        let focusRequest = app.searchFocusRequest
        let failed = app.saveFailedChatIDs
        let running = app.runningChatIDs
        let awaiting = app.awaitingApprovalChatIDs
        let _ = app.listDay
        let started = app.replyStartTimes
        let now = Date()
        // Read here, once: each row gets only its own words, so one chat's limit redraws one row.
        let limits = Self.limits(app, now: now)
        let restart = limits.restart
        let listed = app.listedChats
        let items = app.chatListMemo.items(listed, searched: !app.listQuery.isEmpty, running: running,
                                           awaiting: awaiting, started: started)
        let selection = Binding<UUID?>(get: { app.current?.id }, set: { id in
            if let id { Task { await app.open(id) } }
        })
        let typing = $typing
        VStack(alignment: .leading, spacing: 0) {
            // Only the banner child reads the update state, so the sidebar does not re-run when it changes.
            if let updates = app.updates { UpdateBanner(model: updates).equatable() }
            if searching {
                HStack(spacing: Pixels(6)) {
                    Image(systemName: HelpIcon.search.symbol).font(.system(size: 12)).foregroundColor(.mutedInk)
                    TextField("Search chats", text: search)
                        .textFieldStyle(.plain)
                        .focused(typing)
                        .onAppear { typing.wrappedValue = true }
                        .onChange(of: focusRequest) { typing.wrappedValue = true }
                        .accessibilityIdentifier("chat-search")
                    IconButton(.close, help: "Close search", id: "chat-search-close", size: 22, glyph: 9) {
                        app.closeSearch(fromSearchField: typing.wrappedValue)
                    }
                }
                .padding(Edges(top: Pixels(0), right: Pixels(5), bottom: Pixels(0), left: Pixels(10)))
                .frame(height: Pixels(32))
                .background(Color.bubbleFill)
                .cornerRadius(Pixels(8))
                // The whole box is the field, not the line of text in it.
                .onTapGesture { typing.wrappedValue = true }
                .padding(Edges(top: Pixels(10), right: Pixels(8), bottom: Pixels(0), left: Pixels(8)))
            }
            if listed.isEmpty {
                Text(verbatim: app.listQuery.isEmpty ? "No chats yet." : "No matching chats.")
                    .font(size: 12).foregroundColor(.mutedInk)
                    .padding(inset(22, 14))
                    .accessibilityIdentifier("chat-list-empty")
                    .lineSpacing(TextSpacing.small)
                Spacer()
            } else {
                ScrollView {
                    List(selection: selection) {
                        ForEach(items) { item in
                            switch item {
                            case .header(_, let words):
                                ChatGroupHeader(words: words, first: item.id == items.first?.id).equatable()
                            case .chat(let chat):
                                Column {
                                    row(chat, now: now, started: started[chat.id], limit: limits.words[chat.id], failed: failed, running: running, awaiting: awaiting)
                                        .equatable()
                                }
                            }
                        }
                    }
                    .contextMenu(forSelectionType: UUID.self) { ids in
                        if ids.contains(where: { running.contains($0) }) {
                            Button("Stop") {
                                for id in ids { app.stopReply(in: id) }
                            }
                            .accessibilityIdentifier("chat-menu-stop")
                        }
                        Button("Delete", role: .destructive) {
                            for id in ids { Task { await app.delete(id) } }
                        }
                        .accessibilityIdentifier("chat-delete")
                    }
                    // The drawing's first row is 4 points higher than a list puts it (its top inset and lowest row are
                    // fixed). Pulled up inside the scroll view, so the view itself never lies over what is above it.
                    .padding(Edges(top: Pixels(-4), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // A new scroll view, at its top, for each search and when one is closed: the list would otherwise keep the
                // row that was on top, wherever that row is now.
                .id("\(app.searchesClosed) \(app.listQuery)")
            }
            if !failed.isEmpty {
                Text(verbatim: "A chat couldn\u{2019}t be saved \u{2014} it\u{2019}s still open. Check disk space.")
                    .font(size: 11).foregroundColor(.errorInk)
                    .padding(inset(12, 4))
                    .accessibilityIdentifier("save-failed-footer")
                    .lineSpacing(TextSpacing.small)
            }
            if app.unreadableChatCount > 0 {
                Text(verbatim: Self.unreadableText(app.unreadableChatCount))
                    .font(size: 11).foregroundColor(.mutedInk)
                    .padding(inset(12, 6))
                    .accessibilityIdentifier("unreadable-chats")
                    .lineSpacing(TextSpacing.small)
            }
            HStack(spacing: Pixels(0)) {
                IconButton(.settings, id: "open-settings") { app.openSettingsWindow?() }
                Spacer()
            }
            .padding(Edges(top: Pixels(4), right: Pixels(9), bottom: Pixels(8), left: Pixels(9)))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // One sleep until the next limit starts again, so its row stops saying it; no timer.
        .task(id: RestartWake(at: restart, day: app.listDay)) {
            guard let restart else { return }
            try? await Task.sleep(for: .seconds(max(restart.timeIntervalSinceNow, 0) + 1))
            if !Task.isCancelled { app.refreshListTimes() }
        }
        .onKeyPress(.escape) {
            guard searching else { return .ignored }
            // Escape only comes here from the list and its search field.
            app.closeSearch(fromSearchField: true)
            return .handled
        }
    }

    private func row(_ chat: ChatSummary, now: Date, started: Date?, limit: String?, failed: Set<UUID>, running: Set<UUID>, awaiting: Set<UUID>) -> ChatRow {
        let app = app
        let session = running.contains(chat.id) || awaiting.contains(chat.id) ? app.sessionFor(chat.id) : nil
        let state = ChatRowState(chat.id, running: running, awaitingApproval: awaiting)
        // A live chat shows when its reply started: its own date moves with every save.
        let date = state == .idle ? chat.updatedAt : started ?? chat.updatedAt
        return ChatRow(chat: chat, saveFailed: failed.contains(chat.id), state: state,
                       time: ChatRowText.time(date, now: now, calendar: .current, locale: .current),
                       limitReached: limit, searched: !app.listQuery.isEmpty,
                       live: { session.map { app.rowActivity($0) } },
                       stop: { app.stopReply(in: chat.id) })
    }
}

extension SidebarView {
    /// Groups with their headings; a search shows how many it found and then the chats, newest first.
    static func items(_ chats: [ChatSummary], searched: Bool, running: Set<UUID>, awaiting: Set<UUID>,
                      started: [UUID: Date] = [:]) -> [ChatListItem] {
        if searched {
            // Live chats must not move here either.
            var chats = chats
            if !running.isEmpty || !awaiting.isEmpty { chats.sort { ChatGroups.newer($0, than: $1, started: started) } }
            let words = "\(chats.count) \(chats.count == 1 ? "chat" : "chats")"
            return [.header(id: "found", words: words)] + chats.map { .chat($0) }
        }
        var states: [UUID: ChatRowState] = [:]
        for id in running.union(awaiting) { states[id] = ChatRowState(id, running: running, awaitingApproval: awaiting) }
        // The list keeps its top row when rows come above it. Whichever heading is first has one id, so at its top the list
        // stays there and shows a group that has just come above.
        return ChatGroups.groups(chats, states: states, started: started).enumerated().flatMap { index, group in
            [.header(id: index == 0 ? "first" : group.kind.rawValue, words: group.kind.title)] + group.chats.map { .chat($0) }
        }
    }

    /// What each chat whose limit is reached says, and when the first of them starts again.
    static func limits(_ app: AppModel, now: Date) -> (words: [UUID: String], restart: Date?) {
        var words: [UUID: String] = [:]
        var first: Date?
        for (id, reached) in app.agentLimitsReached where app.limitReached(of: id, now: now) != nil {
            let restart = reached.limit.resetsAt
            words[id] = ChatRowText.limitReached(reached.kind, until: restart, now: now, calendar: .current, locale: .current)
            if let restart, restart < (first ?? .distantFuture) { first = restart }
        }
        return (words, first)
    }

    static func unreadableText(_ count: Int) -> String {
        "\(count) \(count == 1 ? "chat" : "chats") couldn't be read \u{2014} kept on disk"
    }
}

struct ChatGroupHeader: Component, Equatable {
    let words: String
    let first: Bool

    var content: some ElementGroup {
        Text(verbatim: words).font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
            .padding(Edges(top: Pixels(0), right: Pixels(0), bottom: Pixels(first ? 7 : 5), left: Pixels(20)))
            // 32 is a list row's least height.
            .frame(height: Pixels(first ? 32 : 42), alignment: .bottomLeading)
            .accessibilityIdentifier("chat-group-\(words)")
    }
}

/// Two lines: the title and time, then what the chat asks, does or said last. A running chat's words come from `live`,
/// read here so that a change redraws this row alone.
struct ChatRow: Component, Equatable {
    let chat: ChatSummary
    var saveFailed = false
    var state: ChatRowState = .idle
    var time = ""
    /// What an agent's chat says while its limit is used up.
    var limitReached: String? = nil
    /// The row is one a search found.
    var searched = false
    /// The running chat's words; not part of equality (observation re-runs the row when they change).
    var live: @MainActor () -> ChatActivity? = { nil }
    /// Stops this chat's reply; not part of equality (it always does the same thing for the same chat).
    var stop: @MainActor () -> Void = {}
    /// `.increased` on the selected row, whose fill is the accent.
    @Environment(\.backgroundProminence) var prominence
    @State var hovered = false

    nonisolated static func == (a: ChatRow, b: ChatRow) -> Bool {
        a.chat == b.chat && a.saveFailed == b.saveFailed && a.state == b.state && a.time == b.time
            && a.limitReached == b.limitReached && a.searched == b.searched
    }

    /// Everything in a row that is drawn in an ink.
    enum Mark: CaseIterable { case title, time, line, asks, failed, progress, working, hand, cloud, warning, stop }

    /// The one place a mark's colour comes from. On the selected row every mark takes the accent's ink, because the others
    /// are made for the plain list and are unreadable on the accent. Nil keeps the text colour.
    nonisolated static func ink(_ mark: Mark, selected: Bool) -> Color? {
        if selected { return .onAccent }
        return switch mark {
        case .title, .stop: nil
        case .time, .line, .progress, .cloud: .mutedInk
        case .asks, .hand: .warnInk
        case .working: .stepCyan
        case .failed, .warning: .errorInk
        }
    }

    var content: some ElementGroup {
        let selected = prominence == .increased
        let activity = state == .idle ? nil : live()
        let state = Self.shown(state, activity)
        let line = ChatRowText.line(state: state, activity: activity, preview: chat.preview, match: chat.match,
                                    saveFailed: saveFailed, limitReached: limitReached)
        let stop = stop, chat = chat, hover = $hovered
        let canStop = state != .idle
        let id = chat.id.uuidString
        HStack(alignment: .top, spacing: Pixels(7)) {
            ZStack {
                mark(state, selected: selected)
            }
            .frame(width: Pixels(14), height: Pixels(14))
            .padding(Edges(top: Pixels(2), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
            VStack(alignment: .leading, spacing: Pixels(2)) {
                HStack(spacing: Pixels(4)) {
                    Text(verbatim: chat.title).font(size: 13).lineLimit(1).foregroundColor(Self.ink(.title, selected: selected))
                    if chat.agent != nil {
                        Image(systemName: HelpIcon.leavesThisMac.symbol).font(.system(size: 11))
                            .foregroundColor(Self.ink(.cloud, selected: selected))
                            .padding(Edges(top: Pixels(0), right: Pixels(0), bottom: Pixels(0), left: Pixels(7)))
                            .layoutPriority(1)
                            .accessibilityLabel(HelpIcon.leavesThisMac.words)
                            .accessibilityIdentifier("chat-cloud-\(id)")
                    }
                    Spacer(minLength: 0)
                    if canStop && hovered {
                        // Fills that leave the ink readable: the usual hover fill does not on the accent.
                        IconButton(.stop, id: "chat-stop-\(id)", size: 22,
                                   ink: Self.ink(.stop, selected: selected) ?? Color(.textPrimary),
                                   fill: selected ? Color.onAccent.opacity(0.14) : .buttonFill,
                                   hoverFill: selected ? Color.onAccent.opacity(0.24) : .hoverFill) { stop() }
                            .layoutPriority(1)
                    } else {
                        Text(verbatim: time).font(size: 11).lineLimit(1).foregroundColor(Self.ink(.time, selected: selected))
                            .layoutPriority(1)
                            .accessibilityIdentifier("chat-time-\(id)")
                    }
                }
                .frame(height: Pixels(18))
                HStack(spacing: Pixels(6)) {
                    if line.kind == .failed {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 11))
                            .foregroundColor(Self.ink(.warning, selected: selected))
                            .accessibilityLabel("Not saved")
                            .accessibilityIdentifier("chat-save-warning")
                    }
                    Text(Self.attributed(line)).font(size: 12).lineLimit(1)
                        .foregroundColor(Self.ink(Self.mark(line.kind), selected: selected))
                        .accessibilityIdentifier("chat-line-\(id)")
                    Spacer(minLength: 0)
                    if canStop, line.kind != .match, let progress = activity?.progress {
                        Text(verbatim: progress).font(size: 11).lineLimit(1)
                            .foregroundColor(Self.ink(.progress, selected: selected))
                            .layoutPriority(1)
                            .accessibilityIdentifier("chat-progress-\(id)")
                    }
                }
                .frame(height: Pixels(17))
            }
        }
        // The list's selection is inset 10 points on each side; the row's own content starts 16 in and runs to the edge.
        .padding(Edges(top: Pixels(8), right: Pixels(18), bottom: Pixels(7), left: Pixels(-1)))
        .frame(height: Pixels(52))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // The same shape as the selection, which starts 6 points left of the row's content.
            if canStop && hovered && !selected {
                RoundedRectangle(cornerRadius: Pixels(8)).fill(Color.bubbleFill)
                    .padding(Edges(top: Pixels(0), right: Pixels(10), bottom: Pixels(0), left: Pixels(-6)))
            }
        }
        .onHover { hover.wrappedValue = $0 }
        .rowElement("chat-row-\(id)", stop: canStop ? stop : nil)
    }

    /// A search shows what it found, not what is at work.
    static func showsRing(_ state: ChatRowState, searched: Bool) -> Bool { state == .running && !searched }

    /// Nor what is at rest.
    static func showsRobot(_ state: ChatRowState, searched: Bool) -> Bool { state == .idle && !searched }

    /// Nor what waits for its turn.
    static func showsClock(_ state: ChatRowState, searched: Bool) -> Bool {
        if case .waiting = state { return !searched }
        return false
    }

    /// A running chat that waits for the engine says so.
    private static func shown(_ state: ChatRowState, _ activity: ChatActivity?) -> ChatRowState {
        if state == .running, let activity, activity.waits { return .waiting(for: activity.waitsFor) }
        return state
    }

    private static func mark(_ kind: ChatRowText.Line.Kind) -> Mark {
        switch kind {
        case .preview, .match, .working, .limit: .line
        case .asks: .asks
        case .failed: .failed
        }
    }

    /// The line with what a search found in bold.
    private static func attributed(_ line: ChatRowText.Line) -> AttributedString {
        var text = AttributedString(line.text)
        if let bold = line.bold {
            let start = text.characters.index(text.startIndex, offsetBy: bold.lowerBound)
            let end = text.characters.index(start, offsetBy: bold.count)
            text[start..<end].metalUI.font = .system(size: 12, weight: .bold)
        }
        return text
    }

    /// The mark left of the title; its words are what VoiceOver says of the chat's state.
    @ElementBuilder private func mark(_ state: ChatRowState, selected: Bool) -> some ElementGroup {
        let id = "chat-state-\(chat.id.uuidString)"
        switch state {
        case .awaitingApproval:
            Image(systemName: "hand.raised.fill").font(.system(size: 13)).foregroundColor(Self.ink(.hand, selected: selected))
                .accessibilityLabel("Needs you")
                .accessibilityIdentifier(id)
        case .running:
            VStack(spacing: Pixels(0)) {
                if Self.showsRing(state, searched: searched) {
                    Ring(percent: 30, level: .normal, ink: Self.ink(.working, selected: selected))
                } else {
                    Spacer(minLength: 0)
                }
            }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Working")
                .accessibilityIdentifier(id)
        case .waiting:
            VStack(spacing: Pixels(0)) {
                if Self.showsClock(state, searched: searched) {
                    Image(systemName: "clock").font(.system(size: 13)).foregroundColor(Self.ink(.time, selected: selected))
                } else {
                    Spacer(minLength: 0)
                }
            }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Waiting")
                .accessibilityIdentifier(id)
        case .idle:
            VStack(spacing: Pixels(0)) {
                if Self.showsRobot(state, searched: searched) {
                    // Wider than the mark's box, which stays as it is, so the title does not move.
                    Image(decorative: RobotIcon.sleeping).resizable()
                        .frame(width: Pixels(RobotIcon.side), height: Pixels(RobotIcon.side))
                        .foregroundColor(Self.ink(.time, selected: selected))
                } else {
                    Spacer(minLength: 0)
                }
            }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Idle")
                .accessibilityIdentifier(id)
        }
    }
}

private extension ProposalElementGroup {
    /// The row as one element, with VoiceOver's "Stop" while its chat runs (pointing at it isn't possible for everyone).
    /// One chain, so the action is on the element that has the identifier.
    @ProposalContentBuilder func rowElement(_ id: String, stop: (@MainActor () -> Void)?) -> some ProposalElementGroup {
        if let stop {
            accessibilityElement(children: .contain).accessibilityAction(named: "Stop") { stop() }.accessibilityIdentifier(id)
        } else {
            accessibilityElement(children: .contain).accessibilityIdentifier(id)
        }
    }
}
