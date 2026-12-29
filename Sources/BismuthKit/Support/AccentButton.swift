import MetalUI

/// A sheet's main button: the accent fill, with its own ink.
struct AccentButton: Component {
    let title: String
    let id: String
    let isDisabled: Bool
    let action: @MainActor () -> Void

    var content: some ElementGroup {
        let action = action
        Button { action() } label: {
            Text(verbatim: title).font(size: 13).foregroundColor(.onAccent)
                .padding(inset(14, 6))
                .background(Color.accentFill)
                .cornerRadius(Pixels(7))
        }
        .buttonStyle(.plain)
        .cornerRadius(Pixels(7))
        .focusBorder(.onAccent, width: Pixels(2))
        .disabled(isDisabled)
        .accessibilityIdentifier(id)
    }
}
