import BismuthCore
import Foundation
import MetalUI

/// The card's words. Pure.
enum TaskStrip {
    /// The closed chip: `3 of 4`, or `Task` without a plan.
    static func short(_ card: TaskCard) -> String {
        card.plan.isEmpty ? "Task" : "\(card.plan.filter { $0.status == .done }.count) of \(card.plan.count)"
    }

    /// What VoiceOver says: `Task  <goal> · <done> of <total> done · next: <next>`, leaving out the parts that are empty.
    static func text(_ card: TaskCard) -> String {
        var parts: [String] = []
        if let goal = card.goal?.text, !goal.isEmpty { parts.append(goal) }
        if !card.plan.isEmpty { parts.append("\(card.plan.filter { $0.status == .done }.count) of \(card.plan.count) done") }
        if let next = card.next?.text, !next.isEmpty { parts.append("next: " + next) }
        return parts.isEmpty ? "Task" : "Task  " + parts.joined(separator: " · ")
    }
}

/// One fact line of the panel.
public struct CardFactRow: Identifiable, Equatable, Sendable {
    public let id: Int
    public let text: String

    public init(id: Int, text: String) {
        self.id = id
        self.text = text
    }
}

public enum CardFactRows {
    public static let cap = 200

    /// Newest first, at most `cap`.
    public static func rows(facts: [TaskFact]) -> [CardFactRow] {
        facts.suffix(cap).reversed().map { CardFactRow(id: $0.step, text: $0.line) }
    }
}

extension ChatHost {
    /// The open card is in view. `/task` opens it in a chat without a task too, where there is nothing to show.
    var taskCardShown: Bool { agentKind == nil && ui.cardExpanded && (!cardState.current.isEmpty || canUndoClearTask) }
}

/// The task card at the end of the transcript, where the work is: closed it is a chip with `3 of 4`, open it is a
/// bubble. Reads only the card and the open flag, so a streaming reply does not touch it.
struct TaskCardView<Host: ChatHost>: Component, Equatable {
    let host: Host

    nonisolated static func == (a: Self, b: Self) -> Bool { MainActor.assumeIsolated { a.host === b.host } }

    /// The closed card.
    private func chip(_ card: TaskCard) -> some ElementGroup {
        let ui = host.ui
        let unsaved = ui.cardDraftKeys.isEmpty ? "" : " \u{00B7} not saved"
        return Button { ui.cardExpanded.toggle() } label: {
            HStack(spacing: Pixels(6)) {
                Image(systemName: "checklist").font(.system(size: 12)).foregroundColor(.mutedInk)
                Text(verbatim: TaskStrip.short(card)).font(size: 12).foregroundColor(.mutedInk)
                if !unsaved.isEmpty { Text(verbatim: unsaved).font(size: 12).foregroundColor(.warnInk) }
            }
            .padding(inset(12, 0))
            .frame(height: Pixels(28))
            .background(Color.cardFill)
            .cornerRadius(Pixels(14))
        }
        .buttonStyle(.plain)
        .cornerRadius(Pixels(14))
        .accessibilityLabel(TaskStrip.text(card) + unsaved)
        .accessibilityValue("Closed")
        .accessibilityIdentifier("task-strip-toggle")
        .help(card.goal?.text ?? "Task")
    }

    var content: some ElementGroup {
        let host = host, ui = host.ui
        let card = host.cardState.current
        let shown = host.taskCardShown
        let canUndo = host.canUndoClearTask
        VStack(alignment: .leading, spacing: Pixels(0)) {
            if shown {
                TaskCardPanel(host: host, card: card)
            } else if host.agentKind == nil, !card.isEmpty || canUndo {
                HStack(spacing: Pixels(8)) {
                    chip(card)
                    if canUndo {
                        Button("Undo clear") { host.undoClearTask() }
                            .accessibilityIdentifier("task-undo-clear")
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("task-strip")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

/// A list row's identity: its text and which of the rows with that text it is. A row the model or a rollback changes or moves gets a new
/// identity, so a draft typed in the old one is dropped rather than written to whatever now sits at that index.
struct CardRow: Identifiable {
    let id: String
    let text: String
    let ordinal: Int
    let index: Int
    let status: PlanStatus?

    static func rows(_ texts: [String], statuses: [PlanStatus]? = nil) -> [CardRow] {
        var seen: [String: Int] = [:]
        return texts.enumerated().map { index, text in
            let ordinal = seen[text, default: 0]
            seen[text] = ordinal + 1
            return CardRow(id: "\(ordinal)|\(text)", text: text, ordinal: ordinal, index: index, status: statuses?[index])
        }
    }

    /// The current index of this row in `texts`, or nil when it is gone.
    func index(in texts: [String]) -> Int? {
        var seen = 0
        for (index, text) in texts.enumerated() where text == self.text {
            if seen == ordinal { return index }
            seen += 1
        }
        return nil
    }
}

/// The card's fields, editable. A field commits on Return or when it loses focus.
struct TaskCardPanel<Host: ChatHost>: Component {
    let host: Host
    let card: TaskCard

    var content: some ElementGroup {
        let host = host, card = card
        let facts = CardFactsList(host: host)
        // Escape in a field or on a line's button comes here. What had the keyboard goes away with the card.
        let close: @MainActor () -> Void = {
            host.ui.cardExpanded = false
            host.ui.composer.requestFocus()
        }
        let owner = ObjectIdentifier(host).hashValue
        let planRows = CardRow.rows(card.plan.map(\.text), statuses: card.plan.map(\.status))
        let decisionRows = CardRow.rows(card.decisions.map(\.text))
        let ui = host.ui
        // The card is calm: what is empty comes out until Edit is pressed. A field with something typed stays.
        let editing = ui.cardEditing
        let drafting = ui.cardDraftKeys
        let adding = ui.cardAdding
        let adds: (String) -> Bool = { editing || adding.contains($0) || drafting.contains($0) }
        // An empty line that is being typed in stays, also while what is typed leaves no draft.
        let held: (String) -> Bool = { drafting.contains($0) || ui.cardTyping == $0 }
        let now = editing || card.now != nil || held("task-now")
        let next = editing || card.next != nil || held("task-next")
        let goal = editing || card.goal != nil || held("task-goal")
        let decides = !decisionRows.isEmpty || adds("task-decision-new")
        let planKeys = Set(planRows.map { "plan|\($0.id)" }), decisionKeys = Set(decisionRows.map { "decision|\($0.id)" })
        // The chat's part that shows, less the header and the card's distance from what is around it.
        let room = ui.chatHeight > 0 ? min(288, max(60, ui.chatHeight - 56)) : 288
        VStack(alignment: .leading, spacing: Pixels(0)) {
            // Above the scrolled content, so the x stays in view.
            HStack(spacing: Pixels(0)) {
                // The padding is inside the label and the label takes all the width, so the empty space toggles too.
                Button { ui.cardExpanded.toggle() } label: {
                    HStack(spacing: Pixels(8)) {
                        Image(systemName: "checklist").font(.system(size: 12)).foregroundColor(.mutedInk)
                        Spacer(minLength: Pixels(8))
                        if !card.plan.isEmpty {
                            Text(verbatim: TaskStrip.short(card) + " done").font(size: 12).foregroundColor(.mutedInk)
                        }
                    }
                    .padding(Edges(top: Pixels(0), right: Pixels(6), bottom: Pixels(0), left: Pixels(14)))
                    .frame(maxWidth: .infinity, minHeight: Pixels(32))
                    .contentShape(.focusEffect, ringShape(7))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TaskStrip.text(card))
                .accessibilityValue("Open")
                .accessibilityIdentifier("task-strip-toggle")
                // Shows the empty fields, adders and lists, and hides them again.
                IconButton(.editTask, help: editing ? "Stop editing the task" : nil, id: "task-edit", size: 24) {
                    ui.cardEditing.toggle()
                }
                CloseButton(label: "Close task", id: "task-close") { ui.cardExpanded = false }
                Spacer(minLength: Pixels(0)).frame(width: Pixels(8))
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("task-strip")
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(8)) {
                if host.canUndoClearTask {
                    Button("Undo clear") { host.undoClearTask() }
                        .accessibilityIdentifier("task-undo-clear")
                }
                if goal {
                    CardField(id: "task-goal", text: card.goal?.text ?? "", placeholder: "Goal", size: 14, close: close, ui: ui) { new in
                        host.updateCard { $0.goal = new.isEmpty ? nil : CardLine(text: new, by: .user) }
                        return true
                    }
                    .equatable()
                    .id("goal-\(owner)")
                }
                if card.goal?.by == .user { Text("Goal edited by you").font(size: 11).foregroundColor(.mutedInk) }
                if card.planBy == .user { Text("Plan edited by you").font(size: 11).foregroundColor(.mutedInk) }
                if !planRows.isEmpty {
                    VStack(alignment: .leading, spacing: Pixels(0)) {
                        ForEach(planRows) { row in
                            CardStepRow(host: host, row: row, close: close).equatable()
                                .id("plan-\(owner)-\(row.id)")
                        }
                    }
                }
                if adds("task-plan-new") {
                    CardAdder(title: "Add step", id: "task-plan-add", fieldID: "task-plan-new", placeholder: "Step",
                              close: close, ui: ui) { new in
                        host.updateCard { $0.plan.append(PlanItem(text: new, status: .todo)) }
                    }
                    .id("plan-add-\(owner)")
                }
                if now || next || decides { Color.markdownRule.frame(height: Pixels(1)) }
                if now {
                    HStack(spacing: Pixels(8)) {
                        CardLabel(title: "Now")
                        CardField(id: "task-now", text: card.now?.text ?? "", placeholder: "Nothing yet", label: "Now", close: close,
                                  ui: ui) { new in
                            host.updateCard { $0.now = new.isEmpty ? nil : CardLine(text: new, by: .user) }
                            return true
                        }
                        .equatable()
                        if card.now?.by == .user { Text("edited by you").font(size: 11).foregroundColor(.mutedInk) }
                    }
                    .id("now-\(owner)")
                }
                if next {
                    HStack(spacing: Pixels(8)) {
                        CardLabel(title: "Next")
                        CardField(id: "task-next", text: card.next?.text ?? "", placeholder: "Nothing yet", label: "Next", close: close,
                                  ui: ui) { new in
                            host.updateCard { $0.next = new.isEmpty ? nil : CardLine(text: new, by: .user) }
                            return true
                        }
                        .equatable()
                        if card.next?.by == .user { Text("edited by you").font(size: 11).foregroundColor(.mutedInk) }
                    }
                    .id("next-\(owner)")
                }
                ForEach(decisionRows) { row in
                    HStack(spacing: Pixels(8)) {
                        CardLabel(title: row.index == 0 ? "Decided" : "")
                        CardField(id: "task-decision-\(row.index)", text: row.text, placeholder: "Decision",
                                  draftKey: "decision|\(row.id)",
                                  gone: { row.index(in: host.cardState.current.decisions.map(\.text)) == nil }, close: close, ui: ui) { new in
                            var found = false
                            host.updateCard { card in
                                guard let at = row.index(in: card.decisions.map(\.text)) else { return }
                                found = true
                                if new.isEmpty {
                                    card.decisions.remove(at: at)
                                } else {
                                    card.decisions[at] = CardLine(text: new, by: .user)
                                }
                            }
                            return found
                        }
                        .equatable()
                        if card.decisions[row.index].by == .user {
                            Text("edited by you").font(size: 11).foregroundColor(.mutedInk)
                        }
                    }
                    .id("decision-\(owner)-\(row.id)")
                }
                if adds("task-decision-new") {
                    // Under the decisions, in their column; the first one's plus carries the column's name.
                    HStack(spacing: Pixels(8)) {
                        CardLabel(title: decisionRows.isEmpty ? "Decided" : "")
                        CardAdder(title: "Add decision", id: "task-decision-add", fieldID: "task-decision-new", placeholder: "Decision",
                                  close: close, ui: ui) { new in
                            host.updateCard { $0.decisions.append(CardLine(text: new, by: .user)) }
                        }
                    }
                    .id("decision-add-\(owner)")
                }
                if editing { facts }
                if editing, !card.earlier.isEmpty {
                    Text("Earlier in this chat").font(size: 11).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("task-earlier")
                    ForEach(Array(card.earlier.enumerated()), id: \.offset) { _, goal in
                        Text("- " + goal.text + (goal.done ? " (done)" : " (not finished)")).font(size: 12)
                    }
                }
            }
            .padding(Edges(top: Pixels(2), right: Pixels(14), bottom: Pixels(12), left: Pixels(14)))
        }
        .frame(maxHeight: Pixels(Float(room)))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("task-panel")
        }
        .frame(maxWidth: Pixels(400), alignment: .leading)
        .background(Color.cardFill)
        .cornerRadius(Pixels(18))
        .onChange(of: planKeys, initial: true) { _, keys in ui.offerLostDrafts(prefix: "plan|", keys: keys, field: "task-plan-new") }
        .onChange(of: decisionKeys, initial: true) { _, keys in
            ui.offerLostDrafts(prefix: "decision|", keys: keys, field: "task-decision-new")
        }
        .lineSpacing(TextSpacing.small)
    }

    /// What pressing the status button does to the step.
    static func markLabel(_ status: PlanStatus, _ text: String) -> String {
        switch status {
        case .todo: "Mark \(text) in progress"
        case .doing: "Mark \(text) done"
        case .done: "Mark \(text) not done"
        }
    }

    static func next(_ status: PlanStatus) -> PlanStatus {
        switch status {
        case .todo: .doing
        case .doing: .done
        case .done: .todo
        }
    }
}

/// The recorded tool calls, read-only, newest first. The host keeps the rows; this never reads the log.
struct CardFactsList<Host: ChatHost>: Component, Equatable {
    let host: Host

    nonisolated static func == (a: Self, b: Self) -> Bool { MainActor.assumeIsolated { a.host === b.host } }

    var content: some ElementGroup {
        let rows = host.cardFacts
        VStack(alignment: .leading, spacing: Pixels(2)) {
            if !rows.isEmpty {
                Text("Facts").font(size: 11).foregroundColor(.mutedInk)
                // Up to 200 rows, so they scroll in their own lazy list: only the rows in view are laid out.
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Pixels(2)) {
                        ForEach(rows) { row in Text(row.text).font(size: 12) }
                    }
                }
                .frame(maxHeight: Pixels(160))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("task-facts")
    }
}

/// The step's state as a mark: a tick when done, a dot while at it, a ring before.
struct PlanMark: Component {
    let status: PlanStatus

    var content: some ElementGroup {
        ZStack {
            switch status {
            case .done: Image(systemName: "checkmark").font(.system(size: 11)).foregroundColor(.mutedInk)
            case .doing: Circle().fill(Color.stepCyan).frame(width: Pixels(8), height: Pixels(8))
            case .todo: Circle().stroke(Color.mutedInk, lineWidth: Pixels(1)).frame(width: Pixels(8), height: Pixels(8))
            }
        }
        .frame(width: Pixels(18), height: Pixels(20))
        // The ring of the button it fills.
        .contentShape(.focusEffect, Circle())
    }
}

/// One step of the plan: its mark, its text and, while the step is pointed at or has the keyboard, its trash can.
struct CardStepRow<Host: ChatHost>: Component, @MainActor Equatable {
    let host: Host
    let row: CardRow
    let close: @MainActor () -> Void
    @State var hovered = false
    @State var typing = false
    @FocusState var trashFocused: Bool

    static func == (l: Self, r: Self) -> Bool {
        l.host === r.host && l.row.id == r.row.id && l.row.index == r.row.index && l.row.status == r.row.status
    }

    private var draftKey: String { "plan|\(row.id)" }

    private func remove() {
        let row = row
        // Removed by the user: what was half typed for it goes with it.
        host.ui.setCardDraft(draftKey, nil)
        // Of steps with one text it is the last one's identity that goes, whichever is removed.
        if let typing = host.ui.cardTyping?.split(separator: "|", maxSplits: 2), typing.first == "plan",
           typing.last.map(String.init) == row.text {
            host.ui.cardTyping = nil
        }
        host.updateCard { card in
            if let at = row.index(in: card.plan.map(\.text)) { card.plan.remove(at: at) }
        }
    }

    var content: some ElementGroup {
        let host = host, row = row, ui = host.ui
        let hover = $hovered, typed = $typing
        HStack(spacing: Pixels(6)) {
            markButton()
            CardField(id: "task-plan-text-\(row.index)", text: row.text, placeholder: "Step", draftKey: draftKey,
                      gone: { row.index(in: host.cardState.current.plan.map(\.text)) == nil },
                      close: close, ui: ui, onFocus: { focused in typed.wrappedValue = focused }) { new in
                var found = false
                host.updateCard { card in
                    guard let at = row.index(in: card.plan.map(\.text)) else { return }
                    found = true
                    if new.isEmpty { card.plan.remove(at: at) } else { card.plan[at].text = new }
                }
                return found
            }
            .equatable()
            trashButton()
        }
        .frame(height: Pixels(20))
        .onHover { over in if hover.wrappedValue != over { hover.wrappedValue = over } }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Remove step") { remove() }
    }

    private func markButton() -> some ElementGroup {
        let host = host, row = row
        let words = TaskCardPanel<Host>.markLabel(row.status ?? .todo, row.text)
        return Button {
            host.updateCard { card in
                guard let at = row.index(in: card.plan.map(\.text)) else { return }
                card.plan[at].status = TaskCardPanel<Host>.next(card.plan[at].status)
            }
        } label: {
            PlanMark(status: row.status ?? .todo)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(words)
        .accessibilityIdentifier("task-plan-status-\(row.index)")
        .help(words)
    }

    /// Not an IconButton, which cannot report that it has the keyboard.
    private func trashButton() -> some ElementGroup {
        return Button { remove() } label: {
            Image(systemName: HelpIcon.remove.symbol).font(.system(size: 12)).foregroundColor(.mutedInk)
                .frame(width: Pixels(20), height: Pixels(20))
                .contentShape(.focusEffect, ringShape(7))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove \(row.text)")
        .focused($trashFocused)
        .opacity(hovered || typing || trashFocused ? 1 : 0)
        .accessibilityIdentifier("task-plan-remove-\(row.index)")
        .help("Remove \(row.text)")
    }
}

#if DEBUG
/// Counts the card fields' `content` runs, for tests.
@MainActor enum CardFieldBuilds {
    static var counts: [String: Int] = [:]
}
#endif

/// One line of the card. It is text in a button until it is pressed, and a field only while it has the keyboard or a
/// draft that is not saved: each field makes a streaming reply dearer. Typing is kept in the UI state, under `draftKey`
/// (the field's id unless a row has its own), and handed over on Return, on Escape (which also closes the card) or when
/// focus leaves. Until the user types, the card's own text shows, so a model update of the field shows through; once
/// typed, the draft commits as the newest write. A draft the field has lost the keyboard over says it is not saved.
/// Text offered in an adder because its line went away is added by Return alone: leaving or Escape keeps it.
struct CardField: Component, @MainActor Equatable {
    let id: String
    let text: String
    let placeholder: String
    var size: Double = 13
    var label: String?
    var draftKey: String?
    /// An adder's line has no text to show: it is a field from the start.
    var alwaysField = false
    /// Whether the line this field edits is no longer in the card.
    var gone: (@MainActor () -> Bool)?
    var onBlur: (() -> Void)?
    /// Closes the card, for Escape.
    let close: @MainActor () -> Void
    let ui: ChatUIState
    var onFocus: (@MainActor (Bool) -> Void)?
    /// False when the line it was typed for is gone: the draft is then kept.
    let commit: (String) -> Bool
    @FocusState var focused: Bool
    /// The line was pressed and has not been left.
    @State var open = false
    /// Where the caret is. A field that takes the keyboard by itself would put it before the text.
    @State var caret: Range<Int>?

    /// The closures follow from these.
    static func == (l: CardField, r: CardField) -> Bool {
        l.id == r.id && l.text == r.text && l.placeholder == r.placeholder && l.draftKey == r.draftKey && l.ui === r.ui
    }

    var content: some ElementGroup {
        #if DEBUG
        let _ = CardFieldBuilds.counts[ToolBlockView.key(id, ui), default: 0] += 1
        #endif
        let id = id, text = text, commit = commit, onBlur = onBlur, close = close, ui = ui, onFocus = onFocus
        let key = draftKey ?? id
        let gone = gone, draft = ui.cardDrafts(key)
        let finish = {
            guard let typed = ui.cardDraft(key) else { return }
            let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed == text || commit(trimmed) else { return }
            ui.setCardDraft(key, nil)
            // Gone by the user's own doing: nothing for an adder to take over.
            if ui.cardTyping == key, gone?() == true { ui.cardTyping = nil }
        }
        // A panel that stays has read `cardTyping` by now, when the line went with the keyboard. What is left of it
        // would reach into a later panel, also one that comes after the whole card was rolled back.
        let leave = {
            if ui.cardTyping == key { ui.cardTyping = nil }
        }
        // A draft that says what the line says is none.
        let binding = Binding<String>(get: { ui.cardDraft(key) ?? text }, set: { ui.setCardDraft(key, $0 == text ? nil : $0) })
        let unsaved = !focused && ui.cardDraft(key).map { $0 != text } == true
        let opened = $open, focus = $focused
        let caret = $caret
        let take = {
            let end = (ui.cardDraft(key) ?? text).count
            caret.wrappedValue = end..<end
            focus.wrappedValue = true
        }
        HStack(spacing: Pixels(6)) {
            if alwaysField || open || ui.cardDraft(key) != nil {
                TextField(placeholder, text: binding, selectedOffsets: caret)
                .textFieldStyle(.plain)
                .font(size: size)
                .onSubmit { finish() }
                .focused($focused)
                // The text is handed over here: a closed card's field is gone and hears no blur. Handled, so it stops no reply.
                .onKeyPress(.escape) {
                    if !draft.lost { finish() }
                    onBlur?()
                    close()
                    return .handled
                }
                .onChange(of: focused) { _, new in
                    onFocus?(new)
                    if new {
                        ui.cardTyping = key
                        opened.wrappedValue = true
                    } else {
                        // Text of a line that went away waits for Return.
                        if !draft.lost { finish() }
                        leave()
                        opened.wrappedValue = false
                        onBlur?()
                    }
                }
                .onChange(of: draft.wantsKeyboard, initial: true) { _, wants in
                    guard wants else { return }
                    draft.wantsKeyboard = false
                    take()
                }
                // The model may have written what was typed.
                .onChange(of: text) { _, new in
                    if ui.cardDraft(key) == new { ui.setCardDraft(key, nil) }
                }
                // An empty adder's field does not wait off screen.
                .onDisappear {
                    opened.wrappedValue = false
                    leave()
                    if (ui.cardDraft(key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { onBlur?() }
                }
                .accessibilityLabel(label ?? placeholder)
                .accessibilityIdentifier(id)
            } else {
                let press: @MainActor () -> Void = {
                    draft.wantsKeyboard = true
                    opened.wrappedValue = true
                }
                Button(action: press) {
                    Text(verbatim: text.isEmpty ? placeholder : text)
                        .font(size: size)
                        .foregroundColor(text.isEmpty ? .secondary : .primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.focusEffect, ringShape(6))
                }
                .buttonStyle(.plain)
                // As in a field: closes the card and stops no reply.
                .onKeyPress(.escape) {
                    close()
                    return .handled
                }
                // A Mac's button takes Space alone.
                .onKeyPress(.return) {
                    press()
                    return .handled
                }
                .accessibilityLabel(label ?? placeholder)
                .accessibilityValue(text)
                .accessibilityIdentifier(id)
            }
            if unsaved { Text("not saved").font(size: 11).foregroundColor(.warnInk).fixedSize() }
        }
    }
}

/// An add button that opens an empty field. Nothing is stored until the field has text.
struct CardAdder: Component {
    let title: String
    let id: String
    let fieldID: String
    let placeholder: String
    let close: @MainActor () -> Void
    let ui: ChatUIState
    let add: (String) -> Void

    var content: some ElementGroup {
        let id = id, fieldID = fieldID, add = add, close = close, ui = ui
        if ui.cardAdding.contains(fieldID) || ui.cardDraftKeys.contains(fieldID) {
            CardField(id: fieldID, text: "", placeholder: placeholder, alwaysField: true,
                      onBlur: { ui.cardAdding.remove(fieldID) },
                      close: close, ui: ui) { new in
                if !new.isEmpty { add(new) }
                return true
            }
            .equatable()
        } else {
            IconButton(.add, help: title, id: id, size: 24) {
                ui.cardDrafts(fieldID).wantsKeyboard = true
                ui.cardAdding.insert(fieldID)
            }
        }
    }
}

/// The name in front of a line of the card.
struct CardLabel: Component {
    let title: String

    var content: some ElementGroup {
        Text(verbatim: title).font(size: 13).foregroundColor(.mutedInk).frame(width: Pixels(56), alignment: .leading)
    }
}
