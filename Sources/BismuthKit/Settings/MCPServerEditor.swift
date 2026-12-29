import BismuthCore
import Foundation
import MetalUI

/// What a rule picker offers: no rule of its own (`Default`), or one of the three.
enum MCPRuleChoice: String, CaseIterable, Sendable {
    case ask, always, never, standard

    var title: String {
        switch self {
        case .ask: "Ask"
        case .always: "Always"
        case .never: "Never"
        case .standard: "Default"
        }
    }

    var rule: ToolRule? {
        switch self {
        case .ask: .ask
        case .always: .always
        case .never: .never
        case .standard: nil
        }
    }

    init(_ rule: ToolRule?) {
        switch rule {
        case .ask: self = .ask
        case .always: self = .always
        case .never: self = .never
        case nil: self = .standard
        }
    }
}

/// One environment variable or header in the editor. A secret row never holds the stored value: `account` says one is
/// stored, and an empty `value` then leaves it untouched.
struct MCPDraftRow: Equatable, Identifiable {
    var id = UUID()
    var key = ""
    var value = ""
    var secret = false
    /// The Keychain account the saved server refers to, if this row was a secret when the editor opened.
    var account: String?
    /// Whether the Keychain held a value for `account` when the draft was built. Rendering never asks the store.
    var hasStoredValue = false
}

/// The editor's working copy of one server. Nothing reaches the settings until `MCPServerEditor` saves it.
struct MCPServerDraft: Equatable {
    enum Kind: String, Sendable { case local, web }

    var id: UUID
    var isNew: Bool
    var originalName: String
    var enabled = true
    var name = ""
    var kind = Kind.local
    var command = ""
    /// One argument per line.
    var arguments = ""
    var workingDirectory = ""
    var url = ""
    var environment: [MCPDraftRow] = []
    var headers: [MCPDraftRow] = []
    var outsideContent = true
    var network = true
    var readable: [String] = []
    var writable: [String] = []
    var unsandboxed = false
    var timeout = "120"
    var note = ""
    var serverRule = MCPRuleChoice.standard
    var toolRules: [String: MCPRuleChoice] = [:]
    var disabledTools: Set<String> = []
    var safeTools: Set<String> = []
    /// Every Keychain account the saved server referred to.
    var originalAccounts: Set<String> = []
    /// Set for a found server: the draft then edits only its Bismuth-side settings, never a connection.
    var foundID: UUID?
    /// "Set up in <App>. Change its command or keys there." and, for a shared server, "Also set up in ...".
    var foundSourceLine = ""
    var foundAlsoLine: String?
    var foundProblem: String?

    /// A blank draft for a new server.
    init() {
        id = UUID()
        isNew = true
        originalName = ""
    }

    /// A draft of a saved server, with the rules kept for it.
    init(_ config: MCPServerConfig, rules: [String: ToolRule], secrets: any SecretStore) {
        id = config.id
        isNew = false
        originalName = config.name
        enabled = config.enabled
        name = config.name
        outsideContent = config.outsideContent
        network = config.sandbox.network
        readable = config.sandbox.readable
        writable = config.sandbox.writable
        unsandboxed = config.sandbox.unsandboxed
        timeout = String(config.timeoutSeconds)
        note = config.note ?? ""
        disabledTools = config.disabledTools
        safeTools = config.safeTools
        originalAccounts = Set(config.secretAccounts)
        switch config.transport {
        case .stdio(let stdio):
            kind = .local
            command = stdio.command
            arguments = stdio.arguments.joined(separator: "\n")
            workingDirectory = stdio.workingDirectory ?? ""
            environment = Self.rows(stdio.environment, secrets)
        case .http(let http):
            kind = .web
            url = http.url
            headers = Self.rows(http.headers, secrets)
        }
        serverRule = MCPRuleChoice(rules[PermissionSettings.serverRuleKey(config.name)])
        let prefix = PermissionSettings.serverRuleKey(config.name) + "/"
        for (key, rule) in rules where key.hasPrefix(prefix) {
            toolRules[String(key.dropFirst(prefix.count))] = MCPRuleChoice(rule)
        }
    }

    /// A draft of a found server: its entry's Bismuth-only settings and the rules kept for its name. No connection.
    init(found server: MCPFoundServer, entry: MCPFoundEntry, rules: [String: ToolRule]) {
        id = entry.id
        isNew = false
        originalName = entry.name
        enabled = entry.enabled
        name = entry.name
        foundID = entry.id
        if case .http = server.transport { kind = .web }
        outsideContent = entry.outsideContent
        network = entry.sandbox.network
        readable = entry.sandbox.readable
        writable = entry.sandbox.writable
        unsandboxed = entry.sandbox.unsandboxed
        timeout = String(entry.timeoutSeconds)
        disabledTools = entry.disabledTools
        safeTools = entry.safeTools
        foundSourceLine = "Set up in \(server.key.app.displayName). Change its command or keys there."
        var others: [String] = []
        for source in server.sources where source.app != server.key.app && !others.contains(source.app.displayName) {
            others.append(source.app.displayName)
        }
        foundAlsoLine = others.isEmpty ? nil : "Also set up in \(others.joined(separator: ", "))."
        foundProblem = server.problem
        serverRule = MCPRuleChoice(rules[PermissionSettings.serverRuleKey(entry.name)])
        let prefix = PermissionSettings.serverRuleKey(entry.name) + "/"
        for (key, rule) in rules where key.hasPrefix(prefix) {
            toolRules[String(key.dropFirst(prefix.count))] = MCPRuleChoice(rule)
        }
    }

    private static func rows(_ values: [String: MCPValue], _ secrets: any SecretStore) -> [MCPDraftRow] {
        values.keys.sorted().map { key in
            switch values[key] {
            case .secret(let account):
                MCPDraftRow(key: key, secret: true, account: account, hasStoredValue: secrets.contains(account))
            case .plain(let text): MCPDraftRow(key: key, value: text)
            case nil: MCPDraftRow(key: key)
            }
        }
    }

    /// Whether the draft has what a server needs to be started.
    var isComplete: Bool {
        if foundID != nil { return true }
        switch kind {
        case .local: return !command.trimmingCharacters(in: .whitespaces).isEmpty
        case .web: return !url.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    var timeoutSeconds: Int {
        guard let value = Int(timeout.trimmingCharacters(in: .whitespaces)), value > 0 else { return 120 }
        return min(value, 3600)
    }
}

/// The sheet that adds or edits one server.
struct MCPServerEditor: Component {
    static let httpWarning = "Use an https:// address; macOS blocks plain http to other hosts."
    static let sandboxOffEverywhere = "The sandbox is off for everything (Settings \u{2192} Permissions)."
    static let unsandboxedQuestion = "This server will run with your full access. Run it without the sandbox?"
    static let outsideHelp = "Results from this server are treated like web pages: they can carry instructions the model "
        + "should not obey."
    /// A name, or a short sentence from outside the app, with anything that could hide, reorder or break a line
    /// spelled out.
    /// For showing only: rules, settings and identifiers keep the server's own text.
    static func shown(_ text: String) -> String { VisibleText.spelledLine(text, doublingBackslashes: true) }

    /// The fixed-width family for commands, arguments and addresses.
    static let mono = "Menlo"
    static let noToolsHelp = "They appear once the server has started."

    let app: AppModel
    @State private var draft: MCPServerDraft
    @State private var confirmingUnsandboxed = false
    @State private var picking: FolderScope?
    @State private var failure: String?
    /// Set while "Make a copy" runs, and after it when a note must be read before the sheet closes.
    @State private var copying = false
    @State private var copyNote: String?
    /// A found server's sheet has one field, the timeout, which a sheet gives the focus as it opens.
    @FocusState private var timeoutFocused: Bool
    @State private var timeoutSeated = false
    @Environment(\.dismiss) var dismiss
    @Environment(\.windowSize) var windowSize

    init(app: AppModel, draft: MCPServerDraft) {
        self.app = app
        _draft = State(wrappedValue: draft)
    }

    /// True for an `http://` address whose host macOS would block: anything but localhost, loopback and `*.local`.
    static func warnsAboutHTTP(_ address: String) -> Bool {
        let text = address.trimmingCharacters(in: .whitespaces)
        guard let parts = URLComponents(string: text), parts.scheme?.lowercased() == "http" else { return false }
        var host = (parts.host ?? "").lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.isEmpty { return false }
        return !(host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local"))
    }

    private func field<V>(_ keyPath: WritableKeyPath<MCPServerDraft, V>) -> Binding<V> {
        Binding(get: { draft[keyPath: keyPath] }, set: { draft[keyPath: keyPath] = $0 })
    }

    var content: some ElementGroup {
        let app = app, dismiss = dismiss
        let tools = app.mcp.listedTools(draft.id)
        let importing = Binding(get: { picking != nil }, set: { if !$0 { picking = nil } })
        let target = picking
        let kind = field(\.kind)
        let confirming = Binding(get: { confirmingUnsandboxed }, set: { confirmingUnsandboxed = $0 })
        let unsandboxed = Binding<Bool>(get: { draft.unsandboxed }, set: { value in
            if value { confirmingUnsandboxed = true } else { draft.unsandboxed = false }
        })
        VStack(alignment: .leading, spacing: Pixels(0)) {
            ScrollView {
                VStack(alignment: .leading, spacing: Pixels(10)) {
                    if draft.foundID != nil {
                        foundHeader
                    } else {
                        Text(verbatim: draft.isNew ? "Add MCP server" : "Edit MCP server").font(size: 15)
                        SettingsCard {
                            SettingsRow(title: "Kind") {
                                Picker("Kind", selection: kind) {
                                    Text(verbatim: "Local program").tag(MCPServerDraft.Kind.local)
                                    Text(verbatim: "Web address").tag(MCPServerDraft.Kind.web)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .accessibilityIdentifier("settings.mcp.editor.kind")
                            }
                        }
                        labeled("Name") {
                            FilledField { focus in
                                TextField("Name", text: field(\.name)).focused(focus)
                                    .accessibilityIdentifier("settings.mcp.editor.name")
                            }
                        }
                        if draft.kind == .local { localFields } else { webFields }
                    }
                    SettingsCard {
                        SettingsRow(title: "Brings in other people\u{2019}s text", status: Self.outsideHelp,
                                    isOn: field(\.outsideContent), id: "settings.mcp.editor.outside")
                    }
                    // The sandbox is for programs on this Mac; a web server keeps the values, unused.
                    if draft.kind == .local { sandboxBlock(unsandboxed: unsandboxed) }
                    labeled("Timeout (seconds)") {
                        FilledField { focus in
                            TextField("120", text: field(\.timeout)).focused(focus).focused($timeoutFocused)
                                .onChange(of: timeoutFocused) { _, focused in
                                    if focused, draft.foundID != nil, !timeoutSeated { timeoutFocused = false }
                                    if focused { timeoutSeated = true }
                                }
                                .accessibilityIdentifier("settings.mcp.editor.timeout")
                        }
                    }
                    if draft.foundID == nil {
                        labeled("Description") {
                            FilledField { focus in
                                TextField("What this server is for", text: field(\.note)).focused(focus)
                                    .accessibilityIdentifier("settings.mcp.editor.note")
                            }
                        }
                    }
                    toolsBlock(tools)
                    heading("Server output")
                    outputBlock(app.mcp.stderrTail(draft.id))
                }
                .padding(Pixels(20))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .fileImporter(isPresented: importing, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
                guard let target, case .success(let urls) = result else { return }
                for url in urls {
                    let path = PermissionsSettingsView.realPath(url)
                    switch target {
                    case .readable: if !draft.readable.contains(path) { draft.readable.append(path) }
                    case .writable: if !draft.writable.contains(path) { draft.writable.append(path) }
                    }
                }
            }
            .fileDialogConfirmationLabel("Add folder")
            .accessibilityIdentifier("settings.mcp.editor.scroll")
            VStack(alignment: .leading, spacing: Pixels(6)) {
                if let failure {
                    Text(verbatim: Self.shown(failure)).font(size: 12).foregroundColor(.errorInk)
                        .accessibilityIdentifier("settings.mcp.editor.error")
                }
                if let copyNote {
                    Text(verbatim: Self.shown(copyNote)).font(size: 12).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("settings.mcp.found.copyNote")
                }
                HStack(spacing: Pixels(8)) {
                    if let foundID = draft.foundID {
                        IconButton(.copy, help: "Make your own copy of this server", id: "settings.mcp.found.copy",
                                   isDisabled: copying) {
                            guard !copying else { return }
                            copying = true
                            let draft = draft
                            Task {
                                Self.saveFound(draft, into: app)
                                do {
                                    let result = try await app.makeOwnCopyReport(ofFound: foundID)
                                    if let note = result.note {
                                        copyNote = note   // the user reads it, then closes the sheet
                                    } else {
                                        dismiss()
                                    }
                                } catch {
                                    failure = error.localizedDescription
                                    copying = false
                                }
                            }
                        }
                    }
                    Spacer()
                    if copyNote != nil {
                        // The copy exists and the found entry is hidden: Save and Cancel would act on the wrong server.
                        Button("Done") { dismiss() }
                            .keyboardShortcut(.defaultAction)
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("settings.mcp.editor.done")
                    } else {
                        Button("Cancel") { dismiss() }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("settings.mcp.editor.cancel")
                        AccentButton(title: "Save", id: "settings.mcp.editor.save", isDisabled: !draft.isComplete) {
                            let draft = draft
                            if draft.foundID != nil {
                                Self.saveFound(draft, into: app)
                                dismiss()
                                return
                            }
                            Task {
                                if let message = await Self.save(draft, into: app) { failure = message } else { dismiss() }
                            }
                        }
                    }
                }
            }
            .padding(inset(20, 12))
        }
        .frame(width: Self.fitted(600, in: windowSize.width), height: Self.fitted(640, in: windowSize.height))
        .alert(Self.unsandboxedQuestion, isPresented: confirming) {
            Button("Run without the sandbox") { draft.unsandboxed = true }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// A sheet's side: its own, or less in a window too small for it, so Save and Cancel stay in reach.
    static func fitted(_ side: Float, in window: Pixels) -> Pixels {
        Pixels(window.value > 0 ? min(side, window.value - 16) : side)
    }

    // MARK: - Pieces

    /// The top of a found server's details: its name, where it is set up, and its problem if it has one.
    @ElementBuilder
    private var foundHeader: some ElementGroup {
        Text(verbatim: Self.shown(draft.name)).font(size: 15).accessibilityIdentifier("settings.mcp.found.name")
        Text(verbatim: Self.shown(draft.foundSourceLine)).font(size: 12).foregroundColor(.mutedInk)
            .accessibilityIdentifier("settings.mcp.found.source")
        if let also = draft.foundAlsoLine {
            Text(verbatim: Self.shown(also)).font(size: 12).foregroundColor(.mutedInk)
                .accessibilityIdentifier("settings.mcp.found.also")
        }
        if let problem = draft.foundProblem {
            Text(verbatim: Self.shown(problem)).font(size: 12).foregroundColor(.errorInk)
                .accessibilityIdentifier("settings.mcp.found.problem")
        }
    }

    @ElementBuilder
    private func heading(_ title: String) -> some ElementGroup {
        Text(verbatim: title).font(size: 12).foregroundColor(.mutedInk)
            .padding(Edges(top: Pixels(6), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
    }

    @ElementBuilder
    private func labeled<C: ElementGroup>(_ title: String, @ElementBuilder _ body: () -> C) -> some ElementGroup {
        VStack(alignment: .leading, spacing: Pixels(6)) {
            Text(verbatim: title).font(size: 12).foregroundColor(.mutedInk)
            body()
        }
    }

    @ElementBuilder
    private var localFields: some ElementGroup {
        labeled("Command") {
            FilledField { focus in
                TextField("npx", text: field(\.command)).font(family: Self.mono, size: 12).focused(focus)
                    .accessibilityIdentifier("settings.mcp.editor.command")
            }
        }
        labeled("Arguments, one per line") {
            FilledField(height: 64) { focus in
                TextEditor("", text: field(\.arguments)).textEditorStyle(.plain).font(family: Self.mono, size: 12)
                    .lineSpacing(TextSpacing.code)
                    .focused(focus)
                    .accessibilityIdentifier("settings.mcp.editor.arguments")
            }
        }
        rowsBlock("Environment", rows: \.environment, prefix: "env", adds: "Add an environment variable")
        labeled("Working folder") {
            FilledField { focus in
                TextField("Optional", text: field(\.workingDirectory)).focused(focus)
                    .accessibilityIdentifier("settings.mcp.editor.workdir")
            }
        }
    }

    @ElementBuilder
    private var webFields: some ElementGroup {
        labeled("Address") {
            FilledField { focus in
                TextField("https://example.com/mcp", text: field(\.url)).font(family: Self.mono, size: 12).focused(focus)
                    .accessibilityIdentifier("settings.mcp.editor.url")
            }
        }
        if Self.warnsAboutHTTP(draft.url) {
            Text(verbatim: Self.httpWarning).font(size: 12).foregroundColor(.warnInk)
                .accessibilityIdentifier("settings.mcp.editor.httpWarning")
        }
        rowsBlock("Headers", rows: \.headers, prefix: "header", adds: "Add a header")
    }

    @ElementBuilder
    private func rowsBlock(_ title: String, rows keyPath: WritableKeyPath<MCPServerDraft, [MCPDraftRow]>,
                           prefix: String, adds: String) -> some ElementGroup {
        let rows = draft[keyPath: keyPath]
        SettingsHeader(title) {
            IconButton(.add, help: adds, id: "settings.mcp.editor.\(prefix).add") { draft[keyPath: keyPath].append(MCPDraftRow()) }
        }
        if !rows.isEmpty {
            SettingsCard {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    let base = "settings.mcp.editor.\(prefix).\(index)"
                    let key = Binding(get: { draft[keyPath: keyPath][safe: index]?.key ?? "" },
                                      set: { if draft[keyPath: keyPath].indices.contains(index) { draft[keyPath: keyPath][index].key = $0 } })
                    let value = Binding(get: { draft[keyPath: keyPath][safe: index]?.value ?? "" },
                                        set: { if draft[keyPath: keyPath].indices.contains(index) { draft[keyPath: keyPath][index].value = $0 } })
                    let secret = Binding(get: { draft[keyPath: keyPath][safe: index]?.secret ?? false },
                                         set: { if draft[keyPath: keyPath].indices.contains(index) { draft[keyPath: keyPath][index].secret = $0 } })
                    let stored = row.hasStoredValue
                    VStack(alignment: .leading, spacing: Pixels(0)) {
                        if index > 0 { SettingsRule() }
                        HStack(spacing: Pixels(6)) {
                            FilledField { focus in
                                TextField("Name", text: key).font(family: Self.mono, size: 12).focused(focus)
                                    .accessibilityIdentifier("\(base).key")
                            }
                            FilledField { focus in
                                if row.secret {
                                    SecureField("Value", text: value,
                                                prompt: Text(verbatim: stored ? "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}" : "Value"))
                                        .focused(focus)
                                        .accessibilityIdentifier("\(base).value")
                                } else {
                                    TextField("Value", text: value).focused(focus).accessibilityIdentifier("\(base).value")
                                }
                            }
                            .frame(width: Pixels(150))
                            IconSwitch(.keepSecret, symbols: IconSwitch.secret, onHelp: "Kept secret", isOn: secret, id: "\(base).secret")
                            IconButton(.remove, help: row.key.isEmpty ? "Remove this entry" : "Remove \(Self.shown(row.key))",
                                       id: "\(base).remove") { draft[keyPath: keyPath].removeAll { $0.id == row.id } }
                        }
                        .frame(maxWidth: .infinity, minHeight: Pixels(44))
                        if row.secret, value.wrappedValue.isEmpty, !stored {
                            Text(verbatim: "Needs a value").font(size: 12).foregroundColor(.errorInk)
                                .padding(Edges(top: Pixels(0), right: Pixels(0), bottom: Pixels(10), left: Pixels(0)))
                                .accessibilityIdentifier("\(base).needs")
                        }
                    }
                }
            }
        }
    }

    @ElementBuilder
    private func sandboxBlock(unsandboxed: Binding<Bool>) -> some ElementGroup {
        let home = app.toolHome.standardizedFileURL.path
        let globalOff = !app.permissionSettings.scopes.sandbox
        heading("Sandbox")
        SettingsCard {
            if globalOff {
                SettingsRow(title: Self.sandboxOffEverywhere, titleInk: .errorInk, titleID: "settings.mcp.editor.sandboxOff") {
                    EmptyGroup()
                }
                SettingsRule()
            }
            SettingsRow(title: "Network", isOn: field(\.network), id: "settings.mcp.editor.network")
                .disabled(draft.unsandboxed || globalOff)
            SettingsRule()
            folders("Readable", scope: .readable, paths: draft.readable, home: home)
            SettingsRule()
            folders("Writable", scope: .writable, paths: draft.writable, home: home)
            SettingsRule()
            SettingsRow(title: "Run without the sandbox", status: draft.unsandboxed ? "Unsandboxed" : nil,
                        statusInk: .errorInk, statusID: "settings.mcp.editor.unsandboxedBadge",
                        isOn: unsandboxed, id: "settings.mcp.editor.unsandboxed")
                .disabled(globalOff)
        }
    }

    @ElementBuilder
    private func folders(_ title: String, scope: FolderScope, paths: [String], home: String) -> some ElementGroup {
        SettingsRow(title: title, titleInk: .mutedInk) {
            HStack(spacing: Pixels(8)) {
                if paths.isEmpty { Text(verbatim: "None").font(size: 12).foregroundColor(.mutedInk) }
                IconButton(.add, help: "Add a \(scope.rawValue) folder", id: "settings.mcp.editor.\(scope.rawValue).add",
                           isDisabled: draft.unsandboxed || !app.permissionSettings.scopes.sandbox) { picking = scope }
            }
        }
        ForEach(Array(paths.enumerated()), id: \.offset) { index, path in
            let shown = PermissionsSettingsView.display(path, home: home)
            VStack(spacing: Pixels(0)) {
                SettingsRule()
                SettingsRow(title: shown, help: shown) {
                    IconButton(.takeOff, help: "Remove \(shown) from the \(scope.rawValue) folders",
                               id: "settings.mcp.editor.\(scope.rawValue).remove.\(index)") {
                        switch scope {
                        case .readable: draft.readable.removeAll { $0 == path }
                        case .writable: draft.writable.removeAll { $0 == path }
                        }
                    }
                }
            }
        }
    }

    @ElementBuilder
    private func rulePicker(_ title: String, selection: Binding<MCPRuleChoice>, id: String) -> some ElementGroup {
        Picker(title, selection: selection) {
            ForEach(MCPRuleChoice.allCases, id: \.self) { choice in Text(verbatim: choice.title).tag(choice) }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .accessibilityIdentifier(id)
    }

    @ElementBuilder
    private func toolsBlock(_ tools: [MCPToolDescriptor]) -> some ElementGroup {
        heading("Tools")
        SettingsCard {
            SettingsRow(title: "Permission for the whole server") {
                rulePicker("Permission for the whole server", selection: field(\.serverRule), id: "settings.mcp.editor.rule")
            }
            if tools.isEmpty {
                SettingsRule()
                SettingsRow(title: "No tools listed yet", status: Self.noToolsHelp, titleID: "settings.mcp.editor.noTools") {
                    EmptyGroup()
                }
            }
            ForEach(tools, id: \.name) { tool in
                VStack(spacing: Pixels(0)) {
                    SettingsRule()
                    toolRow(tool)
                }
            }
        }
    }

    /// A description as one paragraph, so no line of it can pass for one of the app's: a line break or a run of
    /// blanks, which could fill a line, becomes one space. Hidden characters are spelled out, ordinary typography stays.
    private static func paragraph(_ text: String) -> String {
        var out = String.UnicodeScalarView(), blanks = String.UnicodeScalarView(), folds = false
        // Scalar by scalar: a combining mark must not carry the break before it through.
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                folds = folds || !blanks.isEmpty || ["\t", "\n", "\u{B}", "\u{C}", "\r", "\u{85}", "\u{2028}", "\u{2029}"].contains(scalar)
                blanks.append(scalar)
                continue
            }
            out.append(contentsOf: folds ? " ".unicodeScalars : blanks)
            out.append(scalar)
            blanks = .init()
            folds = false
        }
        out.append(contentsOf: folds ? " ".unicodeScalars : blanks)
        return VisibleText.spelledProse(String(out))
    }

    /// The server's own words are quoted as such, so they can't pass for a status of the app.
    private static func toolFacts(_ tool: MCPToolDescriptor) -> [SettingsFact] {
        var facts: [SettingsFact] = []
        if tool.readOnlyHint == true {
            facts.append(SettingsFact(text: "says read-only", id: "settings.mcp.tool.\(tool.name).readOnlyHint"))
        }
        if !tool.description.isEmpty { facts.append(SettingsFact(text: "The server says: \(paragraph(tool.description))", place: .wide)) }
        return facts
    }

    @ElementBuilder
    private func toolRow(_ tool: MCPToolDescriptor) -> some ElementGroup {
        let name = tool.name
        let on = Binding<Bool>(get: { !draft.disabledTools.contains(name) },
                               set: { if $0 { draft.disabledTools.remove(name) } else { draft.disabledTools.insert(name) } })
        let safe = Binding<Bool>(get: { draft.safeTools.contains(name) },
                                 set: { if $0 { draft.safeTools.insert(name) } else { draft.safeTools.remove(name) } })
        let rule = Binding<MCPRuleChoice>(get: { draft.toolRules[name] ?? .standard },
                                          set: { draft.toolRules[name] = $0 })
        let shown = Self.shown(name)
        SettingsRow(title: shown, facts: Self.toolFacts(tool), toggle: on) {
            HStack(spacing: Pixels(8)) {
                IconSwitch(.markSafe, symbols: IconSwitch.safe, onHelp: "Marked as safe", label: "Mark \(shown) as safe",
                           isOn: safe, id: "settings.mcp.tool.\(name).safe")
                rulePicker(shown, selection: rule, id: "settings.mcp.tool.\(name).rule")
                SettingsSwitch(title: shown, isOn: on, id: "settings.mcp.tool.\(name).enabled")
            }
        }
    }

    @ElementBuilder
    private func outputBlock(_ text: String) -> some ElementGroup {
        // The server's own lines: hidden characters spelled out, line breaks kept.
        Text(verbatim: text.isEmpty ? "Nothing yet." : VisibleText.spelledProse(text))
            .font(.system(size: 11, design: .monospaced))
            .foregroundColor(text.isEmpty ? .mutedInk : .primary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(inset(16, 12))
            .background(Color.cardFill)
            .cornerRadius(Pixels(10))
            .accessibilityIdentifier("settings.mcp.editor.output")
    }

    // MARK: - Saving

    /// Commits the draft: secrets to the store, the config to the MCP settings, the rules to the permissions and, for a
    /// renamed server, its state folder (the server is stopped first, so nothing recreates the old folder). A running
    /// server that got a new secret value is restarted, so it sees the value. Returns a
    /// message when a secret could not be stored; the secrets this save had already written, which were not stored
    /// before, are then removed again and the settings are untouched. A value typed over an existing secret cannot be
    /// restored.
    @MainActor
    static func save(_ draft: MCPServerDraft, into app: AppModel) async -> String? {
        // Own and found names count; this server's own current name does not.
        let mine = app.mcpSettings.servers.first { $0.id == draft.id }?.name
        let others = app.mcpSettings.takenNames.subtracting(mine.map { [$0] } ?? [])
        let wanted = draft.name.trimmingCharacters(in: .whitespaces)
        let name = MCPServerConfig.normalizedName(wanted.isEmpty ? draft.originalName : wanted, taken: others)
        var kept = Set<String>()
        var written: [String] = []
        func values(_ rows: [MCPDraftRow], kind: String) throws -> [String: MCPValue] {
            var out: [String: MCPValue] = [:]
            for row in rows {
                let key = row.key.trimmingCharacters(in: .whitespaces)
                if key.isEmpty { continue }
                guard row.secret else { out[key] = .plain(row.value); continue }
                let account = MCPSecrets.account(server: draft.id, kind: kind, key: key)
                if !row.value.isEmpty {
                    try app.secrets.set(row.value, for: account)
                    written.append(account)
                } else if let old = row.account, old != account, let value = app.secrets.value(for: old) {
                    try app.secrets.set(value, for: account)   // the row was renamed: its value goes with it
                    written.append(account)
                } else if let old = row.account, old == account {
                    // untouched: the stored value stays
                }
                kept.insert(account)
                out[key] = .secret(account: account)
            }
            return out
        }
        let transport: MCPTransport
        do {
            switch draft.kind {
            case .local:
                let arguments = draft.arguments.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
                let folder = draft.workingDirectory.trimmingCharacters(in: .whitespaces)
                transport = .stdio(MCPStdio(command: draft.command.trimmingCharacters(in: .whitespaces), arguments: arguments,
                                            environment: try values(draft.environment, kind: "env"),
                                            workingDirectory: folder.isEmpty ? nil : folder))
            case .web:
                transport = .http(MCPHTTP(url: draft.url.trimmingCharacters(in: .whitespaces),
                                          headers: try values(draft.headers, kind: "header")))
            }
        } catch {
            for account in written where !draft.originalAccounts.contains(account) { try? app.secrets.remove(account) }
            return "Couldn\u{2019}t store a secret: \(error.localizedDescription)"
        }
        for account in draft.originalAccounts.subtracting(kept) { try? app.secrets.remove(account) }
        let note = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = MCPServerConfig(
            id: draft.id, name: name, transport: transport, enabled: draft.enabled, outsideContent: draft.outsideContent,
            sandbox: MCPSandbox(network: draft.network, readable: draft.readable, writable: draft.writable,
                                unsandboxed: draft.unsandboxed),
            timeoutSeconds: draft.timeoutSeconds, note: note.isEmpty ? nil : note,
            disabledTools: draft.disabledTools, safeTools: draft.safeTools)
        let renamed = !draft.isNew && draft.originalName != name
        if renamed {
            await app.mcp.stopAndWait(draft.id)
            moveStateFolder(from: draft.originalName, to: name, in: app.dataDirectory)
        }
        app.updatePermissions { settings in
            let oldKey = PermissionSettings.serverRuleKey(draft.originalName)
            for key in settings.rules.keys where key == oldKey || key.hasPrefix(oldKey + "/") { settings.rules[key] = nil }
            settings.rules[PermissionSettings.serverRuleKey(name)] = draft.serverRule.rule
            for (tool, choice) in draft.toolRules {
                settings.rules[PermissionSettings.toolRuleKey(server: name, tool: tool)] = choice.rule
            }
        }
        app.updateMCP { settings in
            if let index = settings.servers.firstIndex(where: { $0.id == config.id }) {
                settings.servers[index] = config
            } else {
                settings.servers.append(config)
            }
        }
        if renamed { await app.flushMCP() }   // the manager must not start the server again under the old name
        if !draft.isNew, !written.isEmpty, app.mcp.isRunning(draft.id) {
            // A new secret keeps the config the same, so the manager would carry on with the old value: restart it.
            await app.flushMCP()
            await app.mcp.restart(draft.id)
        }
        return nil
    }

    /// Commits a found server's draft: its Bismuth-only settings go to the entry, its rules to the permissions. The
    /// name, the enabled state and the connection are never touched.
    @MainActor
    static func saveFound(_ draft: MCPServerDraft, into app: AppModel) {
        guard let id = draft.foundID else { return }
        let sandbox = MCPSandbox(network: draft.network, readable: draft.readable, writable: draft.writable,
                                 unsandboxed: draft.unsandboxed)
        let name = draft.originalName
        app.updatePermissions { settings in
            let key = PermissionSettings.serverRuleKey(name)
            for existing in settings.rules.keys where existing == key || existing.hasPrefix(key + "/") { settings.rules[existing] = nil }
            settings.rules[key] = draft.serverRule.rule
            for (tool, choice) in draft.toolRules {
                settings.rules[PermissionSettings.toolRuleKey(server: name, tool: tool)] = choice.rule
            }
        }
        app.updateFoundEntry(id) { entry in
            entry.outsideContent = draft.outsideContent
            entry.sandbox = sandbox
            entry.timeoutSeconds = draft.timeoutSeconds
            entry.disabledTools = draft.disabledTools
            entry.safeTools = draft.safeTools
        }
    }

    /// Moves `<data>/MCP/<old>/` to `<data>/MCP/<new>/` when both names are valid and nothing is in the way.
    static func moveStateFolder(from old: String, to new: String, in data: URL) {
        guard MCPServerConfig.isValidName(old), MCPServerConfig.isValidName(new) else { return }
        let root = data.appendingPathComponent("MCP", isDirectory: true)
        let source = root.appendingPathComponent(old, isDirectory: true)
        let target = root.appendingPathComponent(new, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path), !fm.fileExists(atPath: target.path) else { return }
        try? fm.moveItem(at: source, to: target)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
