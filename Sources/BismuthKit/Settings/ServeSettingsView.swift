import BismuthCore
import Foundation
import MetalUI

/// The Serve tab: the switch for the local model server, its address, port, key and status, the setup snippets for coding
/// agents, and the requests served since Bismuth started. Reads `app.serveSettings` and `app.serveHost`; every change goes
/// through `AppModel.updateServe`.
struct ServeSettingsView: Component {
    let app: AppModel
    @Environment(\.clipboard) var clipboard
    /// What the last Copy button copied, for its "Copied" label.
    @State private var copied: String?
    /// The model whose settings popover is open.
    @State private var settingsFor: String?

    // MARK: Copy

    /// The status line. A failure shows its own text.
    static func statusText(_ status: ServeStatus, loading: String?, generating: String?, waiting: Int) -> String {
        switch status {
        case .off: return "Off"
        case .failed(let text): return text
        case .serving:
            if let loading { return "Serving \u{B7} loading \(loading)" }
            if let generating { return "Serving \u{B7} \(generating) is generating" }
            if waiting > 0 { return "Serving \u{B7} \(waiting) waiting" }
            return "Serving \u{B7} idle"
        }
    }

    /// The port the host is bound to, or the saved one.
    static func shownPort(_ status: ServeStatus, saved: Int) -> Int {
        if case .serving(let bound) = status { return Int(bound) }
        return saved
    }

    static func statusColor(_ status: ServeStatus) -> Color {
        if case .failed = status { return .errorInk }
        return .mutedInk
    }

    /// `9.1K`, `512K`, `1.2M`; the number itself under a thousand.
    static func tokens(_ count: Int?) -> String {
        guard let count else { return "\u{2014}" }
        if count < 1000 { return String(count) }
        if count < 1_000_000 {
            let value = Double(count) / 1000
            return count < 100_000 ? String(format: "%.1fK", value) : String(format: "%.0fK", value)
        }
        return String(format: "%.1fM", Double(count) / 1_000_000)
    }

    static func outcomeText(_ outcome: ServeOutcome) -> String {
        switch outcome {
        case .done: "done"
        case .cancelledByClient: "cancelled by client"
        case .stoppedInBismuth: "stopped in Bismuth"
        case .error(let code): "error \(code)"
        }
    }

    private static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    /// Time, client, model, `prompt→output` tokens, duration and outcome.
    static func activityLine(_ entry: ServeActivityEntry) -> String {
        let counts = entry.promptTokens == nil && entry.outputTokens == nil
            ? "\u{2014}" : "\(tokens(entry.promptTokens))\u{2192}\(tokens(entry.outputTokens))"
        let seconds = String(format: "%.1f s", Double(entry.durationMs) / 1000)
        return [time(entry.date), entry.client, entry.model, counts, seconds, outcomeText(entry.outcome)].joined(separator: "  ")
    }

    /// The load and cache notes of a row, when there are any.
    static func activityNotes(_ entry: ServeActivityEntry) -> String {
        var notes: [String] = []
        if let seconds = entry.loadSeconds { notes.append("loaded \(entry.model) (\(Int(seconds.rounded())) s)") }
        if let reread = entry.rereadTokens, reread > 0 { notes.append("prompt re-read: \(reread) tokens") }
        return notes.joined(separator: " \u{B7} ")
    }

    static func activityDetail(_ entry: ServeActivityEntry) -> String {
        let notes = activityNotes(entry)
        return notes.isEmpty ? activityLine(entry) : activityLine(entry) + "  " + notes
    }

    // MARK: Body

    private struct WarningRow: Identifiable {
        var index: Int
        var warning: ServeContextWarning
        var id: String { warning.modelID }
        var suffix: String { index == 0 ? "" : ".\(index)" }
    }

    var content: some ElementGroup {
        let app = app
        let settings = app.serveSettings
        let enabled = Binding(get: { app.serveSettings.enabled }, set: { value in app.updateServe { $0.enabled = value } })
        let requireKey = Binding(get: { app.serveSettings.requireKey }, set: { value in app.updateServe { $0.requireKey = value } })
        let atLogin = Binding(get: { app.serveSettings.openAtLogin }, set: { value in app.setOpenAtLogin(value) })
        let host = app.serveHost
        let status = host?.status ?? .off
        let statusLine = Self.statusText(status, loading: host?.loadingModel, generating: host?.generatingClient,
                                         waiting: host?.waitingCount ?? 0)
        let url = "http://127.0.0.1:\(Self.shownPort(status, saved: settings.port))/v1"
        let warnings = app.serveContextWarnings().enumerated().map { WarningRow(index: $0.offset, warning: $0.element) }
        let served = app.serveModels()
        let picked = app.currentModel.flatMap { model in served.first { $0.entry.id == model.id } } ?? served.first
        let codex = ServeSnippets.codex(port: settings.port, model: picked?.slug ?? "current",
                                        contextLength: picked?.contextLength ?? app.currentSettings?.contextLength ?? 32_768,
                                        requireKey: settings.requireKey)
        let openCode = ServeSnippets.openCode(port: settings.port, models: served.map { ($0.slug, $0.contextLength) },
                                              requireKey: settings.requireKey)
        let activity = host?.activity ?? ServeActivity()
        let failureColor = Self.statusColor(status)
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(12)) {
                if let failure = app.serveSaveError {
                    Text(verbatim: "Couldn\u{2019}t save these settings: \(failure)").font(size: 12).foregroundColor(.errorInk)
                        .accessibilityIdentifier("serve.saveError")
                }
                HStack(spacing: Pixels(8)) {
                    Toggle(isOn: enabled) { Text("Serve models to other apps").font(size: 13) }
                        .accessibilityIdentifier("serve.enabled")
                    Spacer()
                    if !settings.enabled {
                        Text(verbatim: statusLine).font(size: 11).foregroundColor(.mutedInk)
                            .accessibilityIdentifier("serve.status")
                    }
                }
                if settings.enabled {
                    Text("Apps on this Mac can use Bismuth's models at").font(size: 12).foregroundColor(.mutedInk)
                    HStack(spacing: Pixels(8)) {
                        Text(verbatim: url).font(.system(size: 12, design: .monospaced)).accessibilityIdentifier("serve.url")
                        Spacer()
                        copyButton("serve.url.copy") { url }
                    }
                    HStack(spacing: Pixels(8)) {
                        Text("Port").font(size: 13)
                        ServePortField(app: app).frame(width: Pixels(80))
                        Spacer()
                        Text(verbatim: "\u{25CF}").font(size: 11).foregroundColor(failureColor)
                        Text(verbatim: statusLine).font(size: 11).foregroundColor(failureColor).lineLimit(2)
                            .accessibilityIdentifier("serve.status")
                    }
                    Toggle(isOn: requireKey) { Text("Require a key").font(size: 13) }
                        .accessibilityIdentifier("serve.requireKey")
                    if settings.requireKey {
                        HStack(spacing: Pixels(8)) {
                            Text(verbatim: "Key").font(size: 12).foregroundColor(.mutedInk)
                            Text(verbatim: "bismuth-\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}")
                                .font(.system(size: 12, design: .monospaced)).foregroundColor(.mutedInk)
                            Spacer()
                            copyButton("serve.key.copy") { app.serveKey() ?? "" }
                            Button("Regenerate") { app.regenerateServeKey() }
                                .accessibilityIdentifier("serve.key.regenerate")
                        }
                        Text(verbatim: "Agents send it as a bearer token; set \(ServeSnippets.keyVariable) to it.")
                            .font(size: 11).foregroundColor(.mutedInk)
                    }
                    Toggle(isOn: atLogin) { Text("Open at login").font(size: 13) }
                        .accessibilityIdentifier("serve.openAtLogin")
                    if let failure = app.loginItemError {
                        Text(verbatim: failure).font(size: 11).foregroundColor(.errorInk)
                            .accessibilityIdentifier("serve.openAtLogin.error")
                    }
                    ForEach(warnings) { row in warningRow(row) }
                }
                Text(verbatim: "Set up an agent").font(size: 14).padding(Edges(top: Pixels(6), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
                HStack(spacing: Pixels(8)) {
                    Text(verbatim: "Codex").font(size: 13)
                    Text(verbatim: "config.toml snippet").font(size: 12).foregroundColor(.mutedInk)
                    Spacer()
                    copyButton("serve.snippet.codex") { codex }
                }
                HStack(spacing: Pixels(8)) {
                    Text(verbatim: "OpenCode").font(size: 13)
                    Text(verbatim: "opencode.json snippet").font(size: 12).foregroundColor(.mutedInk)
                    Spacer()
                    copyButton("serve.snippet.opencode") { openCode }
                }
                Text(verbatim: "Activity since Bismuth started").font(size: 14)
                    .padding(Edges(top: Pixels(6), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
                VStack(alignment: .leading, spacing: Pixels(4)) {
                    Text(verbatim: "Requests \(activity.requests) \u{B7} Tokens in \(Self.tokens(activity.tokensIn)) \u{B7} out \(Self.tokens(activity.tokensOut))")
                        .font(size: 12).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("serve.activity.summary")
                    ForEach(Array(activity.entries.enumerated()).map { ActivityRow(index: $0.offset, entry: $0.element) }) { row in
                        activityRow(row)
                    }
                }
                .accessibilityIdentifier("serve.activity")
            }
            .padding(Pixels(16))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("settings.serve")
    }

    private struct ActivityRow: Identifiable {
        var index: Int
        var entry: ServeActivityEntry
        var id: Int { index }
    }

    @ElementBuilder
    private func activityRow(_ row: ActivityRow) -> some ElementGroup {
        let notes = Self.activityNotes(row.entry)
        VStack(alignment: .leading, spacing: Pixels(0)) {
            Text(verbatim: Self.activityLine(row.entry)).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                .accessibilityIdentifier("serve.activity.row.\(row.index)")
            if !notes.isEmpty {
                Text(verbatim: notes).font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                    .accessibilityIdentifier("serve.activity.row.\(row.index).notes")
            }
        }
    }

    @ElementBuilder
    private func warningRow(_ row: WarningRow) -> some ElementGroup {
        let app = app
        let id = row.warning.modelID
        let model = app.models.first { $0.id == id }
        let open = Binding(get: { settingsFor == id }, set: { if $0 { settingsFor = id } else if settingsFor == id { settingsFor = nil } })
        HStack(spacing: Pixels(8)) {
            Text(verbatim: "\u{26A0} " + row.warning.text).font(size: 12).foregroundColor(.mutedInk)
                .accessibilityIdentifier("serve.contextWarning\(row.suffix)")
            Spacer()
            Button("Model settings\u{2026}") { settingsFor = id }
                .accessibilityIdentifier("serve.contextWarning.settings\(row.suffix)")
                .popover(isPresented: open, arrowEdge: .bottom) {
                    if let model { ModelSettingsView(app: app, model: model) }
                }
        }
    }

    /// A Copy button that writes `text()` to the clipboard when pressed and says `Copied` after.
    @ElementBuilder
    private func copyButton(_ id: String, text: @escaping () -> String) -> some ElementGroup {
        let clipboard = clipboard
        Button(copied == id ? "Copied" : "Copy") {
            if clipboard.write(text()) { copied = id }
        }
        .accessibilityIdentifier(id)
    }
}

/// The port as a text field. Typing stays in a draft; Return or leaving the field commits it. A number outside 1024 to 65535,
/// or text that is not a number, is dropped, and the field shows the saved port again.
struct ServePortField: Component {
    let app: AppModel
    @State private var draft: String?
    @FocusState private var focused: Bool

    var content: some ElementGroup {
        let app = app
        let draft = $draft
        let saved = String(app.serveSettings.port)
        let finish = {
            guard let typed = draft.wrappedValue else { return }
            draft.wrappedValue = nil
            if let port = Int(typed.trimmingCharacters(in: .whitespaces)), ServeSettings.portRange.contains(port) {
                app.updateServe { $0.port = port }
            }
        }
        let binding = Binding<String>(get: { draft.wrappedValue ?? saved }, set: { draft.wrappedValue = $0 })
        TextField("11535", text: binding)
            .onSubmit { finish() }
            .focused($focused)
            .onChange(of: focused) { _, new in if !new { finish() } }
            .accessibilityIdentifier("serve.port")
    }
}
