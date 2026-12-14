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

    static func stepLimitTitle(_ limit: Int) -> String { limit == 0 ? "No limit" : String(limit) }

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
        let level = binding(\.level), engine = binding(\.searchEngine)
        let network = binding(\.scopes.network), autoLoad = binding(\.autoLoadImages), shell = binding(\.scopes.shell)
        let sandboxOn = Binding<Bool>(
            get: { app.permissionSettings.scopes.sandbox },
            set: { value in
                if value { app.updatePermissions { $0.scopes.sandbox = true } } else { confirmingSandboxOff = true }
            })
        let confirmingOff = Binding(get: { confirmingSandboxOff }, set: { confirmingSandboxOff = $0 })
        let home = app.toolHome.standardizedFileURL.path
        let denied = Scopes.denyList(home: app.toolHome, dataDirectory: app.dataDirectory)
        let importing = Binding(get: { picking != nil }, set: { if !$0 { picking = nil } })
        let target = picking
        let rules = settings.rules.keys.sorted()
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(14)) {
                if let failure = app.permissionsSaveError {
                    Text(verbatim: "Couldn\u{2019}t save these settings: \(failure)").font(size: 12).foregroundColor(.errorInk)
                        .accessibilityIdentifier("permissions-save-error")
                }
                header("Default level")
                Picker("Default level", selection: level) {
                    ForEach([PermissionLevel.chatOnly, .askFirst, .trusted, .fullAccess], id: \.self) { value in
                        Text(verbatim: Self.levelTitle(value)).tag(value)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("permission-level")
                Text(verbatim: "What a new chat starts with. Each chat can change it.").font(size: 11).foregroundColor(.mutedInk)

                header("Rules")
                if rules.isEmpty {
                    Text(verbatim: "No rules yet. Choosing \u{201C}Always allow\u{201D} on a tool in a chat adds one.")
                        .font(size: 12).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("rules-empty")
                } else {
                    ForEach(rules, id: \.self) { tool in ruleRow(tool) }
                }

                header("Folders")
                folderList("Readable", scope: .readable, paths: settings.scopes.readable, home: home)
                folderList("Writable", scope: .writable, paths: settings.scopes.writable, home: home)
                Text(verbatim: "A chat\u{2019}s own work folder is always writable. These are never reachable, whatever the folders say:")
                    .font(size: 11).foregroundColor(.mutedInk)
                VStack(alignment: .leading, spacing: Pixels(2)) {
                    ForEach(denied, id: \.self) { path in
                        Text(verbatim: Self.display(path, home: home)).font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("deny-list")

                header("Network")
                Toggle(isOn: network) { Text("Let the model search and read web pages").font(size: 13) }
                    .accessibilityIdentifier("scope-network")
                Toggle(isOn: autoLoad) { Text("Load pictures in answers automatically").font(size: 13) }
                    .accessibilityIdentifier("settings.permissions.autoLoadImages")
                Text(verbatim: Self.autoLoadImagesNote).font(size: 11).foregroundColor(.mutedInk)

                header("Shell")
                Toggle(isOn: shell) { Text("Let the model run shell commands").font(size: 13) }
                    .accessibilityIdentifier("scope-shell")

                header("Sandbox")
                Toggle(isOn: sandboxOn) { Text("Use the sandbox").font(size: 13) }
                    .accessibilityIdentifier("settings.permissions.sandbox")
                if !settings.scopes.sandbox {
                    Text(verbatim: Self.sandboxOffNote).font(size: 12).foregroundColor(.errorInk)
                        .accessibilityIdentifier("settings.permissions.sandboxOffNote")
                }

                header("Tool steps")
                HStack(spacing: Pixels(8)) {
                    Text(verbatim: "Stop a run after").font(size: 13)
                    Picker("Step limit", selection: stepLimit) {
                        ForEach(PermissionSettings.stepLimitChoices, id: \.self) { value in
                            Text(verbatim: Self.stepLimitTitle(value)).tag(value)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .accessibilityIdentifier("step-limit")
                    Text(verbatim: "tool steps").font(size: 13)
                    Spacer()
                }

                CommandLineInstallRow(home: app.toolHome)

                header("Browser")
                HStack(spacing: Pixels(8)) {
                    Text(verbatim: "Search engine").font(size: 13)
                    Spacer()
                    Picker("Search engine", selection: engine) {
                        ForEach(SearchEngine.allCases, id: \.self) { value in Text(verbatim: Self.engineTitle(value)).tag(value) }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .accessibilityIdentifier("search-engine")
                }
                HStack(spacing: Pixels(8)) {
                    Button("Clear browsing data") { Task { await app.clearBrowsingData() } }
                        .disabled(app.clearBrowserData == nil)
                        .accessibilityIdentifier("clear-browser-data")
                    if let status = app.browserDataStatus {
                        Text(verbatim: status).font(size: 11).foregroundColor(.mutedInk).lineLimit(2)
                            .accessibilityIdentifier("browser-data-status")
                    }
                }
            }
            .padding(Pixels(16))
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

    @ElementBuilder
    private func header(_ title: String) -> some ElementGroup {
        Text(verbatim: title).font(size: 14).padding(Edges(top: Pixels(6), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
    }

    @ElementBuilder
    private func ruleRow(_ tool: String) -> some ElementGroup {
        let app = app
        let rule = Binding<ToolRule>(get: { app.permissionSettings.rules[tool] ?? .ask },
                                     set: { value in app.updatePermissions { $0.rules[tool] = value } })
        HStack(spacing: Pixels(8)) {
            Text(verbatim: tool).font(size: 13).lineLimit(1)
            Spacer()
            Picker(tool, selection: rule) {
                ForEach([ToolRule.always, .ask, .never], id: \.self) { value in Text(verbatim: Self.ruleTitle(value)).tag(value) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .accessibilityIdentifier("rule-\(tool)")
            Button("Remove") { app.updatePermissions { $0.rules[tool] = nil } }
                .accessibilityIdentifier("rule-remove-\(tool)")
        }
    }

    @ElementBuilder
    private func folderList(_ title: String, scope: FolderScope, paths: [String], home: String) -> some ElementGroup {
        let app = app
        VStack(alignment: .leading, spacing: Pixels(4)) {
            HStack(spacing: Pixels(8)) {
                Text(verbatim: title).font(size: 12).foregroundColor(.mutedInk)
                Spacer()
                Button("Add\u{2026}") { picking = scope }
                    .accessibilityIdentifier("folder-add-\(scope.rawValue)")
            }
            if paths.isEmpty {
                Text(verbatim: "None").font(size: 12).foregroundColor(.mutedInk)
            }
            ForEach(Array(paths.enumerated()), id: \.offset) { index, path in
                HStack(spacing: Pixels(8)) {
                    Text(verbatim: Self.display(path, home: home)).font(size: 13).lineLimit(1)
                        .accessibilityIdentifier("folder-\(scope.rawValue)-\(index)")
                    Spacer()
                    Button("Remove") {
                        app.updatePermissions { settings in
                            switch scope {
                            case .readable: settings.scopes.readable.removeAll { $0 == path }
                            case .writable: settings.scopes.writable.removeAll { $0 == path }
                            }
                        }
                    }
                    .accessibilityIdentifier("folder-remove-\(scope.rawValue)-\(index)")
                }
            }
        }
    }
}
