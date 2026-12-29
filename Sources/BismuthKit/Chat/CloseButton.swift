import MetalUI

/// The x at the top right of the task card, the model picker and model settings: all close with Escape too, and the
/// help says so.
struct CloseButton: Component {
    let label: String
    let id: String
    let action: @MainActor () -> Void

    var content: some ElementGroup {
        let action = action
        Button { action() } label: {
            Image(systemName: "xmark").font(.system(size: 10)).foregroundColor(.mutedInk).padding(Pixels(6))
                .contentShape(.focusEffect, ringShape(7))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
        .help("Close (Esc)")
    }
}
