import MetalUI

extension SettingsTab {
    var icon: HelpIcon {
        switch self {
        case .models: .modelsTab
        case .permissions: .permissionsTab
        case .mcp: .mcpTab
        case .agents: .agentsTab
        case .serve: .serveTab
        case .phone: .phoneTab
        case .appearance: .appearanceTab
        case .updates: .updatesTab
        }
    }

    /// The tab `step` places along `tabs`, going round at either end.
    func moved(by step: Int, in tabs: [SettingsTab]) -> SettingsTab {
        guard let index = tabs.firstIndex(of: self) else { return self }
        return tabs[((index + step) % tabs.count + tabs.count) % tabs.count]
    }
}

/// The Settings tabs as icons; the open one also shows its name. The arrow keys move between them.
struct SettingsTabs: Component {
    let selection: Binding<SettingsTab>
    let tabs: [SettingsTab]
    /// The tab the keyboard is on; it goes along with the arrows.
    @FocusState var focused: SettingsTab?

    var content: some ElementGroup {
        let selection = selection, tabs = tabs
        let focus = $focused
        let move: @MainActor (Int) -> KeyPress.Result = { step in
            let tab = selection.wrappedValue.moved(by: step, in: tabs)
            selection.wrappedValue = tab
            focus.wrappedValue = tab
            return .handled
        }
        HStack(spacing: Pixels(0)) {
            ForEach(tabs, id: \.self) { tab in
                if tab != tabs.first {
                    // Up to the drawn gap (16 between icons, 12 beside the open tab); less in a narrow window.
                    let beside = tab == selection.wrappedValue
                        || selection.wrappedValue.moved(by: 1, in: tabs) == tab
                    Spacer(minLength: Pixels(1)).frame(maxWidth: Pixels(beside ? 12 : 16))
                }
                SettingsTabButton(tab: tab, selected: selection.wrappedValue == tab, focus: focus) {
                    selection.wrappedValue = tab
                }
            }
            Spacer(minLength: Pixels(0))
        }
        .frame(maxWidth: .infinity)
        .padding(Edges(top: Pixels(9), right: Pixels(12), bottom: Pixels(0),
                       left: Pixels(selection.wrappedValue == tabs.first ? 12 : 16)))
        // A click lands here, so the arrows work straight after it.
        .focusable()
        .onKeyPress(.leftArrow) { move(-1) }
        .onKeyPress(.rightArrow) { move(1) }
    }
}

struct SettingsTabButton: Component {
    let tab: SettingsTab
    let selected: Bool
    let focus: FocusState<SettingsTab?>.Binding
    let action: @MainActor () -> Void
    @State var hovered = false

    var content: some ElementGroup {
        let action = action
        let hover = $hovered
        let words = tab.icon.words
        Button { action() } label: {
            HStack(spacing: Pixels(1)) {
                Image(systemName: tab.icon.symbol).font(.system(size: 14))
                    .frame(width: Pixels(28), height: Pixels(28))
                if selected { Text(verbatim: words).font(size: 13).lineLimit(1).fixedSize() }
            }
            .foregroundColor(selected ? .onAccent : .mutedInk)
            .padding(Edges(top: Pixels(0), right: Pixels(selected ? 12 : 0), bottom: Pixels(0),
                           left: Pixels(selected ? 4 : 0)))
            .frame(minWidth: Pixels(28), minHeight: Pixels(28))
            .background(selected ? Color.accentFill : hover.wrappedValue ? Color.hoverFill : Color.clear)
            .cornerRadius(Pixels(7))
        }
        .buttonStyle(.plain)
        .cornerRadius(Pixels(7))
        .focusBorder(selected ? .onAccent : .accentFill, width: Pixels(2))
        .focused(focus, equals: tab)
        .onHover { hover.wrappedValue = $0 }
        .help(words)
        .accessibilityLabel(words)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings.tab.\(tab)")
    }
}
