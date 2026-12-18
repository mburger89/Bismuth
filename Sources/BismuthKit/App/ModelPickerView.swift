import BismuthCore
import MetalUI

/// The popover under the top bar's model button: every model with its fit badge. "Too big" and "Offline" rows are disabled and say why;
/// "Needs higher GPU limit" opens the sheet instead of loading.
struct ModelPickerView: Component {
    let app: AppModel

    var content: some ElementGroup {
        let app = app
        let models = app.models
        VStack(alignment: .leading, spacing: Pixels(2)) {
            if models.isEmpty {
                Text(verbatim: "No models found.").font(size: 12).foregroundColor(.mutedInk)
                    .padding(inset(8, 6))
                    .accessibilityIdentifier("model-list-empty")
                Text(verbatim: Self.emptyDetail(folders: app.scannedFolderLabels)).font(size: 11).foregroundColor(.mutedInk)
                    .padding(inset(8, 2))
                    .accessibilityIdentifier("model-list-folders")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Pixels(2)) {
                        ForEach(models) { model in
                            ModelRowView(app: app, model: model, selected: app.selectedModelID == model.id)
                        }
                    }
                }
                .frame(maxHeight: Pixels(360))
            }
            ForEach(Array(app.addModelProblems.enumerated()), id: \.offset) { index, problem in
                Text(verbatim: problem).font(size: 11).foregroundColor(.errorInk)
                    .padding(inset(8, 2))
                    .accessibilityIdentifier("model-add-problem-\(index)")
            }
            Button {
                app.pickerOpen = false
                app.addingModels = true
            } label: {
                Text("Add model\u{2026}").font(size: 13)
                    .padding(inset(8, 5))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add model")
            .accessibilityIdentifier("model-add")
        }
        .frame(width: Pixels(420))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("model-picker-list")
    }
}

extension ModelPickerView {
    /// Which folders were looked in, and that models on a disconnected drive show as offline.
    static func emptyDetail(folders: [String]) -> String {
        "Looked in: \(folders.joined(separator: ", ")). Models on a disconnected drive show as offline."
    }
}

struct ModelRowView: Component {
    let app: AppModel
    let model: ModelEntry
    let selected: Bool

    var content: some ElementGroup {
        let app = app, model = model
        let row = app.row(for: model)
        VStack(alignment: .leading, spacing: Pixels(1)) {
            HStack(spacing: Pixels(4)) {
            Button {
                Task { await app.choose(model) }
            } label: {
                HStack(spacing: Pixels(8)) {
                    if selected { Image(systemName: "checkmark").font(.system(size: 11)) }
                    Text(verbatim: model.displayName).font(size: 13).lineLimit(1)
                    Spacer()
                    if let badge = row.badge { FitBadge(kind: badge).equatable() }
                }
                .padding(inset(8, 5))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .disabled(row.disabledReason != nil)
            .accessibilityLabel(model.displayName)
            .accessibilityIdentifier("model-row-\(model.id)")
            // Beside the button, not in it: a button's label is one accessibility element.
            if model.format == .mlx {
                Text(verbatim: "MLX").font(size: 10).foregroundColor(.mutedInk)
                    .accessibilityLabel("MLX model")
                    .accessibilityIdentifier("model-format-\(model.id)")
            }
            if model.projectorURL != nil {
                Image(systemName: "eye").font(.system(size: 11)).foregroundColor(.mutedInk)
                    .padding(inset(0, 5))
                    .accessibilityLabel("Can see images")
                    .accessibilityIdentifier("model-can-see-\(model.id)")
            }
            }
            if let reason = row.disabledReason {
                Text(verbatim: reason).font(size: 11).foregroundColor(.mutedInk)
                    .padding(inset(8, 2))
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
            Text(verbatim: "Raise the GPU memory limit").font(size: 14)
            Text(verbatim: "macOS limits how much memory the GPU may use. \(prompt.model.displayName) needs more than the current limit allows on this Mac. "
                + "To load it, run this command in Terminal:")
                .font(size: 12).foregroundColor(.mutedInk)
                .accessibilityIdentifier("limit-explanation")
            HStack(spacing: Pixels(8)) {
                Text(verbatim: prompt.command).font(.system(size: 12, design: .monospaced))
                    .accessibilityLabel(prompt.command)
                    .accessibilityIdentifier("limit-command")
                Spacer()
                Button(copies > 0 ? "Copied" : "Copy") { copy() }
                    .accessibilityIdentifier("limit-copy")
            }
            .padding(inset(10, 8))
            .background(Color.markdownCodeFill)
            .cornerRadius(Pixels(6))
            Text(verbatim: "The limit resets when you restart your Mac. Bismuth never runs this command for you.")
                .font(size: 12).foregroundColor(.mutedInk)
                .accessibilityIdentifier("limit-note")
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
                    .accessibilityIdentifier("limit-recheck")
                }
                Button("Done") { app.limitPrompt = nil }
                    .accessibilityIdentifier("limit-done")
            }
        }
        .frame(width: Pixels(420))
    }
}
