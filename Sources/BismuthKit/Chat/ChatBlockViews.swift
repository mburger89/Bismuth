// Adapted from Alloy ChatBlockViews.swift at ff5563e
import BismuthCore
import Foundation
import MetalUI

/// Dispatches one block that has a row of its own, identified `block-<id>`. Replies and steps have other rows
/// (`ReplyPiece`, `StepsRow`).
struct ChatBlockView: Component, @MainActor Equatable {
    let block: ChatBlock
    /// The transcript's UI state; the user bubble's inline editor lives here, not in the lazy row.
    let ui: ChatUIState
    /// Resubmits a user message with new text; nil while a reply streams (no edit then).
    var onEdit: ((String, String) -> Void)?
    /// A compaction block's divider count (`ChatUIState.compactionSteps`); 0 for any other block.
    var steps = 0
    /// A user message that was sent into a running reply (`ChatLog.steeredUserIDs`); it gets a caption.
    var steered = false
    /// A user message that ends its run of bubbles.
    var lastOfRun = false

    /// Equal while every stored input that shapes the output is: the block by value, the class input by identity, and
    /// whether there is an `onEdit`.
    static func == (l: ChatBlockView, r: ChatBlockView) -> Bool {
        l.block == r.block && l.steps == r.steps && l.steered == r.steered && l.lastOfRun == r.lastOfRun && l.ui === r.ui
            && (l.onEdit == nil) == (r.onEdit == nil)
    }

    var content: some ElementGroup {
        VStack(alignment: .leading, spacing: 0) {
            switch block {
            case .user(let id, let text, let images): UserBubble(blockID: id, text: text, images: images, ui: ui, onEdit: onEdit, steered: steered,
                                                   lastOfRun: lastOfRun).equatable()
            case .assistantText, .thinking, .tool: Spacer(minLength: 0).frame(height: 0)   // never a `.block` row
            case .notice(_, let kind, let text): NoticeRow(id: block.id, kind: kind, text: text).equatable()
            case .compaction(let id, let record): CompactionDivider(id: id, record: record, steps: steps, ui: ui).equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("block-\(block.id)")
    }

    /// Whether a block starts collapsed: thinking once text follows it in the transcript. `nil` for blocks that don't
    /// collapse by that.
    static func defaultCollapsed(_ block: ChatBlock, textFollows: Bool) -> Bool? {
        switch block {
        case .thinking: return textFollows
        default: return nil
        }
    }
}

/// A user message: an accent bubble on the right, its pictures and videos in a bubble above. Edit shows beside it while
/// pointed at (or focused), and is also an accessibility action of the bubble. The editor's draft lives in
/// `ChatUIState` (a lazy row's own `@State` is dropped after it stays off screen).
struct UserBubble: Component, @MainActor Equatable {
    let blockID: String
    let text: String
    var images: [ImageAttachment] = []
    let ui: ChatUIState
    var onEdit: ((String, String) -> Void)?
    var steered = false
    var lastOfRun = false
    @State var hovered = false
    @FocusState var editFocused: Bool

    /// Counts `content` builds, for the streaming tests.
    @MainActor static var buildCount = 0
    @MainActor private static func noteBuild() { buildCount += 1 }

    /// Every input but the closure's value: `ui.editingID` and `ui.editDraft` are read through `@Observable`.
    static func == (l: UserBubble, r: UserBubble) -> Bool {
        l.blockID == r.blockID && l.text == r.text && l.images == r.images && l.steered == r.steered && l.lastOfRun == r.lastOfRun
            && l.ui === r.ui && (l.onEdit == nil) == (r.onEdit == nil)
    }

    var content: some ElementGroup {
        Self.noteBuild()
        let ui = ui, blockID = blockID, text = text, onEdit = onEdit
        // No editor while a reply streams (`onEdit` is nil then); the draft stays in `ui` for when it ends.
        let editing = ui.editingID == blockID && onEdit != nil
        let editable = onEdit != nil && !editing
        let hover = $hovered
        let begin: @MainActor () -> Void = { ui.editDraft = text; ui.editingID = blockID }
        let shown = hovered || editFocused
        return HStack(spacing: 0) {
            Spacer(minLength: Pixels(40))
            VStack(alignment: .trailing, spacing: 0) {
                HStack(spacing: Pixels(6)) {
                    // Edit keeps its place while a reply runs, so the message never wraps anew.
                    if !editing {
                        VStack(spacing: 0) {
                            if editable {
                                VStack(spacing: 0) {
                                    VStack(spacing: 0) { IconButton(.edit, id: "edit-\(blockID)", action: begin) }
                                        .focused($editFocused)
                                }
                                .opacity(shown ? 1 : 0)
                            }
                        }
                        .frame(width: Pixels(28))
                    }
                    if editing { editor } else { message(begin: editable ? begin : nil) }
                }
            }
            .frame(maxWidth: Pixels(BubbleMetrics.maxWidth + (editing ? 0 : 34)), alignment: .trailing)
        }
        .onHover { hover.wrappedValue = $0 }
    }

    private var editor: some ElementGroup {
        let ui = ui, blockID = blockID, text = text, onEdit = onEdit
        let draft = Binding<String>(get: { ui.editDraft }, set: { ui.editDraft = $0 })
        return VStack(alignment: .trailing, spacing: Pixels(8)) {
            TextField("Message", text: draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(size: 14)
                .lineLimit(1...8)
                .padding(inset(10, 8))
                .background(.codeFill)
                .cornerRadius(Pixels(8))
                .accessibilityIdentifier("edit-field-\(blockID)")
            HStack(spacing: Pixels(8)) {
                Button("Cancel") { ui.editingID = nil }
                    .buttonStyle(BubbleButtonStyle())
                    .cornerRadius(Pixels(8))
                    .accessibilityIdentifier("edit-cancel-\(blockID)")
                Button("Save") {
                    let new = ui.editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    ui.editingID = nil
                    if !new.isEmpty, new != text { onEdit?(blockID, new) }
                }
                .buttonStyle(BubbleButtonStyle(primary: true))
                .cornerRadius(Pixels(8))
                .focusBorder(.onAccent, width: Pixels(2))
                .accessibilityIdentifier("edit-save-\(blockID)")
            }
        }
        .padding(inset(BubbleMetrics.paddingH, BubbleMetrics.paddingV))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .background(alignment: .center) { BubbleShape.shape(.sent, lastOfRun: lastOfRun).fill(Color.bubbleFill) }
    }

    private func message(begin: (@MainActor () -> Void)?) -> some ElementGroup {
        let ui = ui, images = images, text = text, lastOfRun = lastOfRun
        // Pictures sit side by side, in as many rows as they need; each video is a strip as wide as the row allows, so they stack.
        let pictures = images.filter { $0.clip == nil }
        let clips = images.filter { $0.clip != nil }
        let bubble = VStack(alignment: .trailing, spacing: Pixels(3)) {
            if !images.isEmpty {
                VStack(alignment: .leading, spacing: Pixels(6)) {
                    if !pictures.isEmpty {
                        SentPictures(pictures: pictures, ui: ui)
                    }
                    ForEach(clips) { image in
                        if let clip = image.clip {
                            VideoAttachmentView(attachment: image, clip: clip, ui: ui).equatable()
                        }
                    }
                }
                .padding(inset(10, 10))
                .background(alignment: .center) {
                    BubbleShape.shape(.sent, lastOfRun: lastOfRun && text.isEmpty).fill(Color.bubbleFill)
                }
            }
            if !text.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: text).font(size: 14).foregroundColor(.onAccent).lineSpacing(TextSpacing.prose)
                }
                .padding(inset(BubbleMetrics.paddingH, BubbleMetrics.paddingV))
                .background(alignment: .center) { BubbleShape.shape(.sent, lastOfRun: lastOfRun).fill(Color.accentFill) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bubble-\(blockID)")
        return VStack(alignment: .trailing, spacing: Pixels(3)) {
            if let begin {
                bubble.accessibilityAction(named: "Edit", begin)
            } else {
                bubble
            }
            if steered {
                Text("Sent while working").font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("steered-caption")
            }
        }
    }
}

/// A sent message's pictures: one row when it fits, else 4, 3, 2 or 1 per row. A layout of its own, not `ViewThatFits`,
/// which makes MetalUI build the whole row again on every frame.
struct SentPictures: Component {
    let pictures: [ImageAttachment]
    let ui: ChatUIState

    var content: some ElementGroup {
        let pictures = pictures, ui = ui
        PictureRows() {
            ForEach(pictures) { image in ImageThumbnail(attachment: image, ui: ui) }
        }
    }
}

/// Places each subview at its ideal size, rows leading and top aligned, as many per row as the width offered allows.
struct PictureRows: ProposalLayout {
    static let spacing = 6.0

    func sizeThatFits(proposal: ProposedSize, subviews: MeasurementSubviews) -> LayoutMeasurement {
        LayoutMeasurement(size: Self.arrange(subviews.map { $0.sizeThatFits(.unspecified).size }, width: proposal.width).size)
    }

    func placeSubviews(in bounds: LayoutRect, proposal: ProposedSize, subviews: PlacementSubviews) {
        let origins = Self.arrange(subviews.map { $0.sizeThatFits(.unspecified).size }, width: proposal.width).origins
        for (subview, origin) in zip(subviews, origins) {
            subview.place(at: Point(x: bounds.x + origin.x, y: bounds.y + origin.y), proposal: .unspecified)
        }
    }

    /// Where each size goes, and the size of the whole. No `width` is room for any row.
    static func arrange(_ sizes: [SizeD], width: Double?) -> (origins: [Point<Double>], size: SizeD) {
        func rowWidth(_ row: ArraySlice<SizeD>) -> Double { row.reduce(-spacing) { $0 + $1.width + spacing } }
        func rows(of perRow: Int) -> [ArraySlice<SizeD>] {
            stride(from: 0, to: sizes.count, by: perRow).map { sizes[$0..<min($0 + perRow, sizes.count)] }
        }
        let fits = { (perRow: Int) in rows(of: perRow).allSatisfy { rowWidth($0) <= width ?? .infinity } }
        let perRow = ([sizes.count, 4, 3, 2].first { $0 > 1 && $0 <= sizes.count && fits($0) }) ?? 1
        var origins: [Point<Double>] = []
        var widest = 0.0, y = 0.0
        for row in rows(of: perRow) {
            var x = 0.0
            for size in row {
                origins.append(Point(x: x, y: y))
                x += size.width + spacing
            }
            widest = max(widest, rowWidth(row))
            y += (row.map(\.height).max() ?? 0) + spacing
        }
        return (origins, SizeD(width: widest, height: max(0, y - spacing)))
    }
}

/// A button with words inside a bubble: the accent for the choice that goes on, else the button fill.
struct BubbleButtonStyle: ButtonStyle {
    var primary = false

    func makeBody(configuration: Configuration) -> some ElementGroup {
        configuration.label
            .padding(inset(20, 7))
            .contentShape(.focusEffect, ringShape(8))
            .background(alignment: .center) {
                RoundedRectangle(cornerRadius: Pixels(8)).fill(primary ? Color.accentFill : Color.buttonFill)
                    .opacity(configuration.isPressed ? 0.7 : 1)
            }
            .font(.system(size: 13))
            .foregroundColor(primary ? Color.onAccent : Color.primary)
    }
}

/// Thinking: a small chip with how long it took, which opens into a bubble.
struct ThinkingRow: Component, @MainActor Equatable {
    let id: String
    let text: String
    let closed: Bool
    let setClosed: @MainActor (Bool) -> Void
    /// How long it took; nil while it runs and for older chats, which show no number.
    var seconds: Double?
    /// It is still being written.
    var live = false
    /// When it began, while it is being written; nil where that is not known.
    var since: Date?
    /// Its bubble ends a run.
    var lastOfRun = true
    /// Keeps the keyboard on the header over a toggle; nil where a row stands alone.
    var ui: ChatUIState?

    static func == (l: ThinkingRow, r: ThinkingRow) -> Bool {
        l.id == r.id && l.text == r.text && l.closed == r.closed && l.seconds == r.seconds && l.live == r.live
            && l.since == r.since && l.lastOfRun == r.lastOfRun && l.ui === r.ui
    }

    var content: some ElementGroup {
        let id = id, text = text, closed = closed, live = live, since = since, lastOfRun = lastOfRun, setClosed = setClosed
        let time = StepChip.duration(seconds)
        let name = live ? "Thinking\u{2026}" : "Thinking"
        let spoken = time.map { "\(name), \($0)" } ?? name
        let ui = ui
        let header = ThinkingHeader(id: id, closed: closed, name: name, spoken: spoken, time: time, since: since, ui: ui,
                                    setClosed: setClosed)
        if closed {
            header
        } else {
            VStack(alignment: .leading, spacing: Pixels(8)) {
                header
                if !text.isEmpty {
                    Text(verbatim: text).font(size: 13).foregroundColor(.mutedInk).lineSpacing(TextSpacing.thinking)
                }
            }
            .padding(inset(14, 12))
            .frame(maxWidth: Pixels(BlockStyle.bubbleWidth), alignment: .leading)
            .background(Color.thinkingTint)
            .clipShape(BubbleShape.shape(.reply, lastOfRun: lastOfRun))
        }
    }
}

/// The closed chip, or the line over an opened thought. A press opens or closes it.
///
/// Its focus is state of its own and not of the equatable ``ThinkingRow``: MetalUI loses sight of the step's opened
/// state when the equatable component's own state changes, and a later press is then not drawn.
struct ThinkingHeader: Component {
    let id: String
    let closed: Bool
    let name: String
    let spoken: String
    let time: String?
    let since: Date?
    let ui: ChatUIState?
    let setClosed: @MainActor (Bool) -> Void
    @FocusState var focused: Bool

    var content: some ElementGroup {
        let id = id, closed = closed, setClosed = setClosed, ui = ui, focus = $focused
        let press: @MainActor () -> Void = {
            if focus.wrappedValue { ui?.refocusStep = id }
            setClosed(!closed)
        }
        let appear: @MainActor () -> Void = { if ui?.takesKeyboard(id) == true { focus.wrappedValue = true } }
        if closed {
            Button {
                press()
            } label: {
                HStack(spacing: Pixels(6)) {
                    Image(systemName: "brain").font(.system(size: 12)).foregroundColor(.thinkingInk)
                    if let time { Text(verbatim: time).font(size: 12).foregroundColor(.thinkingInk) }
                    if let since { ThinkingClock(since: since) }
                    Image(systemName: "chevron.right").font(.system(size: 9)).foregroundColor(.thinkingInk)
                }
                .padding(inset(10, 0))
                .frame(height: Pixels(22))
                .background(Color.thinkingTint)
                .cornerRadius(Pixels(11))
            }
            .buttonStyle(.plain)
            .cornerRadius(Pixels(11))
            .focused($focused)
            .onAppear(perform: appear)
            .accessibilityLabel(spoken)
            .accessibilityIdentifier("block-header-\(id)")
            .help(spoken)
        } else {
            Button {
                press()
            } label: {
                HStack(spacing: Pixels(8)) {
                    Image(systemName: "brain").font(.system(size: 12)).foregroundColor(.thinkingInk)
                    Text(verbatim: name).font(size: 12).foregroundColor(.thinkingInk)
                    if let time { Text(verbatim: time).font(size: 12).foregroundColor(.thinkingInk) }
                    if let since { ThinkingClock(since: since) }
                    Spacer(minLength: Pixels(8))
                    Image(systemName: "chevron.down").font(.system(size: 10)).foregroundColor(.thinkingInk)
                }
                .frame(maxWidth: .infinity)
                .contentShape(.focusEffect, ringShape(7))
            }
            .buttonStyle(.plain)
            .focused($focused)
            .onAppear(perform: appear)
            .accessibilityLabel(spoken)
            .accessibilityIdentifier("block-header-\(id)")
        }
    }
}

/// The seconds a thought has taken so far. It keeps its own clock, so a tick redraws the number alone.
struct ThinkingClock: Component {
    let since: Date
    @State private var now = Date.distantPast

    var content: some ElementGroup {
        let since = since, clock = $now
        let elapsed = max(0, max(now, Date()).timeIntervalSince(since)).rounded(.down)
        Text(verbatim: StepChip.duration(elapsed) ?? "").font(size: 12).foregroundColor(.thinkingInk)
            .task(id: since) {
                while !Task.isCancelled {
                    clock.wrappedValue = Date()
                    let elapsed = max(0, -since.timeIntervalSinceNow)
                    try? await Task.sleep(for: .seconds(1 - elapsed.truncatingRemainder(dividingBy: 1)))
                }
            }
    }
}

struct NoticeRow: Component, @MainActor Equatable {
    let id: String
    let kind: NoticeKind
    let text: String

    static func == (l: NoticeRow, r: NoticeRow) -> Bool {
        l.id == r.id && l.kind == r.kind && l.text == r.text
    }

    var content: some ElementGroup {
        let blockKind: BlockKind = kind == .error ? .error : .notice
        BlockChrome(kind: blockKind, title: text, id: id)
    }
}

/// Answer again, under the last reply; without `blockID` only its place, which it keeps while the reply runs.
/// The closure is a function of the host, so `==` compares the id only.
struct RerunRow: Component, @MainActor Equatable {
    let blockID: String?
    let onRerun: () -> Void

    static func == (l: RerunRow, r: RerunRow) -> Bool { l.blockID == r.blockID }

    var content: some ElementGroup {
        let onRerun = onRerun
        VStack(alignment: .leading, spacing: 0) {
            if blockID != nil { IconButton(.answerAgain, id: "rerun") { onRerun() } }
        }
        .frame(height: Pixels(28))
    }
}

/// The bubble that asks whether a repeating reply goes on: the notice, with Continue and Stop. The closures are functions
/// of the host, so `==` leaves them out.
struct LoopPauseRow: Component, @MainActor Equatable {
    let noticeID: String
    let text: String
    var lastOfRun = true
    let onContinue: () -> Void
    let onStop: () -> Void

    static func == (l: LoopPauseRow, r: LoopPauseRow) -> Bool {
        l.noticeID == r.noticeID && l.text == r.text && l.lastOfRun == r.lastOfRun
    }

    var content: some ElementGroup {
        let onContinue = onContinue, onStop = onStop, lastOfRun = lastOfRun
        VStack(alignment: .leading, spacing: Pixels(20)) {
            Text(verbatim: "\(text) \(ChatSession.pauseQuestion)").font(size: 14).lineSpacing(TextSpacing.prose)
                .accessibilityIdentifier("block-\(noticeID)")
            HStack(spacing: Pixels(8)) {
                Button("Continue") { onContinue() }
                    .buttonStyle(BubbleButtonStyle(primary: true))
                    .cornerRadius(Pixels(8))
                    .focusBorder(.onAccent, width: Pixels(2))
                    .accessibilityIdentifier("loop-continue")
                Button("Stop") { onStop() }
                    .buttonStyle(BubbleButtonStyle())
                    .cornerRadius(Pixels(8))
                    .accessibilityIdentifier("loop-stop")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("loop-pause")
        }
        .padding(inset(BubbleMetrics.paddingH, 14))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .center) { BubbleShape.shape(.reply, lastOfRun: lastOfRun).fill(Color.bubbleFill) }
        .frame(maxWidth: Pixels(BubbleMetrics.maxWidth), alignment: .leading)
    }
}
