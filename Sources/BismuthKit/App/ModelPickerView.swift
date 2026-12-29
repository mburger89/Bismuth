import BismuthCore
import MetalUI

/// The popover under the top bar's model button: every model with its fit badge. "Too big" and "Offline" rows are disabled and say why;
/// "Needs higher GPU limit" opens the sheet instead of loading.
struct ModelPickerView: Component {
    let app: AppModel

    var content: some ElementGroup {
        let app = app
        let models = app.models
        // None with the switch off, and then the list is as it was without them.
        let agents = app.agentRows
        // In an agent chat no local model is ticked, whatever the app still has chosen; the switch off leaves no row for it.
        let chosen = app.current?.agent
        VStack(alignment: .leading, spacing: Pixels(2)) {
            // Outside the list's scroll view, so the x is always in view.
            HStack(spacing: Pixels(8)) {
                Text(verbatim: "Models").font(size: 13).foregroundColor(.mutedInk)
                Spacer()
                CloseButton(label: "Close models", id: "model-picker-close") { app.pickerOpen = false }
            }
            .padding(Edges(top: Pixels(2), right: Pixels(0), bottom: Pixels(7), left: Pixels(8)))
            if models.isEmpty {
                Text(verbatim: "No models found.").font(size: 12).foregroundColor(.mutedInk)
                    .padding(inset(8, 6))
                    .accessibilityIdentifier("model-list-empty")
                Text(verbatim: Self.emptyDetail(folders: app.scannedFolderLabels)).font(size: 11).foregroundColor(.mutedInk)
                    .padding(inset(8, 2))
                    .accessibilityIdentifier("model-list-folders")
                if !agents.isEmpty {
                    // Codex can report many models.
                    ScrollView { OnlineRows(app: app, agents: agents, chosen: chosen) }
                        .frame(maxHeight: Pixels(300))
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Pixels(2)) {
                        ForEach(models) { model in
                            ModelRowView(app: app, model: model, selected: chosen == nil && app.selectedModelID == model.id)
                        }
                        if !agents.isEmpty { OnlineRows(app: app, agents: agents, chosen: chosen) }
                    }
                }
                .frame(maxHeight: Pixels(360))
            }
            ForEach(Array(app.addModelProblems.enumerated()), id: \.offset) { index, problem in
                Text(verbatim: problem).font(size: 11).foregroundColor(.errorInk)
                    .padding(inset(8, 2))
                    .accessibilityIdentifier("model-add-problem-\(index)")
            }
            PickerRule()
            Button {
                app.pickerOpen = false
                app.addingModels = true
            } label: {
                HStack(spacing: Pixels(6)) {
                    Image(systemName: HelpIcon.add.symbol).font(.system(size: 12)).frame(width: Pixels(16))
                    Text("Add model\u{2026}").font(size: 13)
                }
                .padding(inset(8, 3))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.focusEffect, ringShape(8))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add model")
            .accessibilityIdentifier("model-add")
        }
        .frame(width: Pixels(366))
        .popoverContentPadding(Pixels(6))
        .presentationCornerRadius(Pixels(12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("model-picker-list")
        .lineSpacing(TextSpacing.small)
    }
}

extension ModelPickerView {
    /// Which folders were looked in, and that models on a disconnected drive show as offline.
    static func emptyDetail(folders: [String]) -> String {
        "Looked in: \(folders.joined(separator: ", ")). Models on a disconnected drive show as offline."
    }
}

/// The agents' rows under the local models, under their own heading.
struct OnlineRows: Component {
    let app: AppModel
    let agents: [ChatAgent]
    /// The open chat's agent, nil for a local chat.
    let chosen: ChatAgent?

    var content: some ElementGroup {
        let app = app, agents = agents, chosen = chosen
        VStack(alignment: .leading, spacing: Pixels(2)) {
            PickerRule()
            Text(verbatim: "Online, on your account").font(size: 12).foregroundColor(.mutedInk)
                .padding(inset(8, 4))
                .accessibilityIdentifier("online-models-heading")
            ForEach(agents, id: \.rowID) { agent in
                AgentRowView(app: app, agent: agent, selected: chosen?.rowID == agent.rowID)
            }
        }
    }
}

/// The line between the picker's groups.
private struct PickerRule: Component {
    var content: some ElementGroup {
        Color.markdownRule.frame(maxWidth: .infinity).frame(height: Pixels(1)).padding(inset(8, 4))
    }
}

/// The column every row keeps free for the tick, so the names line up.
private struct CheckSlot: Component {
    let selected: Bool

    var content: some ElementGroup {
        HStack(spacing: 0) {
            if selected { Image(systemName: "checkmark").font(.system(size: 11)).accessibilityHidden(true) }
        }
        .frame(width: Pixels(16))
    }
}

struct AgentRowView: Component {
    let app: AppModel
    let agent: ChatAgent
    let selected: Bool

    var content: some ElementGroup {
        let app = app, agent = agent, selected = selected
        Button {
            app.choose(agent)
        } label: {
            HStack(spacing: Pixels(6)) {
                CheckSlot(selected: selected)
                Text(verbatim: agent.shownTitle).font(size: 13).lineLimit(1)
                Spacer()
                Image(systemName: HelpIcon.leavesThisMac.symbol).font(.system(size: 12)).foregroundColor(.mutedInk)
            }
            .padding(inset(8, 0))
            .frame(maxWidth: .infinity, minHeight: Pixels(32), alignment: .leading)
            .background(selected ? Color.controlFill : Color.clear)
            .cornerRadius(Pixels(8))
        }
        .buttonStyle(.plain)
        .cornerRadius(Pixels(8))
        .help(HelpIcon.leavesThisMac.words)
        .accessibilityLabel("\(agent.shownTitle), \(HelpIcon.leavesThisMac.words)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("agent-row-\(agent.rowID)")
    }
}

private extension ChatAgent {
    /// Which row of the picker this is: the agent and its model.
    var rowID: String { "\(kind.rawValue)-\(model)" }
}

struct ModelRowView: Component {
    let app: AppModel
    let model: ModelEntry
    let selected: Bool

    var content: some ElementGroup {
        let app = app, model = model
        let row = app.row(for: model)
        let disabled = row.disabledReason != nil
        // Status red is not for `controlFill` in dark.
        let fill: Color = !selected ? .clear : row.badge == .tooBig ? .bubbleFill : .controlFill
        VStack(alignment: .leading, spacing: Pixels(1)) {
            // The row's words lie over the button, not in it: a button's label is one accessibility element, and a
            // disabled button fades all it holds.
            Button {
                Task { await app.choose(model) }
            } label: {
                fill.frame(maxWidth: .infinity).frame(height: Pixels(32)).cornerRadius(Pixels(8))
            }
            .buttonStyle(.plain)
            .cornerRadius(Pixels(8))
            .disabled(disabled)
            .help(model.shownName)
            .accessibilityLabel(model.shownName)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("model-row-\(model.id)")
            .overlay(alignment: .leading) {
                HStack(spacing: Pixels(6)) {
                    CheckSlot(selected: selected)
                    Text(verbatim: model.shownName).font(size: 13).lineLimit(1).truncationMode(.middle)
                        .foregroundColor(disabled ? Color.mutedInk : Color.primary)
                        .accessibilityHidden(true)
                    if model.format == .mlx {
                        Text(verbatim: "MLX").font(size: 11).foregroundColor(.mutedInk).lineLimit(1).padding(inset(4, 0))
                            .accessibilityLabel("MLX model")
                            .accessibilityIdentifier("model-format-\(model.id)")
                            .layoutPriority(1)
                    }
                    if model.canSee {
                        Image(systemName: "eye").font(.system(size: 11)).foregroundColor(.mutedInk)
                            .help("Can see images")
                            .accessibilityLabel("Can see images")
                            .accessibilityIdentifier("model-can-see-\(model.id)")
                    }
                    Spacer()
                    if let badge = row.badge { FitBadge(kind: badge).equatable().layoutPriority(1) }
                }
                .padding(inset(8, 0))
            }
            if let reason = row.disabledReason {
                Text(verbatim: reason).font(size: 12).foregroundColor(.mutedInk)
                    .padding(Edges(top: Pixels(0), right: Pixels(8), bottom: Pixels(4), left: Pixels(30)))
                    .accessibilityIdentifier("model-reason-\(model.id)")
            }
        }
    }
}

/// The sheet for "Needs higher GPU limit" (a MetalUI `.sheet(item:)` from the top bar; Escape closes it): says what the limit is and shows the exact command.
/// Bismuth never runs it.
struct RaiseLimitSheet: Component {
    let app: AppModel
    let prompt: LimitPrompt
    @Environment(\.clipboard) var clipboard
    @State private var copies = 0

    var content: some ElementGroup {
        let app = app, prompt = prompt, clipboard = clipboard
        let copy = { if clipboard.write(prompt.command) { copies += 1 } }
        VStack(alignment: .leading, spacing: Pixels(10)) {
            Text(verbatim: "Raise the GPU memory limit").font(size: 15)
            Text(verbatim: "macOS limits how much memory the GPU may use. \(prompt.model.shownName) needs more than the current limit allows on this Mac. "
                + "To load it, run this command in Terminal:")
                .font(size: 12).foregroundColor(.mutedInk)
                .accessibilityIdentifier("limit-explanation")
                .lineSpacing(TextSpacing.small)
            HStack(spacing: Pixels(8)) {
                Text(verbatim: prompt.command).font(.system(size: 12, design: .monospaced))
                    .accessibilityLabel(prompt.command)
                    .accessibilityIdentifier("limit-command")
                Spacer()
                if copies > 0 {
                    Text(verbatim: "Copied").font(size: 11).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("limit-copied")
                }
                IconButton(.copy, id: "limit-copy") { copy() }
            }
            .padding(Edges(top: Pixels(4), right: Pixels(4), bottom: Pixels(4), left: Pixels(10)))
            .background(Color.codeFill)
            .cornerRadius(Pixels(8))
            // The code fill is the sheet's own white in light.
            .overlay { RoundedRectangle(cornerRadius: Pixels(8)).stroke(Color.markdownRule) }
            Text(verbatim: "The limit resets when you restart your Mac. Bismuth never runs this command for you.")
                .font(size: 12).foregroundColor(.mutedInk)
                .accessibilityIdentifier("limit-note")
                .lineSpacing(TextSpacing.small)
            HStack(spacing: Pixels(8)) {
                Spacer()
                if app.canRecheckBudget {
                    Button("Check again") {
                        app.recheckBudget()
                        if app.row(for: prompt.model).requiredMB == nil {
                            app.limitPrompt = nil
                            Task { await app.choose(prompt.model) }
                        }
                    }
                    .buttonStyle(CardButtonStyle())
                    .cornerRadius(Pixels(8))
                    .accessibilityIdentifier("limit-recheck")
                }
                Button("Done") { app.limitPrompt = nil }
                    .buttonStyle(CardButtonStyle())
                    .cornerRadius(Pixels(8))
                    .accessibilityIdentifier("limit-done")
            }
        }
        .padding(Pixels(16))
        .frame(width: Pixels(420))
    }
}
