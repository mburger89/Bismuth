import MetalUI

/// A group of settings on the grey card fill. Rows stand under one another with a ``SettingsRule`` between them.
struct SettingsCard<Rows: ElementGroup>: Component {
    let rows: Rows

    init(@ElementBuilder rows: () -> Rows) { self.rows = rows() }

    var content: some ElementGroup {
        VStack(alignment: .leading, spacing: Pixels(0)) { rows }
            .padding(inset(16, 0))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.cardFill)
            .cornerRadius(Pixels(10))
    }
}

/// The line between two rows of a card.
struct SettingsRule: Component {
    var content: some ElementGroup {
        Box().frame(maxWidth: .infinity).frame(height: Pixels(1)).background(Color.markdownRule)
    }
}

/// The line above a card, with room for icons at its end.
struct SettingsHeader<Trailing: ElementGroup>: Component {
    let title: String
    let trailing: Trailing

    init(_ title: String, @ElementBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var content: some ElementGroup {
        HStack(spacing: Pixels(4)) {
            Text(verbatim: title).font(size: 12).foregroundColor(.mutedInk)
            Spacer()
            trailing
        }
        .frame(maxWidth: .infinity, minHeight: Pixels(28))
        .padding(Edges(top: Pixels(14), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
    }
}

extension SettingsHeader where Trailing == EmptyGroup {
    init(_ title: String) { self.init(title) { EmptyGroup() } }
}

/// A switch without a visible label: its row's title stands beside it.
struct SettingsSwitch: Component {
    let title: String
    let isOn: Binding<Bool>
    let id: String

    var content: some ElementGroup {
        Toggle(isOn: isOn) { Text(verbatim: title) }
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityIdentifier(id)
    }
}

/// A further line of a ``SettingsRow``.
struct SettingsFact {
    /// `title`: beside the title. `status`: on the status line, after a comma. `below`: its own line under them.
    /// `wide`: under the whole row, control and all.
    enum Place { case title, status, below, wide }

    let text: String
    var ink: Color = .mutedInk
    var id: String? = nil
    var place = Place.below
}

/// One setting: a title with an optional line under it, and the control at the end. `help` explains the whole row: it is
/// the tooltip and the VoiceOver hint of everything in it.
struct SettingsRow<Control: ElementGroup>: Component {
    let title: String
    let status: String?
    let help: String?
    /// A fact shown beside the title, as an icon with its words.
    var tag: HelpIcon? = nil
    /// Quiet words on the title's line.
    var detail: String? = nil
    var facts: [SettingsFact] = []
    var statusInk: Color = .mutedInk
    var titleInk: Color? = nil
    var monospaced = false
    /// 1 cuts a long title (a path) in its middle; nil wraps it.
    var titleLines: Int? = nil
    var titleID: String? = nil
    var statusID: String? = nil
    /// The control carries the title as its name, so VoiceOver does not read it twice.
    var controlIsNamed = false
    /// A row with a switch: a click on the title flips it too, and the title dims with the switch.
    var toggle: Binding<Bool>? = nil
    /// Without a card's margins and row height, for a panel that spaces its own rows.
    var compact = false
    @Environment(\.isEnabled) var isEnabled
    let control: Control

    init(title: String, status: String? = nil, help: String? = nil, tag: HelpIcon? = nil, detail: String? = nil,
         statusInk: Color = .mutedInk, titleInk: Color? = nil, monospaced: Bool = false, titleLines: Int? = nil, titleID: String? = nil,
         statusID: String? = nil, facts: [SettingsFact] = [], toggle: Binding<Bool>? = nil, compact: Bool = false,
         @ElementBuilder control: () -> Control) {
        self.toggle = toggle
        self.compact = compact
        self.facts = facts
        self.title = title
        self.status = status
        self.help = help
        self.tag = tag
        self.detail = detail
        self.statusInk = statusInk
        self.titleInk = titleInk
        self.monospaced = monospaced
        self.titleLines = titleLines
        self.titleID = titleID
        self.statusID = statusID
        self.control = control()
    }

    var content: some ElementGroup {
        if let help {
            row.help(help)
        } else {
            row
        }
    }

    private var titleText: Text {
        Text(verbatim: title)
            .font(monospaced ? .system(size: 12, design: .monospaced) : .system(size: 13))
            .foregroundColor(titleInk ?? (toggle != nil && !isEnabled ? .mutedInk : .primary))
    }

    private var row: some ProposalElementGroup {
        VStack(alignment: .leading, spacing: Pixels(0)) {
            HStack(spacing: Pixels(8)) {
                lines
                Spacer()
                control
            }
            ForEach(facts(at: .wide), id: \.offset) { line(of: $0.element).padding(Edges(top: Pixels(2), right: Pixels(0), bottom: Pixels(0), left: Pixels(0))) }
        }
        .padding(inset(0, compact ? 0 : 8))
        .frame(maxWidth: .infinity, minHeight: Pixels(compact ? 0 : status == nil ? 44 : 56))
    }

    private var lines: some ProposalElementGroup {
        VStack(alignment: .leading, spacing: Pixels(2)) {
            HStack(spacing: Pixels(12)) {
                if let toggle {
                    titleText.lineLimit(titleLines).truncationMode(.middle).accessibilityIdentifier(titleID ?? "")
                        .onTapGesture { if isEnabled { toggle.wrappedValue.toggle() } }
                        .accessibilityHidden(controlIsNamed)
                } else {
                    titleText.lineLimit(titleLines).truncationMode(.middle).accessibilityIdentifier(titleID ?? "")
                        .accessibilityHidden(controlIsNamed)
                }
                if let detail {
                    Text(verbatim: detail).font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
                }
                ForEach(facts(at: .title), id: \.offset) { line(of: $0.element).lineLimit(1) }
                if let tag {
                    HStack(spacing: Pixels(6)) {
                        Image(systemName: tag.symbol).font(.system(size: 12)).accessibilityHidden(true)
                        Text(verbatim: tag.words).font(size: 12)
                    }
                    .foregroundColor(.mutedInk)
                }
            }
            if let status {
                HStack(spacing: Pixels(0)) {
                    Text(verbatim: status).font(size: 12).foregroundColor(statusInk).accessibilityIdentifier(statusID ?? "")
                    ForEach(facts(at: .status), id: \.offset) { fact in
                        Text(verbatim: ", ").font(size: 12).foregroundColor(.mutedInk).accessibilityHidden(true)
                        line(of: fact.element).lineLimit(1)
                    }
                }
            }
            ForEach(facts(at: .below), id: \.offset) { line(of: $0.element) }
        }
    }

    private func facts(at place: SettingsFact.Place) -> [(offset: Int, element: SettingsFact)] {
        Array(facts.filter { $0.place == place }.enumerated())
    }

    private func line(of fact: SettingsFact) -> Text {
        Text(verbatim: fact.text).font(size: 12).foregroundColor(fact.ink).accessibilityIdentifier(fact.id ?? "")
    }
}

extension SettingsRow where Control == SettingsSwitch {
    /// A row whose control is a switch, named by the row's title.
    init(title: String, status: String? = nil, help: String? = nil, tag: HelpIcon? = nil, statusInk: Color = .mutedInk,
         statusID: String? = nil, isOn: Binding<Bool>, id: String, compact: Bool = false) {
        self.init(title: title, status: status, help: help, tag: tag, statusInk: statusInk, statusID: statusID, toggle: isOn,
                  compact: compact) {
            SettingsSwitch(title: title, isOn: isOn, id: id)
        }
        controlIsNamed = true
    }
}

/// A settings page's column, with the margins every page leaves inside the island.
struct SettingsPage<Sections: ElementGroup>: Component {
    /// A page that opens with a card stands further from the tabs than one that opens with a header.
    let startsWithCard: Bool
    let sections: Sections

    init(startsWithCard: Bool = false, @ElementBuilder sections: () -> Sections) {
        self.startsWithCard = startsWithCard
        self.sections = sections()
    }

    var content: some ElementGroup {
        VStack(alignment: .leading, spacing: Pixels(4)) { sections }
            .padding(Edges(top: Pixels(startsWithCard ? 21 : 6), right: Pixels(24), bottom: Pixels(24), left: Pixels(24)))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
