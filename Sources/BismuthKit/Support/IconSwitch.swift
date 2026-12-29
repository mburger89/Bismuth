import MetalUI

/// An on-off setting shown as an icon: a switch to VoiceOver. On and off differ in shape as well as colour.
struct IconSwitch: Component {
    struct Symbols {
        let off: String
        let on: String
    }

    static let secret = Symbols(off: "lock.open", on: "lock.fill")
    static let safe = Symbols(off: "shield", on: "checkmark.shield.fill")

    let icon: HelpIcon
    let symbols: Symbols
    let onHelp: String
    let label: String
    let isOn: Binding<Bool>
    let id: String
    @State var hovered = false

    /// `label` names what is switched where the icon's words don't.
    init(_ icon: HelpIcon, symbols: Symbols, onHelp: String, label: String? = nil, isOn: Binding<Bool>, id: String) {
        self.icon = icon
        self.symbols = symbols
        self.onHelp = onHelp
        self.label = label ?? icon.words
        self.isOn = isOn
        self.id = id
    }

    var content: some ElementGroup {
        let hover = $hovered
        Toggle(isOn: isOn) { Text(verbatim: label) }
            .toggleStyle(IconToggleStyle(symbols: symbols, hovered: hovered))
            .onHover { hover.wrappedValue = $0 }
            .help(isOn.wrappedValue ? onHelp : icon.words)
            .accessibilityLabel(label)
            .accessibilityIdentifier(id)
    }
}

private struct IconToggleStyle: ToggleStyle {
    let symbols: IconSwitch.Symbols
    let hovered: Bool

    func makeBody(configuration: Configuration) -> some ElementGroup {
        Image(systemName: configuration.isOn ? symbols.on : symbols.off)
            .font(.system(size: 14))
            .foregroundColor(configuration.isOn ? .accentFill : .mutedInk)
            .frame(width: Pixels(28), height: Pixels(28))
            .background(hovered ? Color.hoverFill : Color.clear)
            .cornerRadius(Pixels(7))
    }
}
