import BismuthCore
import Foundation
import MetalUI

/// The messages waiting behind a running reply, above the box: a row each, with Steer (or Send when idle) and a delete
/// button. It takes the items by value and never reads the draft, so a keystroke leaves it alone.
struct QueueList<Host: ChatHost>: Component, @MainActor Equatable {
    let items: [QueuedMessage]
    let generating: Bool
    let host: Host
    let model: ComposerModel
    let style: AppearanceStyle

    static func == (a: Self, b: Self) -> Bool {
        a.items == b.items && a.generating == b.generating && a.host === b.host && a.model === b.model && a.style == b.style
    }

    var content: some ElementGroup {
        let items = items, generating = generating, host = host, model = model, style = style
        VStack(alignment: .leading, spacing: Pixels(4)) {
            ForEach(items) { item in
                row(item, generating: generating, host: host, model: model, style: style)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queue")
    }

    /// The text (up to two lines) with its image count, then what the row's state allows.
    private func row(_ item: QueuedMessage, generating: Bool, host: Host, model: ComposerModel,
                     style: AppearanceStyle) -> some ElementGroup {
        let id = item.id
        return HStack(alignment: .center, spacing: Pixels(8)) {
            switch item.state {
            case .queued, .steering:
                Button { model.pullBack(id) } label: { label(item) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("queue-text-\(id)")
            case .taken:
                label(item)
            }
            Spacer(minLength: 0)
            switch item.state {
            case .queued:
                if generating {
                    Button("Steer") { if case .refused(let line) = host.steerQueued(id) { model.showError(line) } }
                        .buttonStyle(PillButtonStyle(style: style))
                        .accessibilityIdentifier("queue-steer-\(id)")
                } else {
                    Button("Send") { if let line = host.sendQueue() { model.showError(line) } }
                        .buttonStyle(PillButtonStyle(style: style))
                        .accessibilityIdentifier("queue-send-\(id)")
                }
                deleteButton(id, host: host)
            case .steering:
                Text("Steering\u{2026}").font(size: 12).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("queue-steering-\(id)")
                deleteButton(id, host: host)
            case .taken(_, let label):
                Text(Self.editingLine(label)).font(size: 12).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("queue-taken-\(id)")
            }
        }
        .padding(inset(8, 4))
        .background(Color.cardFill)
        .cornerRadius(Pixels(Float(style.cornerRadius)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queue-row-\(id)")
    }

    /// What a taken row says: the taker's label is the device or app ("iPhone", "Terminal").
    static func editingLine(_ label: String) -> String {
        switch label {
        case "": "Editing elsewhere"
        case "Terminal": "Editing in Terminal"
        default: "Editing on \(label)"
        }
    }

    private func label(_ item: QueuedMessage) -> some ElementGroup {
        HStack(spacing: Pixels(6)) {
            if !item.text.isEmpty { Text(verbatim: item.text).font(size: 13).lineLimit(2).truncationMode(.tail) }
            if !item.images.isEmpty { Text(verbatim: "\u{1F5BC} \(item.images.count)").font(size: 12).foregroundColor(.mutedInk) }
        }
    }

    private func deleteButton(_ id: String, host: Host) -> some ElementGroup {
        Button("\u{00D7}") { host.deleteQueued(id) }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete")
            .accessibilityIdentifier("queue-delete-\(id)")
    }
}
