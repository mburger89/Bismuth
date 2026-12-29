import MetalUI

/// A button that is only an icon: its words are the help text and the accessibility label. The hover fill is its own
/// state, so under an `.equatable()` parent pointing at it redraws this button alone.
struct IconButton: Component {
    let icon: HelpIcon
    let words: String
    let id: String
    let size: Double
    let ink: Color
    let isDisabled: Bool
    /// Behind the icon at rest and while the pointer is on it.
    let fill: Color
    let hoverFill: Color
    let shortcut: KeyboardShortcut?
    let cornerRadius: Float
    /// The symbol's point size, where the usual one is larger than drawn.
    let glyph: Double?
    let action: @MainActor () -> Void
    /// What VoiceOver's press does instead of `action`, where a click is guarded and a press is not.
    let press: (@MainActor () -> Void)?
    let label: String
    @State var hovered = false
    @Environment(\.isEnabled) var isEnabled

    /// `help` replaces the icon's words where a row needs its own; `label` keeps a short name under a long help.
    init(_ icon: HelpIcon, help: String? = nil, label: String? = nil, id: String, size: Double = 28, ink: Color = .mutedInk,
         isDisabled: Bool = false, fill: Color = .clear, hoverFill: Color = .hoverFill,
         shortcut: KeyboardShortcut? = nil, cornerRadius: Float = 7, glyph: Double? = nil,
         press: (@MainActor () -> Void)? = nil, action: @escaping @MainActor () -> Void) {
        self.icon = icon
        self.words = help ?? icon.words
        self.label = label ?? help ?? icon.words
        self.id = id
        self.size = size
        self.ink = ink
        self.isDisabled = isDisabled
        self.fill = fill
        self.hoverFill = hoverFill
        self.shortcut = shortcut
        self.cornerRadius = cornerRadius
        self.glyph = glyph
        self.action = action
        self.press = press
    }

    var content: some ElementGroup {
        let action = action
        let hover = $hovered
        let enabled = isEnabled && !isDisabled
        let side = Pixels(Float(size))
        var button = Button { action() } label: {
            Image(systemName: icon.symbol)
                .font(.system(size: glyph ?? (size < 28 ? 12 : 14)))
                .foregroundColor(ink)
                .frame(width: side, height: side)
                .background(enabled && hover.wrappedValue ? hoverFill : fill)
                .cornerRadius(Pixels(cornerRadius))
        }
        .buttonStyle(.plain)
        // The focus ring follows the button's own radius, not the label's.
        .cornerRadius(Pixels(cornerRadius))
        // On the accent an accent ring would not be seen.
        .focusBorder(ink == .onAccent ? .onAccent : .accentFill, width: Pixels(2))
        .keyboardShortcut(shortcut)
        .disabled(isDisabled)
        .onHover { hover.wrappedValue = $0 }
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
        if let press { button = button.accessibilityAction(press) }
        return button.help(words)
    }
}
