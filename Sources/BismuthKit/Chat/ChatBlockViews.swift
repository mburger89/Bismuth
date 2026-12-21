// Adapted from Alloy ChatBlockViews.swift at ff5563e
import BismuthCore
import Foundation
import MetalUI

/// Dispatches one block to its view, identified `block-<id>`. `collapsed` drives the chrome of the collapsible kind
/// (thinking).
struct ChatBlockView: Component, @MainActor Equatable {
    let block: ChatBlock
    var collapsed: Binding<Bool>?
    /// The transcript's UI state; the user bubble's inline editor lives here, not in the lazy row.
    let ui: ChatUIState
    /// Resubmits a user message with new text; nil while a reply streams (no edit then).
    var onEdit: ((String, String) -> Void)?
    /// Approve (always or once) and deny, for a tool block that waits for the user; nil where the host cannot.
    var onApprove: ((String, Bool) -> Void)?
    var onDeny: ((String) -> Void)?
    /// Hides or shows a tool block's picture; nil where the host cannot.
    var onPictureHidden: ((String, Bool) -> Void)?
    /// The block's collapse before the user toggled it. The `collapsed` binding falls back to it, and it moves without
    /// the block changing (a thinking row collapses once text follows), so `==` compares it.
    var defaultCollapsed: Bool?
    /// A compaction block's divider count (`ChatUIState.compactionSteps`); 0 for any other block.
    var steps = 0
    /// A user message that was sent into a running reply (`ChatLog.steeredUserIDs`); it gets a caption.
    var steered = false
    /// A tool block marked running that is only waiting for an earlier call of its reply.
    var waiting = false

    /// Equal while every stored input that shapes the output is: the block by value, the class input by identity, the
    /// default collapse, and which bindings and closures are present. A binding's value is not compared: the body
    /// reads it through `@Observable` (`ChatUIState.overrides`), which re-evaluates the row whatever `==` says.
    static func == (l: ChatBlockView, r: ChatBlockView) -> Bool {
        l.block == r.block && l.steps == r.steps && l.steered == r.steered && l.waiting == r.waiting && l.ui === r.ui && l.defaultCollapsed == r.defaultCollapsed
            && (l.collapsed == nil) == (r.collapsed == nil) && (l.onEdit == nil) == (r.onEdit == nil)
            && (l.onApprove == nil) == (r.onApprove == nil) && (l.onDeny == nil) == (r.onDeny == nil)
            && (l.onPictureHidden == nil) == (r.onPictureHidden == nil)
    }

    var content: some ElementGroup {
        VStack(alignment: .leading, spacing: 0) {
            switch block {
            case .user(let id, let text, let images): UserBubble(blockID: id, text: text, images: images, ui: ui, onEdit: onEdit, steered: steered).equatable()
            case .assistantText: Spacer(minLength: 0).frame(height: 0)   // rendered as `ReplyPiece` rows
            case .thinking(let id, let text): ThinkingRow(id: id, text: text, collapsed: collapsed, defaultCollapsed: defaultCollapsed).equatable()
            case .notice(_, let kind, let text): NoticeRow(id: block.id, kind: kind, text: text).equatable()
            case .tool(let id, let record):
                ToolBlockView(id: id, record: record, ui: ui, onApprove: onApprove, onDeny: onDeny,
                              onPictureHidden: onPictureHidden, waiting: waiting).equatable()
            case .compaction(let id, let record): CompactionDivider(id: id, record: record, steps: steps, ui: ui).equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("block-\(block.id)")
    }

    /// Whether a block starts collapsed: thinking once text follows it in the transcript. `nil` for blocks with no
    /// chrome toggle.
    static func defaultCollapsed(_ block: ChatBlock, textFollows: Bool) -> Bool? {
        switch block {
        case .thinking: return textFollows
        default: return nil
        }
    }
}

/// A user message: its text on the sidebar fill, with an Edit action that swaps in an inline editor. The editor's
/// draft lives in `ChatUIState` (a lazy row's own `@State` is dropped after it stays off screen).
struct UserBubble: Component, @MainActor Equatable {
    let blockID: String
    let text: String
    var images: [ImageAttachment] = []
    let ui: ChatUIState
    var onEdit: ((String, String) -> Void)?
    var steered = false

    /// Every input but the closure's value: `ui.editingID` and `ui.editDraft` are read through `@Observable`.
    static func == (l: UserBubble, r: UserBubble) -> Bool {
        l.blockID == r.blockID && l.text == r.text && l.images == r.images && l.steered == r.steered && l.ui === r.ui && (l.onEdit == nil) == (r.onEdit == nil)
    }

    var content: some ElementGroup {
        let ui = ui, blockID = blockID, text = text, onEdit = onEdit, images = images
        // No editor while a reply streams (`onEdit` is nil then); the draft stays in `ui` for when it ends.
        let editing = ui.editingID == blockID && onEdit != nil
        let draft = Binding<String>(get: { ui.editDraft }, set: { ui.editDraft = $0 })
        HStack(spacing: 0) {
            Spacer(minLength: Pixels(60))
            VStack(alignment: .leading, spacing: Pixels(4)) {
                if editing {
                    TextField("Message", text: draft, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...8)
                        .accessibilityIdentifier("edit-field-\(blockID)")
                    HStack(spacing: Pixels(8)) {
                        Button("Cancel") { ui.editingID = nil }
                            .accessibilityIdentifier("edit-cancel-\(blockID)")
                        Button("Save") {
                            let new = ui.editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            ui.editingID = nil
                            if !new.isEmpty, new != text { onEdit?(blockID, new) }
                        }
                        .accessibilityIdentifier("edit-save-\(blockID)")
                    }
                } else {
                    // Pictures sit side by side; each video is a strip as wide as the row allows, so they stack.
                    let pictures = images.filter { $0.clip == nil }
                    if !pictures.isEmpty {
                        HStack(alignment: .top, spacing: Pixels(8)) {
                            ForEach(pictures) { image in ImageThumbnail(attachment: image, ui: ui) }
                        }
                    }
                    ForEach(images.filter { $0.clip != nil }) { image in
                        if let clip = image.clip {
                            VideoAttachmentView(attachment: image, clip: clip, ui: ui).equatable()
                        }
                    }
                    if !text.isEmpty { Text(text).font(size: 13) }
                    if steered {
                        Text("Sent while working").font(size: 11).foregroundColor(.mutedInk)
                            .accessibilityIdentifier("steered-caption")
                    }
                    if onEdit != nil {
                        Button { ui.editDraft = text; ui.editingID = blockID } label: {
                            Text("Edit").font(size: 11).foregroundColor(.mutedInk)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("edit-\(blockID)")
                    }
                }
            }
            .padding(inset(12, 8))
            .background(.cardFill)
            .cornerRadius(Pixels(10))
        }
    }
}

struct ThinkingRow: Component, @MainActor Equatable {
    let id: String
    let text: String
    let collapsed: Binding<Bool>?
    /// What `collapsed` falls back to: it moves when text follows the thinking, with the block unchanged.
    var defaultCollapsed: Bool?

    /// `collapsed` is read through `@Observable` (the chrome's body), so only its presence and its default are compared.
    static func == (l: ThinkingRow, r: ThinkingRow) -> Bool {
        l.id == r.id && l.text == r.text && (l.collapsed == nil) == (r.collapsed == nil)
            && l.defaultCollapsed == r.defaultCollapsed
    }

    var content: some ElementGroup {
        BlockChrome(kind: .thinking, title: "Thinking", collapsed: collapsed, id: id) {
            if !text.isEmpty {
                Text(verbatim: text).font(size: 12).italic().foregroundColor(.mutedInk)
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
        BlockChrome(kind: blockKind, title: text, id: id) { Spacer(minLength: 0).frame(height: 0) }
    }
}

/// The Rerun action under the last assistant reply. The closure is a function of the host, so `==` compares the id only.
struct RerunRow: Component, @MainActor Equatable {
    let blockID: String
    let onRerun: () -> Void

    static func == (l: RerunRow, r: RerunRow) -> Bool { l.blockID == r.blockID }

    var content: some ElementGroup {
        let onRerun = onRerun
        Button { onRerun() } label: {
            Text("Rerun").font(size: 11).foregroundColor(.mutedInk)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("rerun")
    }
}

/// Continue and Stop under the notice that paused a repeating reply. The closures are functions of the host, so `==` compares
/// the notice id only.
struct LoopPauseRow: Component, @MainActor Equatable {
    let noticeID: String
    let onContinue: () -> Void
    let onStop: () -> Void

    static func == (l: LoopPauseRow, r: LoopPauseRow) -> Bool { l.noticeID == r.noticeID }

    var content: some ElementGroup {
        let onContinue = onContinue, onStop = onStop
        HStack(spacing: Pixels(8)) {
            Button("Continue") { onContinue() }.accessibilityIdentifier("loop-continue")
            Button("Stop") { onStop() }.accessibilityIdentifier("loop-stop")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("loop-pause")
    }
}
