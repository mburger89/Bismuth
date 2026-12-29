import BismuthAgents
import BismuthCore
import Foundation
import MetalUI

/// The "Claude and Codex" tab: the two switches, and for each offered agent where its program stands, with the command
/// that helps. Commands are shown and copied, never run.
struct AgentsSettingsView: Component {
    let app: AppModel
    @Environment(\.clipboard) var clipboard
    @Environment(\.controlActiveState) var windowState
    @State private var tick: CopyTick?
    /// The agent whose details popover is open.
    @State private var detailsFor: AgentKind?
    /// Set by a check that brought nothing: when the program's figures were last checked at that time.
    @State private var failedChecks: [AgentKind: Date?] = [:]

    static let intro = "Chats with Claude and Codex are sent to Anthropic or OpenAI, or to another service if you set "
        + "one up in Claude Code or Codex. They go through the program you installed, on your own account. "
        + "Your other chats stay on this Mac."
    static func codexNotes(_ file: String) -> String {
        "Codex also sends your personal notes from ~/.codex/\(file). Bismuth can't turn that off."
    }
    static let deleteNote = "Deleting a chat here leaves the copy that Claude Code or Codex keeps in its own history."
    static let useHelp = intro + " " + deleteNote
    static let copyHelp = "Copy this command"

    /// A program that isn't set up shows only its status and the command.
    static func showsDetails(_ status: AgentStatus?) -> Bool { status == .ready }

    /// What an agent's Details mark says.
    static func agentHelp(_ note: String?) -> String { note.map { $0 + " " + deleteNote } ?? deleteNote }

    /// The line under an agent's limits, or in their place; nil when the rows say it all.
    /// `reported` says how old Claude's figures are; `hasReported`, whether it ever named a limit, passed ones too.
    static func limitsNote(_ kind: AgentKind, hasRows: Bool, checked: Date?, reported: String?, hasReported: Bool,
                           checking: Bool, failed: Bool, blocked: Bool = false, willAsk: Bool = false) -> String? {
        if blocked { return blockedNote }
        let name = kind.name
        let last = checked.map { " " + LimitFigures.checked($0) + "." } ?? ""
        switch kind {
        case .claude where checked == nil && !failed && !checking:
            // No full check yet, or a version that can't be asked: the figures come with replies.
            let arrive = "Claude\u{2019}s arrive with its next reply."
            if hasRows {
                return "New figures arrive with Claude\u{2019}s next reply." + (reported.map { " " + $0 } ?? "")
            }
            // Nothing was asked yet: nothing to say about what there is.
            if !hasReported { return willAsk ? nil : "No limits reported yet. " + arrive }
            return "No current limits reported. " + arrive
        case .claude, .codex:
            // With rows, `checkWords` says it in the header, so they stay where they are.
            if hasRows { return nil }
            if failed { return "Couldn\u{2019}t check just now." + last }
            if checking { return "Checking \(name)\u{2019}s limits\u{2026}" }
            if checked == nil { return nil }
            // An API key or another service has none at all.
            return (kind == .claude && !hasReported ? "No limits reported." : "No current limits reported.") + last
        }
    }

    static let blockedNote = "Bismuth can\u{2019}t ask this Claude Code for its limits until Bismuth is restarted."

    /// What stands beside a program's refresh button while its rows are showing.
    static func checkWords(checking: Bool, failed: Bool) -> String? {
        checking ? "Checking\u{2026}" : failed ? "Couldn\u{2019}t check just now" : nil
    }

    /// A program not asked yet reads as one being asked: the page asks as it appears.
    static func statusText(_ status: AgentStatus?) -> String {
        switch status ?? .checking {
        case .checking: "Checking\u{2026}"
        case .notInstalled: "Not installed"
        case .notSignedIn: "Not signed in"
        case .ready: "Ready"
        }
    }

    /// What to run in Terminal to get from `status` to ready; nil when there is nothing to run.
    static func command(_ kind: AgentKind, _ status: AgentStatus?) -> String? {
        switch status {
        case .notInstalled:
            kind == .claude ? "brew install --cask claude-code" : "brew install --cask codex"
        case .notSignedIn:
            kind == .claude ? "claude auth login" : "codex login"
        case .checking, .ready, nil: nil
        }
    }

    var content: some ElementGroup {
        let app = app
        let isOn = app.agentsOn
        let on = Binding(get: { app.agentsOn }, set: { app.setAgentsOn($0) })
        let search = Binding(get: { app.agentWebSearch }, set: { app.setAgentWebSearch($0) })
        let status = app.agentStatus
        let failed = $failedChecks
        // Only an installed Codex sends anything.
        let notes = status[.codex]?.isInstalled == true ? app.codexNotesFile.map(Self.codexNotes) : nil
        let restart = app.offeredAgents.flatMap { app.limits(of: $0).compactMap(\.resetsAt) }.min()
        // A day or a changed clock starts the sleep anew.
        let wake = RestartWake(at: restart, day: app.listDay)
        let tick = $tick
        ScrollView {
            SettingsPage(startsWithCard: true) {
                SettingsCard {
                    SettingsRow(title: "Use Claude and Codex", help: Self.useHelp, tag: .leavesThisMac,
                                isOn: on, id: "settings.agents.enabled")
                    SettingsRule()
                    SettingsRow(title: "Let them search the web", isOn: search, id: "settings.agents.webSearch")
                        .disabled(!isOn)
                }
                if isOn {
                    ForEach(app.offeredAgents, id: \.self) { kind in
                        agent(kind, status: status[kind], note: kind == .codex ? notes : nil)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("settings.agents")
        .onAppear { Self.refreshLimits(app, failed: failed) }
        .onChange(of: isOn) { _, now in
            if now { Self.refreshLimits(app, failed: failed) } else { failedChecks = [:] }
        }
        // Back from Terminal, where a command shown here was run.
        .onChange(of: windowState) { _, now in if now == .key { Self.refreshLimits(app, failed: failed) } }
        // One sleep until the next limit starts again, so its row goes; no timer.
        .task(id: wake) {
            guard let restart else { return }
            try? await Task.sleep(for: .seconds(max(restart.timeIntervalSinceNow, 0) + 1))
            if !Task.isCancelled { app.refreshListTimes() }
        }
        .task(id: self.tick) { await CopyTick.expire(tick) }
    }

    /// Looks for the programs again, then asks each one whose figures are old.
    private static func refreshLimits(_ app: AppModel, failed: Binding<[AgentKind: Date?]>) {
        Task {
            await app.refreshAgents()
            // Side by side, so neither waits for the other.
            for kind in app.offeredAgents {
                Task {
                    if kind == .claude { await app.claudeVersionKnown() }
                    if app.limitsAreStale(kind) { await check(app, kind, failed: failed) }
                }
            }
        }
    }

    /// Asks a program for its figures, and remembers when nothing came.
    private static func check(_ app: AppModel, _ kind: AgentKind, failed: Binding<[AgentKind: Date?]>) async {
        failed.wrappedValue[kind] = nil
        let before = app.agentLimitsChecked[kind]
        await app.checkLimits(kind)
        // A program that turned out too old has its own words.
        guard app.agentsOn, app.canCheckLimits(kind), app.agentLimitsChecked[kind] == before else { return }
        failed.wrappedValue.updateValue(before, forKey: kind)
    }

    /// Asks a program for its figures without a reply. The last check is in the button's help.
    private func checkButton(_ kind: AgentKind, checked: Date?, checking: Bool, id: String) -> some ElementGroup {
        let name = "Check \(kind.name)\u{2019}s limits now"
        let last = checked.map { " " + LimitFigures.checked($0) } ?? ""
        let app = app
        let failed = $failedChecks
        return IconButton(.again, help: checking ? "Checking \(kind.name)\u{2019}s limits\u{2026}" : name + "." + last,
                          label: name, id: id, isDisabled: checking) {
            Task { await Self.check(app, kind, failed: failed) }
        }
    }

    /// An agent's header and card. The card's rows stack, so more can follow the status and the command.
    private func agent(_ kind: AgentKind, status: AgentStatus?, note: String?) -> some ElementGroup {
        let clipboard = clipboard
        let command = Self.command(kind, status)
        let base = "settings.agents.\(kind.rawValue)"
        let help = Self.agentHelp(note)
        let app = app
        // A program that isn't ready has none.
        let ready = status == .ready
        let rows = ready ? LimitFigures.rows(app.limits(of: kind)) : []
        let checked = app.agentLimitsChecked[kind]
        let checking = app.isCheckingLimits(kind)
        // A check that failed before the page was opened says so too.
        let asked = app.limitsAttempted[kind]
        let unanswered = app.canCheckLimits(kind) && asked.map { $0 > checked ?? .distantPast } == true
        let failed = !checking && (failedChecks[kind] == .some(checked) || unanswered)
        let blocked = kind == .claude && app.claudeUsageBlocked
        let times = app.agentLimitsReported[kind] ?? [:]
        let reported = LimitFigures.reported(rows.filter { $0.percent != nil }.compactMap { times[$0.name] })
        let limitsNote = ready ? Self.limitsNote(kind, hasRows: !rows.isEmpty, checked: checked, reported: reported,
                                                 hasReported: app.agentLimits[kind] != nil,
                                                 checking: checking, failed: failed, blocked: blocked,
                                                 willAsk: kind == .claude
                                                     && (!app.claudeVersionAnswered || app.canCheckLimits(kind))) : nil
        // Claude's rows from replies alone keep their note until a full check has come.
        let checkWords = !rows.isEmpty && !blocked ? Self.checkWords(checking: checking, failed: failed) : nil
        let detailsOpen = Binding(get: { detailsFor == kind },
                                  set: { if $0 { detailsFor = kind } else if detailsFor == kind { detailsFor = nil } })
        return VStack(alignment: .leading, spacing: Pixels(4)) {
            SettingsHeader(kind.programName) {
                if let checkWords {
                    Text(verbatim: checkWords).font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
                        .accessibilityIdentifier("\(base).limits.state")
                }
                if Self.showsDetails(status) {
                    VStack(spacing: Pixels(0)) {
                        IconButton(.details, help: help, label: HelpIcon.details.words, id: "\(base).details") {
                            detailsFor = kind
                        }
                    }
                    .popover(isPresented: detailsOpen, arrowEdge: .bottom) {
                        Text(verbatim: help).font(size: 13)
                            .frame(width: Pixels(300), alignment: .leading)
                            // As the other detail panels: the ring's.
                            .popoverContentPadding(Pixels(14))
                            .presentationCornerRadius(Pixels(12))
                            .accessibilityIdentifier("\(base).details.text")
                    }
                }
                if ready, app.canCheckLimits(kind) {
                    checkButton(kind, checked: checked, checking: checking, id: "\(base).limits.check")
                }
            }
            SettingsCard {
                SettingsRow(title: Self.statusText(status), status: note, help: note,
                            titleInk: status == .ready ? .stepCyan : nil, titleID: "\(base).status",
                            statusID: "\(base).notes") { EmptyGroup() }
                if let command {
                    SettingsRule()
                    SettingsRow(title: command, monospaced: true, titleID: "\(base).command") {
                        CopyTick.button(help: Self.copyHelp, id: "\(base).copy", of: command, tick: $tick,
                                        clipboard: clipboard) { command }
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.element.name) { at, row in
                    VStack(spacing: Pixels(0)) {
                        SettingsRule()
                        LimitRowView(row: row, id: "\(base).limit.\(at)")
                    }
                }
                if let limitsNote {
                    SettingsRule()
                    Text(verbatim: limitsNote).font(size: 12).foregroundColor(.mutedInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(inset(0, 11))
                        .accessibilityIdentifier("\(base).limits.note")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(base)
    }
}
