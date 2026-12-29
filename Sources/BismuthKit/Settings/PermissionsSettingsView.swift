import BismuthCore
import Foundation
import MetalUI

/// Which folder list the folder picker adds to.
enum FolderScope: String, Sendable { case readable, writable }

/// Permissions, folders, network, shell and the browser. Reads `app.permissionSettings`; every change goes through
/// `AppModel.updatePermissions`, which writes `permissions.json` behind.
struct PermissionsSettingsView: Component {
    let app: AppModel
    @State private var picking: FolderScope?
    @State private var confirmingSandboxOff = false
    @State private var showingDenied = false
    @Environment(\.windowSize) var windowSize

    static let levelHelp = "What a new chat starts with. Each chat can change it."
    static let noRulesText = "No rules yet. Choosing \u{201C}Always allow\u{201D} on a tool in a chat adds one."
    static let neverReachableNote = "A chat\u{2019}s own work folder is always writable. These are never reachable, whatever the folders say:"
    static let autoLoadImagesNote = "The model picks these addresses, so a web page it read could use one to send out what\u{2019}s in the chat."

    static let sandboxOffTitle = "Turn off the sandbox?"
    static let sandboxOffMessage = "Shell commands and local MCP servers will run with your full access. Folder and network limits won\u{2019}t apply to them."
    static let sandboxOffNote = "The sandbox is off: folder limits and the network switch don\u{2019}t apply to shell commands or local MCP servers."

    static func levelTitle(_ level: PermissionLevel) -> String {
        switch level {
        case .chatOnly: "Chat only"
        case .askFirst: "Ask first"
        case .trusted: "Trusted"
        case .fullAccess: "Full access"
        }
    }

    static func ruleTitle(_ rule: ToolRule) -> String {
        switch rule {
        case .always: "Always allow"
        case .ask: "Ask"
        case .never: "Never"
        }
    }

    static func stepLimitTitle(_ limit: Int) -> String { limit == 0 ? "No limit" : "\(limit) tool steps" }

    static func engineTitle(_ engine: SearchEngine) -> String {
        switch engine {
        case .duckDuckGo: "DuckDuckGo"
        case .brave: "Brave"
        case .bing: "Bing"
        case .google: "Google"
        }
    }

    /// A path with the home folder shown as `~`.
    static func display(_ path: String, home: String) -> String {
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// The real path of a folder the user picked (symbolic links resolved, as the tools check scopes by real path).
    static func realPath(_ url: URL) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if realpath(url.path, &buffer) != nil { return String(cString: buffer) }
        return url.standardizedFileURL.path
    }

    /// Adds a picked folder to a list, once.
    static func add(_ url: URL, to scope: FolderScope, in settings: inout PermissionSettings) {
        let path = realPath(url)
        switch scope {
        case .readable: if !settings.scopes.readable.contains(path) { settings.scopes.readable.append(path) }
        case .writable: if !settings.scopes.writable.contains(path) { settings.scopes.writable.append(path) }
        }
    }

    private func binding<V>(_ keyPath: WritableKeyPath<PermissionSettings, V>) -> Binding<V> {
        let app = app
        return Binding(get: { app.permissionSettings[keyPath: keyPath] },
                       set: { value in app.updatePermissions { $0[keyPath: keyPath] = value } })
    }

    var content: some ElementGroup {
        let app = app
        let settings = app.permissionSettings
        let stepLimit = binding(\.maxToolSteps)
        let engine = binding(\.searchEngine)
        let network = binding(\.scopes.network), autoLoad = binding(\.autoLoadImages), shell = binding(\.scopes.shell)
        let sandboxOn = Binding<Bool>(
            get: { app.permissionSettings.scopes.sandbox },
            set: { value in
                if value { app.updatePermissions { $0.scopes.sandbox = true } } else { confirmingSandboxOff = true }
            })
        let confirmingOff = Binding(get: { confirmingSandboxOff }, set: { confirmingSandboxOff = $0 })
        let home = app.toolHome.standardizedFileURL.path
        let importing = Binding(get: { picking != nil }, set: { if !$0 { picking = nil } })
        let target = picking
        let rules = settings.rules.keys.sorted()
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(0)) {
                SettingsPage {
                    if let failure = app.permissionsSaveError {
                        Text(verbatim: "Couldn\u{2019}t save these settings: \(failure)").font(size: 12).foregroundColor(.errorInk)
                            .accessibilityIdentifier("permissions-save-error")
                    }
                    SettingsHeader("New chats")
                    SettingsCard { levelRow }

                    SettingsHeader("Rules")
                    SettingsCard {
                        if rules.isEmpty {
                            SettingsRow(title: Self.noRulesText, titleInk: .mutedInk, titleID: "rules-empty") { EmptyGroup() }
                        }
                        ForEach(Array(rules.enumerated()), id: \.element) { index, tool in
                            VStack(spacing: Pixels(0)) {
                                if index > 0 { SettingsRule() }
                                ruleRow(tool)
                            }
                        }
                    }

                    SettingsHeader("Folders")
                    SettingsCard {
                        folderList("Readable", scope: .readable, paths: settings.scopes.readable, home: home)
                        SettingsRule()
                        folderList("Writable", scope: .writable, paths: settings.scopes.writable, home: home)
                        SettingsRule()
                        neverReachable(home: home)
                    }

                    SettingsHeader("What tools may do")
                    SettingsCard {
                        SettingsRow(title: "Let the model search and read web pages", isOn: network, id: "scope-network")
                        SettingsRule()
                        SettingsRow(title: "Load pictures in answers automatically", status: Self.autoLoadImagesNote,
                                    help: Self.autoLoadImagesNote, isOn: autoLoad, id: "settings.permissions.autoLoadImages")
                        SettingsRule()
                        SettingsRow(title: "Let the model run shell commands", isOn: shell, id: "scope-shell")
                        SettingsRule()
                        SettingsRow(title: "Use the sandbox", status: settings.scopes.sandbox ? nil : Self.sandboxOffNote,
                                    statusInk: .errorInk, statusID: "settings.permissions.sandboxOffNote",
                                    isOn: sandboxOn, id: "settings.permissions.sandbox")
                        SettingsRule()
                        SettingsRow(title: "Stop a run after") {
                            Picker("Step limit", selection: stepLimit) {
                                ForEach(PermissionSettings.stepLimitChoices, id: \.self) { value in
                                    Text(verbatim: Self.stepLimitTitle(value)).tag(value)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .accessibilityIdentifier("step-limit")
                        }
                    }

                    SettingsHeader("Browser")
                    SettingsCard {
                        SettingsRow(title: "Search engine") {
                            Picker("Search engine", selection: engine) {
                                ForEach(SearchEngine.allCases, id: \.self) { value in Text(verbatim: Self.engineTitle(value)).tag(value) }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .accessibilityIdentifier("search-engine")
                        }
                        SettingsRule()
                        SettingsRow(title: "Browsing data", status: app.browserDataStatus, statusID: "browser-data-status") {
                            IconButton(.remove, help: "Clear browsing data", id: "clear-browser-data",
                                       isDisabled: app.clearBrowserData == nil) { Task { await app.clearBrowsingData() } }
                        }
                    }

                    CommandLineInstallRow(home: app.toolHome)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fileImporter(isPresented: importing, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
                guard let target, case .success(let urls) = result else { return }
                app.updatePermissions { settings in for url in urls { Self.add(url, to: target, in: &settings) } }
            }
            .fileDialogConfirmationLabel("Add folder")
            .alert(Self.sandboxOffTitle, isPresented: confirmingOff) {
                Button("Turn off", role: .destructive) { app.updatePermissions { $0.scopes.sandbox = false } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(verbatim: Self.sandboxOffMessage)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("permissions-settings")
    }

    /// Four levels don't fit beside their title in a narrow window: they go under it.
    @ElementBuilder
    private var levelRow: some ElementGroup {
        if windowSize.width.value < 560 {
            VStack(alignment: .leading, spacing: Pixels(6)) {
                Text(verbatim: "Default level").font(size: 13)
                levelPicker
            }
            .padding(inset(0, 10))
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(Self.levelHelp)
        } else {
            SettingsRow(title: "Default level", help: Self.levelHelp) { levelPicker }
        }
    }

    @ElementBuilder
    private var levelPicker: some ElementGroup {
        Picker("Default level", selection: binding(\.level)) {
            ForEach([PermissionLevel.chatOnly, .askFirst, .trusted, .fullAccess], id: \.self) { value in
                Text(verbatim: Self.levelTitle(value)).tag(value)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("permission-level")
    }

    @ElementBuilder
    private func ruleRow(_ tool: String) -> some ElementGroup {
        let app = app
        let rule = Binding<ToolRule>(get: { app.permissionSettings.rules[tool] ?? .ask },
                                     set: { value in app.updatePermissions { $0.rules[tool] = value } })
        // The key holds a server's tool name: shown with hidden characters spelled out.
        let shown = MCPServerEditor.shown(tool)
        SettingsRow(title: shown) {
            HStack(spacing: Pixels(8)) {
                Picker(shown, selection: rule) {
                    ForEach([ToolRule.always, .ask, .never], id: \.self) { value in Text(verbatim: Self.ruleTitle(value)).tag(value) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("rule-\(tool)")
                IconButton(.remove, help: "Remove the rule for \(shown)", id: "rule-remove-\(tool)") {
                    app.updatePermissions { $0.rules[tool] = nil }
                }
            }
        }
    }

    @ElementBuilder
    private func folderList(_ title: String, scope: FolderScope, paths: [String], home: String) -> some ElementGroup {
        let app = app
        SettingsRow(title: title, titleInk: .mutedInk) {
            HStack(spacing: Pixels(8)) {
                if paths.isEmpty { Text(verbatim: "None").font(size: 12).foregroundColor(.mutedInk) }
                IconButton(.add, help: "Add a \(scope.rawValue) folder", id: "folder-add-\(scope.rawValue)") { picking = scope }
            }
        }
        ForEach(Array(paths.enumerated()), id: \.offset) { index, path in
            VStack(spacing: Pixels(0)) {
                SettingsRule()
                SettingsRow(title: Self.display(path, home: home), help: Self.display(path, home: home),
                            titleID: "folder-\(scope.rawValue)-\(index)") {
                    IconButton(.takeOff, help: "Remove \(Self.display(path, home: home)) from the \(scope.rawValue) folders",
                               id: "folder-remove-\(scope.rawValue)-\(index)") {
                        app.updatePermissions { settings in
                            switch scope {
                            case .readable: settings.scopes.readable.removeAll { $0 == path }
                            case .writable: settings.scopes.writable.removeAll { $0 == path }
                            }
                        }
                    }
                }
            }
        }
    }

    @ElementBuilder
    private func neverReachable(home: String) -> some ElementGroup {
        let showing = showingDenied
        SettingsRow(title: "Never reachable", help: Self.neverReachableNote) {
            IconButton(.showAll, help: showing ? "Hide what is never reachable" : "Show what is never reachable",
                       id: "deny-list-show") { showingDenied.toggle() }
        }
        if showing {
            VStack(alignment: .leading, spacing: Pixels(4)) {
                Text(verbatim: Self.neverReachableNote).font(size: 12).foregroundColor(.mutedInk)
                ForEach(Scopes.denyList(home: app.toolHome, dataDirectory: app.dataDirectory), id: \.self) { path in
                    Text(verbatim: Self.display(path, home: home)).font(size: 12).foregroundColor(.mutedInk)
                }
            }
            .padding(Edges(top: Pixels(0), right: Pixels(0), bottom: Pixels(10), left: Pixels(0)))
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("deny-list")
        }
    }
}
