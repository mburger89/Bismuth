import BismuthCore
import BismuthWire
import Foundation
import MetalUI

/// The Serve tab: the switch for the local model server, its address, port, key and status, the setup snippets for coding
/// agents, and the requests served since Bismuth started. Reads `app.serveSettings` and `app.serveHost`; every change goes
/// through `AppModel.updateServe`.
struct ServeSettingsView: Component {
    let app: AppModel
    @Environment(\.clipboard) var clipboard
    @State private var tick: CopyTick?
    @State private var confirmingNewKey = false
    /// The model whose settings popover is open.
    @State private var settingsFor: String?

    // MARK: Copy

    /// The status line. A failure shows its own text.
    static func statusText(_ status: ServeStatus, loading: String?, generating: String?, waiting: Int) -> String {
        switch status {
        case .off: return "Off"
        case .failed(let text): return text
        case .serving:
            if let loading { return "Serving, loading \(loading)" }
            if let generating { return "Serving, \(generating) is generating" }
            if waiting > 0 { return "Serving, \(waiting) waiting" }
            return "Serving, idle"
        }
    }

    /// The port the host is bound to, or the saved one.
    static func shownPort(_ status: ServeStatus, saved: Int) -> Int {
        if case .serving(let bound) = status { return Int(bound) }
        return saved
    }

    static func statusColor(_ status: ServeStatus) -> Color {
        switch status {
        case .failed: .errorInk
        case .serving: .stepCyan
        case .off: .mutedInk
        }
    }

    static let urlHelp = "Apps on this Mac can use Bismuth's models at this address."
    static let keyHelp = "Agents send it as a bearer token; set \(ServeSnippets.keyVariable) to it."
    static let newKeyTitle = "Make a new key?"
    static let newKeyAction = "Make a new key"
    static let newKeyMessage = "Apps using the old key stop working."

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

    /// The Mac's own way of writing a time, with a plain space: the narrow one breaks the monospaced columns.
    private static func time(_ date: Date, locale: Locale) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
            .replacingOccurrences(of: "\u{202F}", with: " ")
    }

    /// Time, client, model, `prompt→output` tokens, duration and outcome.
    static func activityLine(_ entry: ServeActivityEntry, locale: Locale = .current) -> String {
        activityFields(entry, locale: locale).joined(separator: "  ")
    }

    /// The lines of the activity list, each field padded so that they stand in columns (the font is monospaced).
    static func activityColumns(_ entries: [ServeActivityEntry], locale: Locale = .current) -> [String] {
        let rows = entries.map { activityFields($0, locale: locale) }
        // A very long model name must not push the other rows' figures out of sight.
        let widths = (0..<5).map { column in min(rows.map { $0[column].count }.max() ?? 0, 24) }
        return rows.map { row in
            row.enumerated().map { column, field in
                guard column < widths.count else { return field }
                let blank = String(repeating: " ", count: max(0, widths[column] - field.count))
                // Times and figures end together; words start together.
                return column == 1 || column == 2 ? field + blank : blank + field
            }.joined(separator: "  ")
        }
    }

    private static func activityFields(_ entry: ServeActivityEntry, locale: Locale) -> [String] {
        let counts = entry.promptTokens == nil && entry.outputTokens == nil
            ? "\u{2014}" : "\(tokens(entry.promptTokens))\u{2192}\(tokens(entry.outputTokens))"
        let seconds = String(format: "%.1f s", Double(entry.durationMs) / 1000)
        return [time(entry.date, locale: locale), entry.client, VisibleText.label(entry.model), counts, seconds, outcomeText(entry.outcome)]
    }

    /// The load and cache notes of a row, when there are any.
    static func activityNotes(_ entry: ServeActivityEntry) -> String {
        var notes: [String] = []
        if let seconds = entry.loadSeconds { notes.append("loaded \(VisibleText.label(entry.model)) (\(Int(seconds.rounded())) s)") }
        if let reread = entry.rereadTokens, reread > 0 { notes.append("prompt re-read: \(reread) tokens") }
        return notes.joined(separator: " \u{B7} ")
    }

    static func activityDetail(_ entry: ServeActivityEntry) -> String {
        let notes = activityNotes(entry)
        return notes.isEmpty ? activityLine(entry) : activityLine(entry) + "  " + notes
    }

    /// A context warning as its two sentences: what is set, and what is needed.
    static func warningParts(_ text: String) -> (title: String, need: String?) {
        guard let cut = text.range(of: ". ", options: .backwards) else { return (text, nil) }
        return (String(text[..<cut.lowerBound]), String(text[cut.upperBound...]))
    }

    static func requestsText(_ count: Int) -> String { count == 1 ? "1 request" : "\(count) requests" }

    static func tokensText(in tokensIn: Int, out tokensOut: Int) -> String {
        "\(tokens(tokensIn)) tokens in, \(tokens(tokensOut)) out"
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
        let statusLine = Self.statusText(status, loading: host?.loadingModel.map { VisibleText.label($0) }, generating: host?.generatingClient,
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
        let tick = $tick
        let confirming = Binding(get: { confirmingNewKey }, set: { confirmingNewKey = $0 })
        ScrollView {
            SettingsPage(startsWithCard: true) {
                if let failure = app.serveSaveError {
                    Text(verbatim: failure).font(size: 12).foregroundColor(.errorInk)
                        .accessibilityIdentifier("serve.saveError")
                }
                SettingsCard {
                    SettingsRow(title: "Serve models to other apps", status: statusLine, statusInk: failureColor,
                                statusID: "serve.status", isOn: enabled, id: "serve.enabled")
                    if settings.enabled {
                        SettingsRule()
                        SettingsRow(title: url, help: Self.urlHelp, monospaced: true, titleLines: 1, titleID: "serve.url") {
                            copyButton("serve.url.copy", help: "Copy the address", of: url) { url }
                        }
                        SettingsRule()
                        SettingsRow(title: "Port") { ServePortField(app: app).frame(width: Pixels(80)) }
                        SettingsRule()
                        SettingsRow(title: "Require a key", isOn: requireKey, id: "serve.requireKey")
                        if settings.requireKey {
                            SettingsRule()
                            SettingsRow(title: "bismuth-\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}",
                                        help: Self.keyHelp, monospaced: true, titleLines: 1) {
                                copyButton("serve.key.copy", help: "Copy the key", of: String(app.serveKeyRevision)) {
                                    app.serveKeyToCopy()
                                }
                                IconButton(.again, help: Self.newKeyAction, id: "serve.key.regenerate") {
                                    // Asked without reading: a key that can't be read is still one apps may be using.
                                    if app.serveSecrets.contains(AppModel.serveKeyAccount) {
                                        confirming.wrappedValue = true
                                    } else {
                                        app.regenerateServeKey()
                                    }
                                }
                            }
                        }
                        SettingsRule()
                        SettingsRow(title: "Open at login", status: app.loginItemError, statusInk: .errorInk,
                                    statusID: "serve.openAtLogin.error", isOn: atLogin, id: "serve.openAtLogin")
                    }
                }
                if settings.enabled {
                    ForEach(warnings) { row in warningRow(row) }
                }
                SettingsHeader("Set up an agent")
                SettingsCard {
                    SettingsRow(title: "Codex", detail: "config.toml snippet") {
                        copyButton("serve.snippet.codex", help: "Copy the Codex snippet", of: codex) { codex }
                    }
                    SettingsRule()
                    SettingsRow(title: "OpenCode", detail: "opencode.json snippet") {
                        copyButton("serve.snippet.opencode", help: "Copy the OpenCode snippet", of: openCode) { openCode }
                    }
                }
                SettingsHeader("Activity since Bismuth started")
                SettingsCard {
                    VStack(alignment: .leading, spacing: Pixels(6)) {
                        HStack(spacing: Pixels(8)) {
                            Text(verbatim: Self.requestsText(activity.requests)).font(size: 13)
                                .accessibilityIdentifier("serve.activity.summary")
                            Spacer()
                            Text(verbatim: Self.tokensText(in: activity.tokensIn, out: activity.tokensOut))
                                .font(size: 12).foregroundColor(.mutedInk)
                                .accessibilityIdentifier("serve.activity.tokens")
                        }
                        if !activity.entries.isEmpty {
                            VStack(spacing: Pixels(0)) { SettingsRule() }
                                .padding(Edges(top: Pixels(6), right: Pixels(0), bottom: Pixels(10), left: Pixels(0)))
                        }
                        let lines = Self.activityColumns(activity.entries)
                        ForEach(Array(activity.entries.enumerated()).map {
                            ActivityRow(index: $0.offset, entry: $0.element, line: lines[$0.offset])
                        }) { row in
                            activityRow(row)
                        }
                    }
                    .padding(inset(0, 14))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("serve.activity")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("settings.serve")
        .task(id: self.tick) { await CopyTick.expire(tick) }
        .alert(Self.newKeyTitle, isPresented: confirming) {
            Button(Self.newKeyAction, role: .destructive) { app.regenerateServeKey() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: Self.newKeyMessage)
        }
    }

    private struct ActivityRow: Identifiable {
        var index: Int
        var entry: ServeActivityEntry
        var line: String
        var id: Int { index }
    }

    @ElementBuilder
    private func activityRow(_ row: ActivityRow) -> some ElementGroup {
        let notes = Self.activityNotes(row.entry)
        VStack(alignment: .leading, spacing: Pixels(0)) {
            Text(verbatim: row.line).font(.system(size: 11, design: .monospaced)).lineLimit(1)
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
        VStack(spacing: Pixels(0)) { SettingsCard {
            let parts = Self.warningParts(row.warning.text)
            SettingsRow(title: parts.title, status: parts.need, statusInk: .warnInk,
                        titleID: "serve.contextWarning\(row.suffix)", statusID: "serve.contextWarning.need\(row.suffix)") {
                VStack(spacing: Pixels(0)) {
                    IconButton(.modelSettings, id: "serve.contextWarning.settings\(row.suffix)") { settingsFor = id }
                }
                .popover(isPresented: open, arrowEdge: .bottom) {
                    if let model { ModelSettingsView(app: app, model: model, onClose: { settingsFor = nil }) }
                }
            }
        } }
        .padding(Edges(top: Pixels(12), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
    }

    private func copyButton(_ id: String, help: String, of: String, text: @escaping @MainActor () -> String?) -> IconButton {
        CopyTick.button(help: help, id: id, of: of, tick: $tick, clipboard: clipboard, text: text)
    }
}

/// The port as a text field. Typing stays in a draft; Return, leaving the field or closing it commits it. A number outside 1024 to 65535,
/// or text that is not a number, is dropped, and the field shows the saved port again.
struct ServePortField: Component {
    let app: AppModel
    @State private var draft: String?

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
        FilledField(height: 28) { focus in
            TextField("11535", text: binding)
                .onSubmit { finish() }
                .focused(focus)
                .onChange(of: focus.wrappedValue) { _, new in if !new { finish() } }
                // Esc, the close button and another tab take the field away without taking its focus first.
                .onDisappear { finish() }
                .accessibilityLabel("Port")
                .accessibilityIdentifier("serve.port")
        }
    }
}
