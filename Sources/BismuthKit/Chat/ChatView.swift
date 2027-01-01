// Adapted from Alloy ChatView.swift at ff5563e
import BismuthCore
import Foundation
import MetalUI

/// One chat: the transcript with the composer floating over its bottom edge, one gutter in from the sides and the bottom.
public struct ChatColumn<Host: ChatHost>: Component {
    let host: Host
    let style: AppearanceStyle
    /// The composer bar's height with its gutter above and below, as measured here. Written only when the composer's line count changes it, so typing
    /// within a line leaves this column and the transcript alone. Zero until measured: the first frame uses the estimate, so the last message is
    /// not drawn under the bar for a frame.
    @State var composerHeight: Double = 0

    public init(host: Host) { self.init(host: host, style: .defaults) }

    init(host: Host, style: AppearanceStyle) {
        self.host = host
        self.style = style
        host.ui.composer.host = host
    }

    public var content: some ElementGroup {
        let host = host
        let height = $composerHeight
        let ui = host.ui
        let sheetItem = Binding<SnapshotSheetItem?>(get: { ui.snapshotSheet }, set: { ui.snapshotSheet = $0 })
        let imageItem = Binding<ImageSheetItem?>(get: { ui.imageSheet }, set: { ui.imageSheet = $0 })
        let clipItem = Binding<ClipSheetItem?>(get: { ui.clipSheet }, set: { ui.clipSheet = $0 })
        let style = style
        let inset = composerHeight > 0 ? composerHeight : style.composerBarHeightEstimate
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                TranscriptView(host: host, bottomInset: inset, cornerRadius: style.cornerRadius).equatable()
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        ComposerView(host: host, model: host.ui.composer, style: style).equatable()
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("composer.bar")
                    .glassControl(style: style, cornerRadius: style.cornerRadius, solid: .islandFill, solidRim: false)
                }
                .padding(style.gutterInsets)
                // The bar plus its gutter above and below; the transcript clears it by the bar and one gutter.
                .onGeometryChange(for: Double.self, of: { Double($0.size.height.value) }) { new in
                    if height.wrappedValue != new { height.wrappedValue = new }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: sheetItem) { item in
            SnapshotSheet(id: item.id, record: Self.record(item.id, in: host.log), ui: ui)
        }
        .sheet(item: imageItem) { item in
            ImageSheet(attachment: item.attachment, ui: ui)
        }
        .sheet(item: clipItem) { item in
            ClipSheet(item: item, ui: ui)
        }
    }

    private static func record(_ id: String, in log: ChatLog) -> ToolBlockRecord? {
        for case .tool(let blockID, let record) in log.blocks where blockID == id { return record }
        return nil
    }
}

private extension ChatBlock {
    var isCompaction: Bool { if case .compaction = self { true } else { false } }
}

/// The scrolling block list, pinned to the bottom with `defaultScrollAnchor(.bottom)` (MetalUI G6) once it fills the
/// window. A block's
/// collapse is kept in the host's UI state by block id, so it survives re-render; blocks the user has not toggled use
/// `ChatBlockView.defaultCollapsed`. Steps read both in their own rows.
struct TranscriptView<Host: ChatHost>: Component {
    let host: Host
    /// The scroll content's bottom margin (MetalUI `contentMargins`, G43), so the floating composer never covers the last
    /// block: the bar with its gutter above and below.
    var bottomInset: Double = 0
    /// The island's corner radius: the scroll viewport is inset by it (``viewportInset(cornerRadius:)``) at the top and bottom.
    var cornerRadius: Double = 10

    /// How far the viewport's top and bottom sit from the island's: the corner radius plus 1 pt, so a fractional layout value cannot
    /// reach into a rounded corner.
    static func viewportInset(cornerRadius: Double) -> Float { Float(cornerRadius) + 1 }

    /// The rows' inner margin from the column's edge.
    static var rowMargin: Float { 20 }

    var content: some ElementGroup {
        let blocks = host.log.blocks
        let steeredIDs = host.log.steeredUserIDs
        let defaults = Self.defaults(blocks)
        let seconds = host.log.thinkingSeconds
        let waiting = ToolSteps.waitingIDs(in: blocks)
        let ui = host.ui
        let cache = ui.markdownCache
        let imageProvider = ui.answerImageProvider
        let generating = host.isGenerating
        let thinking = generating ? host.log.thinkingSince : nil
        let taskCard = host.agentKind == nil && (!host.cardState.current.isEmpty || host.canUndoClearTask)
        let pausedNoticeID = host.pausedNoticeID
        let working = host.working
        let day = host.day
        let queued = host.queue.items
        let offersSteer = host.offersSteer
        let rows = TranscriptRow.rows(blocks, cache: cache, rerunAfter: generating ? nil : Self.lastReplyID(blocks),
                                      replying: generating || working != nil,
                                      pauseAfter: pausedNoticeID, taskCard: taskCard, working: working, times: host.log.times,
                                      queued: queued, limit: host.limitNotice)
        // Reading which steps are open here lets a row's place follow a toggle.
        let opened: (ChatBlock) -> Bool = { block in
            switch block {
            case .thinking(let id, _): !(ui.overrides[id] ?? defaults[id] ?? true)
            case .tool(let id, _): !(ui.overrides[id] ?? true)
            default: false
            }
        }
        let places = TranscriptRow.places(rows, opened: opened)
        let empty = blocks.isEmpty && !generating && working == nil && !taskCard && queued.isEmpty
        let host = host
        let onEdit: ((String, String) -> Void)? = generating ? nil : { id, text in
            host.edit(id, newText: text)
            ui.sendReveal += 1
        }
        let viewportInset = Self.viewportInset(cornerRadius: cornerRadius)
        let rowPadding = inset(Self.rowMargin, 5)
        // The viewport already ends `viewportInset` above the island's bottom, so the bar clears the last row by what is left.
        let bottomMargin = max(0, Float(bottomInset) - viewportInset)
        // A short chat fills the view and starts at its top. The point short makes MetalUI's bottom alignment apply, which
        // is what takes up following the end again after the user scrolled away. An empty chat has nothing to place, and not
        // reading the height there spares it a second build. The height is the view's own, and the box's margin is taken off
        // here: the box growing changes both in one build.
        let fill: Pixels? = !rows.isEmpty && ui.transcriptHeight > 1
            ? Pixels(max(0, Float(ui.transcriptHeight) - bottomMargin - 1)) : nil
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Pixels(0)) {
                ForEach(rows.indices.map { PlacedRow(row: rows[$0], place: places[$0]) }) { placed in
                    let lastOfRun = placed.place.lastOfRun, top = placed.place.top
                    switch placed.row {
                    case .block(let block):
                        ChatBlockView(block: block, ui: ui, onEdit: onEdit,
                                      steps: block.isCompaction ? ui.compactionSteps(for: block.id, in: blocks) : 0,
                                      steered: steeredIDs.contains(block.id), lastOfRun: lastOfRun).spaced(top)
                    case .steps(let steps):
                        StepsRow(blocks: steps, defaults: Self.values(of: steps, in: defaults), seconds: Self.values(of: steps, in: seconds),
                                 waiting: waiting.intersection(steps.map(\.id)),
                                 // Live only while its clock runs: a tool call being written shows no block yet.
                                 live: thinking.flatMap { open in steps.contains { $0.id == open.id } ? open.id : nil },
                                 since: thinking.flatMap { open in steps.contains { $0.id == open.id } ? open.since : nil },
                                 tail: lastOfRun ? steps.last { TranscriptRow.isBubble(step: $0, opened: opened) }?.id : nil, top: top, ui: ui,
                                 onApprove: { id, always in host.approve(id, always: always) },
                                 onDeny: { id in host.deny(id) },
                                 onPictureHidden: { id, hidden in host.setPictureHidden(id, hidden: hidden) }).equatable()
                    case .replyPiece(let blockID, let block):
                        ReplyPiece(blockID: blockID, block: block, imageProvider: imageProvider, opener: ui.linkOpener, lastOfRun: lastOfRun,
                                   top: top, joinedAbove: placed.place.joinedAbove, joinedBelow: placed.place.joinedBelow).equatable()
                    case .time(let id, let date, let withDay):
                        TimeRow(id: id, date: date, withDay: withDay, day: day).spaced(top)
                    case .rerun(let blockID):
                        RerunRow(blockID: blockID, onRerun: {
                            host.rerunLast()
                            ui.sendReveal += 1
                        }).spaced(top)
                    case .loopPause(let noticeID, let text):
                        LoopPauseRow(noticeID: noticeID, text: text, lastOfRun: lastOfRun,
                                     onContinue: { host.continueReply() }, onStop: { host.stop() }).spaced(top)
                    case .limit(let notice):
                        LimitBubble(notice: notice, lastOfRun: lastOfRun).spaced(top)
                    case .taskCard:
                        TaskCardView(host: host).spaced(top)
                    case .working(let state):
                        WorkingRow(state: state).spaced(top)
                    case .queued(let item):
                        QueuedRow(item: item, generating: generating, offersSteer: offersSteer, host: host).spaced(top)
                    case .queueLabel(let count):
                        QueueLabelRow(count: count, generating: generating).spaced(top)
                    }
                }
            }
            .padding(rowPadding)
            .frame(minHeight: fill, alignment: .topLeading)
            // The end of all of it, for what the user sends: the last row's own end is short of it.
            .id("chat-content")
        }
        .defaultScrollAnchor(.bottom)
        .padding(Edges(top: Pixels(viewportInset), right: Pixels(0), bottom: Pixels(viewportInset), left: Pixels(0)))
        .accessibilityIdentifier("transcript")
        .contentMargins(.bottom, Pixels(bottomMargin), for: .scrollContent)
        // The margin is part of what is measured: the message box grows without moving this view.
        .onGeometryChange(for: SIMD3<Double>.self, of: {
            let frame = $0.frame(in: .global)
            // The padding above and below the scrolled part is not chat.
            let height = frame.size.height.value - 2 * viewportInset
            return SIMD3(Double(frame.origin.y.value + viewportInset), Double(height - bottomMargin), Double(height))
        }) { new in
            ui.chatTop = new.x
            if ui.chatHeight != new.y { ui.chatHeight = new.y }
            if ui.transcriptHeight != new.z { ui.transcriptHeight = new.z }
        }
        // `/task` shows the card, and what the user sends is seen, wherever the chat is scrolled to; from the end it is
        // followed again. One watcher for both: each is built again with every word.
        .onChange(of: SIMD2(ui.cardReveal, ui.sendReveal)) { old, new in
            if new.x != old.x { proxy.scrollTo("task-card", anchor: .bottom) }
            if new.y != old.y { proxy.scrollTo("chat-content", anchor: .bottom) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .center) {
            VStack(spacing: 0) {
                if empty { EmptyChat(modelName: host.readyName, bottomInset: bottomMargin) }
            }
        }
        }
    }

    /// The last assistant reply, when no user message follows it: the one that gets Answer again.
    static func lastReplyID(_ blocks: [ChatBlock]) -> String? {
        for block in blocks.reversed() {
            switch block {
            case .assistantText(let id, _, _): return id
            case .user: return nil
            default: continue
            }
        }
        return nil
    }

    /// The entries of `values` that belong to `blocks`.
    private static func values<Value>(of blocks: [ChatBlock], in values: [String: Value]) -> [String: Value] {
        var out: [String: Value] = [:]
        for block in blocks { out[block.id] = values[block.id] }
        return out
    }

    /// Each collapsible block's default collapse; a thinking block collapses once assistant text or a tool call follows it.
    static func defaults(_ blocks: [ChatBlock]) -> [String: Bool] {
        var out: [String: Bool] = [:]
        var textFollows = false
        for block in blocks.reversed() {
            if let d = ChatBlockView.defaultCollapsed(block, textFollows: textFollows) { out[block.id] = d }
            switch block {
            case .assistantText, .tool: textFollows = true
            default: break
            }
        }
        return out
    }

}

/// A row with its space above, inside one equatable component: an unchanged row is skipped whole, wrapper included.
private struct SpacedRow<Row: Component & Equatable>: Component, @MainActor Equatable {
    let row: Row
    let top: Float

    static func == (l: SpacedRow, r: SpacedRow) -> Bool { l.top == r.top && l.row == r.row }

    var content: some ElementGroup {
        VStack(alignment: .leading, spacing: 0) { row }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Edges(top: Pixels(top), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
    }
}

private extension Component where Self: Equatable {
    @MainActor func spaced(_ top: Float) -> some ElementGroup {
        SpacedRow(row: self, top: top).equatable()
    }
}

private struct PlacedRow: Identifiable {
    let row: TranscriptRow
    let place: RowPlace
    var id: String { row.id }
}

/// What a chat with nothing in it says: the model that is ready, and what can be dropped in.
private struct EmptyChat: Component {
    let modelName: String?
    let bottomInset: Float

    var content: some ElementGroup {
        VStack(spacing: Pixels(6)) {
            if let modelName {
                Text(verbatim: "\(modelName) is ready").font(size: 17)
            }
            Text("Write a message, or drop in a picture, a video or a file.").font(size: 13).foregroundColor(.mutedInk)
                .lineSpacing(TextSpacing.small)
        }
        .padding(Edges(top: Pixels(0), right: Pixels(20), bottom: Pixels(bottomInset), left: Pixels(20)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("empty-chat")
    }
}
