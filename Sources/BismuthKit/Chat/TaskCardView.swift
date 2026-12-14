import BismuthCore
import Foundation
import MetalUI

/// The one-line strip's text. Pure, so the strip's content is cached by card value and costs nothing while a reply streams.
enum TaskStrip {
    /// `Task ▾  <goal> · <done> of <total> done · next: <next>`, leaving out the parts that are empty.
    static func text(_ card: TaskCard, expanded: Bool = false) -> String {
        var parts: [String] = []
        if let goal = card.goal?.text, !goal.isEmpty { parts.append(goal) }
        if !card.plan.isEmpty { parts.append("\(card.plan.filter { $0.status == .done }.count) of \(card.plan.count) done") }
        if let next = card.next?.text, !next.isEmpty { parts.append("next: " + next) }
        let head = expanded ? "Task ▴" : "Task ▾"
        return parts.isEmpty ? head : head + "  " + parts.joined(separator: " · ")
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

/// The strip above the transcript and, when open, the card panel under it. Reads only the card and the open flag, so a streaming reply
/// does not touch it.
struct TaskCardView<Host: ChatHost>: Component, Equatable {
    let host: Host

    nonisolated static func == (a: Self, b: Self) -> Bool { MainActor.assumeIsolated { a.host === b.host } }

    var content: some ElementGroup {
        let host = host, ui = host.ui
        let card = host.cardState.current
        let expanded = ui.cardExpanded
        let canUndo = host.canUndoClearTask
        VStack(alignment: .leading, spacing: Pixels(0)) {
            if !card.isEmpty || canUndo {
                HStack(spacing: Pixels(8)) {
                    Button { ui.cardExpanded.toggle() } label: {
                        Text(TaskStrip.text(card, expanded: expanded)).font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("task-strip-toggle")
                    Spacer(minLength: Pixels(0))
                    if canUndo && !expanded {
                        Button("Undo clear") { host.undoClearTask() }
                            .accessibilityIdentifier("task-undo-clear")
                    }
                }
                .padding(inset(16, 6))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("task-strip")
                .background(Color.cardFill)
            }
            if expanded && (!card.isEmpty || canUndo) {
                TaskCardPanel(host: host, card: card)
            }
        }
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
        let owner = ObjectIdentifier(host).hashValue
        let planRows = CardRow.rows(card.plan.map(\.text), statuses: card.plan.map(\.status))
        let decisionRows = CardRow.rows(card.decisions.map(\.text))
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(8)) {
                if host.canUndoClearTask {
                    Button("Undo clear") { host.undoClearTask() }
                        .accessibilityIdentifier("task-undo-clear")
                }
                CardSection(title: "Goal", by: card.goal?.by)
                CardField(id: "task-goal", text: card.goal?.text ?? "", placeholder: "Goal") { new in
                    host.updateCard { $0.goal = new.isEmpty ? nil : CardLine(text: new, by: .user) }
                }
                .id("goal-\(owner)")
                CardSection(title: "Plan", by: card.planBy)
                ForEach(planRows) { row in
                    HStack(spacing: Pixels(6)) {
                        Button(Self.mark(row.status ?? .todo)) {
                            host.updateCard { card in
                                guard let at = row.index(in: card.plan.map(\.text)) else { return }
                                card.plan[at].status = Self.next(card.plan[at].status)
                            }
                        }
                        .accessibilityLabel(Self.markLabel(row.status ?? .todo, row.text))
                        .accessibilityIdentifier("task-plan-status-\(row.index)")
                        CardField(id: "task-plan-text-\(row.index)", text: row.text, placeholder: "Step") { new in
                            host.updateCard { card in
                                guard let at = row.index(in: card.plan.map(\.text)) else { return }
                                if new.isEmpty { card.plan.remove(at: at) } else { card.plan[at].text = new }
                            }
                        }
                        Button("Remove") {
                            host.updateCard { card in
                                if let at = row.index(in: card.plan.map(\.text)) { card.plan.remove(at: at) }
                            }
                        }
                        .accessibilityLabel("Remove \(row.text)")
                        .accessibilityIdentifier("task-plan-remove-\(row.index)")
                    }
                    .id("plan-\(owner)-\(row.id)")
                }
                CardAdder(title: "Add step", id: "task-plan-add", fieldID: "task-plan-new", placeholder: "Step") { new in
                    host.updateCard { $0.plan.append(PlanItem(text: new, status: .todo)) }
                }
                .id("plan-add-\(owner)")
                CardSection(title: "Now", by: card.now?.by)
                CardField(id: "task-now", text: card.now?.text ?? "", placeholder: "Now") { new in
                    host.updateCard { $0.now = new.isEmpty ? nil : CardLine(text: new, by: .user) }
                }
                .id("now-\(owner)")
                CardSection(title: "Next", by: card.next?.by)
                CardField(id: "task-next", text: card.next?.text ?? "", placeholder: "Next") { new in
                    host.updateCard { $0.next = new.isEmpty ? nil : CardLine(text: new, by: .user) }
                }
                .id("next-\(owner)")
                Text("Decisions").font(size: 11).foregroundColor(.mutedInk)
                ForEach(decisionRows) { row in
                    HStack(spacing: Pixels(6)) {
                        CardField(id: "task-decision-\(row.index)", text: row.text, placeholder: "Decision") { new in
                            host.updateCard { card in
                                guard let at = row.index(in: card.decisions.map(\.text)) else { return }
                                if new.isEmpty {
                                    card.decisions.remove(at: at)
                                } else {
                                    card.decisions[at] = CardLine(text: new, by: .user)
                                }
                            }
                        }
                        if card.decisions[row.index].by == .user {
                            Text("edited by you").font(size: 11).foregroundColor(.mutedInk)
                        }
                    }
                    .id("decision-\(owner)-\(row.id)")
                }
                CardAdder(title: "Add decision", id: "task-decision-add", fieldID: "task-decision-new", placeholder: "Decision") { new in
                    host.updateCard { $0.decisions.append(CardLine(text: new, by: .user)) }
                }
                .id("decision-add-\(owner)")
                facts
                if !card.earlier.isEmpty {
                    Text("Earlier in this chat").font(size: 11).foregroundColor(.mutedInk)
                    ForEach(Array(card.earlier.enumerated()), id: \.offset) { _, goal in
                        Text("- " + goal.text + (goal.done ? " (done)" : " (not finished)")).font(size: 12)
                    }
                }
            }
            .padding(inset(16, 8))
        }
        .frame(maxHeight: Pixels(320))
        .background(Color.cardFill)
        .accessibilityIdentifier("task-panel")
    }

    static func mark(_ status: PlanStatus) -> String {
        switch status {
        case .todo: "[ ]"
        case .doing: "[>]"
        case .done: "[x]"
        }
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

/// One line of the card. Typing is kept here and handed over on Return or when focus leaves. Until the user types, the card's own text
/// shows, so a model update of the field shows through; once typed, the draft commits as the newest write.
struct CardField: Component {
    let id: String
    let text: String
    let placeholder: String
    var autofocus = false
    var onBlur: (() -> Void)?
    let commit: (String) -> Void
    @State var draft: String?
    @FocusState var focused: Bool

    var content: some ElementGroup {
        let text = text, commit = commit, onBlur = onBlur
        let draft = $draft
        let finish = {
            guard let typed = draft.wrappedValue else { return }
            draft.wrappedValue = nil
            let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != text { commit(trimmed) }
        }
        let binding = Binding<String>(get: { draft.wrappedValue ?? text }, set: { draft.wrappedValue = $0 })
        TextField(placeholder, text: binding)
            .onSubmit { finish() }
            .focused($focused)
            .onChange(of: focused) { _, new in if !new { finish(); onBlur?() } }
            .onAppear { if autofocus { focused = true } }
            .accessibilityIdentifier(id)
    }
}

/// An add button that opens an empty field. Nothing is stored until the field has text.
struct CardAdder: Component {
    let title: String
    let id: String
    let fieldID: String
    let placeholder: String
    let add: (String) -> Void
    @State var adding = false

    var content: some ElementGroup {
        let adding = $adding, add = add
        if adding.wrappedValue {
            CardField(id: fieldID, text: "", placeholder: placeholder, autofocus: true, onBlur: { adding.wrappedValue = false }) { new in
                if !new.isEmpty { add(new) }
            }
        } else {
            Button(title) { adding.wrappedValue = true }
                .accessibilityIdentifier(id)
        }
    }
}

/// A field's heading, with `edited by you` beside it when the user wrote the field.
struct CardSection: Component {
    let title: String
    let by: CardAuthor?

    var content: some ElementGroup {
        HStack(spacing: Pixels(6)) {
            Text(title).font(size: 11).foregroundColor(.mutedInk)
            if by == .user { Text("edited by you").font(size: 11).foregroundColor(.mutedInk) }
        }
    }
}
