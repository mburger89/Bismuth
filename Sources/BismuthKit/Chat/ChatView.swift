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
            TaskCardView(host: host).equatable()
            ZStack(alignment: .bottom) {
                TranscriptView(host: host, bottomInset: inset, cornerRadius: style.cornerRadius).equatable()
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        ComposerView(host: host, model: host.ui.composer, style: style).equatable()
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("composer.bar")
                    .glassControl(style: style, cornerRadius: style.cornerRadius)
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

/// The scrolling block list, pinned to the bottom with `defaultScrollAnchor(.bottom)` (MetalUI G6). A block's
/// collapse is kept in the host's UI state by block id, so it survives re-render; blocks the user has not toggled use
/// `ChatBlockView.defaultCollapsed`.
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
    static var rowMargin: Float { 16 }

    var content: some ElementGroup {
        let blocks = host.log.blocks
        let steeredIDs = host.log.steeredUserIDs
        let defaults = Self.defaults(blocks)
        let waiting = ToolSteps.waitingIDs(in: blocks)
        let ui = host.ui
        let overrides = Binding(get: { ui.overrides }, set: { ui.overrides = $0 })
        let cache = ui.markdownCache
        let imageProvider = ui.answerImageProvider
        let generating = host.isGenerating
        let pausedNoticeID = host.pausedNoticeID
        let rows = TranscriptRow.rows(blocks, cache: cache, rerunAfter: generating ? nil : Self.lastReplyID(blocks),
                                      pauseAfter: pausedNoticeID)
        let host = host
        let onEdit: ((String, String) -> Void)? = generating ? nil : { id, text in host.edit(id, newText: text) }
        let viewportInset = Self.viewportInset(cornerRadius: cornerRadius)
        let rowPadding = inset(Self.rowMargin, 12)
        // The viewport already ends `viewportInset` above the island's bottom, so the bar clears the last row by what is left.
        let bottomMargin = max(0, Float(bottomInset) - viewportInset)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Pixels(10)) {
                ForEach(rows) { row in
                    switch row {
                    case .block(let block):
                        ChatBlockView(block: block,
                                      collapsed: Self.binding(for: block.id, default: defaults[block.id], overrides: overrides),
                                      ui: ui, onEdit: onEdit,
                                      onApprove: { id, always in host.approve(id, always: always) },
                                      onDeny: { id in host.deny(id) },
                                      onPictureHidden: { id, hidden in host.setPictureHidden(id, hidden: hidden) },
                                      defaultCollapsed: defaults[block.id],
                                      steps: block.isCompaction ? ui.compactionSteps(for: block.id, in: blocks) : 0,
                                      steered: steeredIDs.contains(block.id), waiting: waiting.contains(block.id)).equatable()
                    case .replyPiece(let blockID, let block):
                        ReplyPiece(blockID: blockID, block: block, imageProvider: imageProvider).equatable()
                    case .rerun(let blockID):
                        RerunRow(blockID: blockID, onRerun: { host.rerunLast() }).equatable()
                    case .loopPause(let noticeID):
                        LoopPauseRow(noticeID: noticeID, onContinue: { host.continueReply() }, onStop: { host.stop() }).equatable()
                    }
                }
            }
            .padding(rowPadding)
        }
        .defaultScrollAnchor(.bottom)
        .padding(Edges(top: Pixels(viewportInset), right: Pixels(0), bottom: Pixels(viewportInset), left: Pixels(0)))
        .accessibilityIdentifier("transcript")
        .contentMargins(.bottom, Pixels(bottomMargin), for: .scrollContent)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The last assistant reply, when no user message follows it: the one that gets Rerun.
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

    /// Each collapsible block's default collapse; a thinking block collapses once assistant text follows it.
    static func defaults(_ blocks: [ChatBlock]) -> [String: Bool] {
        var out: [String: Bool] = [:]
        var textFollows = false
        for block in blocks.reversed() {
            if let d = ChatBlockView.defaultCollapsed(block, textFollows: textFollows) { out[block.id] = d }
            if case .assistantText = block { textFollows = true }
        }
        return out
    }

    private static func binding(for id: String, default value: Bool?, overrides: Binding<[String: Bool]>) -> Binding<Bool>? {
        guard let value else { return nil }
        return Binding(get: { overrides.wrappedValue[id] ?? value }, set: { overrides.wrappedValue[id] = $0 })
    }
}
