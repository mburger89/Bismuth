import BismuthCore
import Foundation
import MetalUI

/// The words of the queue.
enum QueueWords {
    /// The line under the queued messages.
    static func label(count: Int) -> String {
        count == 1 ? "Queued, not sent yet" : "\(count) queued, not sent yet"
    }

    /// What the clock beside that line says when pointed at, while a reply runs.
    static func sendsAfter(count: Int) -> String {
        count == 1 ? "Sends after this reply" : "Sends together after this reply"
    }

    /// What a taken message says: the taker's label is the device or app ("iPhone", "Terminal").
    static func editing(_ label: String) -> String {
        switch label {
        case "": "Editing elsewhere"
        case "Terminal": "Editing in Terminal"
        default: "Editing on \(label)"
        }
    }
}

/// One message waiting behind the reply: an outlined bubble with Edit, Steer (or Send when idle) and Remove beside it.
/// Edit, like a click on the text, moves the message back into the box. A streamed word leaves it alone.
struct QueuedRow<Host: ChatHost>: Component, @MainActor Equatable {
    let item: QueuedMessage
    let generating: Bool
    let offersSteer: Bool
    let host: Host

    static func == (a: Self, b: Self) -> Bool {
        a.item == b.item && a.generating == b.generating && a.offersSteer == b.offersSteer && a.host === b.host
    }

    var content: some ElementGroup {
        let item = item, host = host, model = host.ui.composer
        let id = item.id
        HStack(alignment: .center, spacing: Pixels(8)) {
            Spacer(minLength: 0)
            switch item.state {
            case .queued:
                HStack(spacing: Pixels(2)) {
                    edit(id, model: model)
                    if generating {
                        if offersSteer {
                            icon(.steer, id: "queue-steer-\(id)", ink: .accentFill) {
                                if case .refused(let line) = host.steerQueued(id) { model.showError(line) }
                            }
                        }
                    } else {
                        icon(.send, id: "queue-send-\(id)", ink: .accentFill) {
                            if let line = host.sendQueue() { model.showError(line) } else { host.ui.sendReveal += 1 }
                        }
                    }
                    icon(.remove, id: "queue-delete-\(id)", ink: .mutedInk) { host.deleteQueued(id) }
                }
            case .steering:
                Text("Steering\u{2026}").font(size: 12).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("queue-steering-\(id)")
            case .taken(_, let label):
                Text(verbatim: QueueWords.editing(label)).font(size: 12).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("queue-taken-\(id)")
            }
            bubble(model: model)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queue-row-\(id)")
        // The limit is on the whole row, icons included, so the bubble hugs its text and they stay beside it.
        .bubbleWidth(extra: 92, trailing: true)
    }

    private func edit(_ id: String, model: ComposerModel) -> some ElementGroup {
        icon(.edit, id: "queue-edit-\(id)", ink: .accentFill) { model.pullBack(id) }
    }

    private func icon(_ icon: HelpIcon, id: String, ink: Color, action: @escaping @MainActor () -> Void) -> some ElementGroup {
        IconButton(icon, id: id, size: 24, ink: ink, action: action)
    }

    /// Clicking the text is Edit; a taken message can't be clicked. While it steers, the icons are gone, so Edit and
    /// Remove stay as actions of the bubble.
    @ElementBuilder private func bubble(model: ComposerModel) -> some ElementGroup {
        let id = item.id, host = host
        switch item.state {
        case .queued:
            Button { model.pullBack(id) } label: { bubbleLabel }
                .buttonStyle(.plain)
                .cornerRadius(Pixels(18))
                .accessibilityIdentifier("queue-text-\(id)")
        case .steering:
            Button { model.pullBack(id) } label: { bubbleLabel }
                .buttonStyle(.plain)
                .cornerRadius(Pixels(18))
                .accessibilityAction(named: "Edit") { model.pullBack(id) }
                .accessibilityAction(named: "Remove") { host.deleteQueued(id) }
                .accessibilityIdentifier("queue-text-\(id)")
        case .taken:
            bubbleLabel
        }
    }

    private var bubbleLabel: some ElementGroup {
        let item = item
        return HStack(spacing: Pixels(6)) {
            if !item.text.isEmpty { Text(verbatim: item.text).font(size: 14).lineLimit(4).truncationMode(.tail).lineSpacing(TextSpacing.prose) }
            if !item.images.isEmpty { Text(verbatim: "\u{1F5BC} \(item.images.count)").font(size: 12).foregroundColor(.mutedInk) }
        }
        // As tall as the other bubbles: under 36 pt the 18 pt corners would be drawn as a path, which MetalUI can't move
        // without laying the row out again.
        .padding(inset(BubbleMetrics.paddingH, BubbleMetrics.paddingV))
        .background(alignment: .center) {
            let shape = BubbleShape.shape(.sent, lastOfRun: true)
            ZStack {
                shape.fill(Color.accentFill.opacity(0.15))
                // Inside the edge. A stroke centred on it, half in, covers two half pixels at 1x.
                shape.strokeBorder(Color.accentFill, lineWidth: Pixels(1))
            }
        }
    }
}

/// The one line under the queued messages.
struct QueueLabelRow: Component, @MainActor Equatable {
    let count: Int
    let generating: Bool

    static func == (a: Self, b: Self) -> Bool { a.count == b.count && a.generating == b.generating }

    var content: some ElementGroup {
        let count = count, generating = generating
        HStack(spacing: Pixels(6)) {
            Spacer(minLength: 0)
            Text(verbatim: QueueWords.label(count: count)).font(size: 11).foregroundColor(.mutedInk)
                .accessibilityHint(generating ? QueueWords.sendsAfter(count: count) : "")
                .accessibilityIdentifier("queue")
            Image(systemName: HelpIcon.queued.symbol).font(.system(size: 11)).foregroundColor(.mutedInk)
                .help(generating ? QueueWords.sendsAfter(count: count) : HelpIcon.queued.words)
        }
    }
}
