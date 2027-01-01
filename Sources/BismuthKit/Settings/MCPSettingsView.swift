import BismuthCore
import Foundation
import MetalUI

/// What the MCP tab can present: the editor for one server (own or found) or the paste box.
enum MCPSheet: Identifiable {
    case editor(MCPServerDraft)
    case paste

    var id: String {
        switch self {
        case .editor(let draft): "editor-\(draft.id.uuidString)"
        case .paste: "paste"
        }
    }
}

/// The MCP servers tab: the two switches, the servers with their state, and the ways to add one. Reads
/// `app.mcpSettings`; every change goes through `AppModel.updateMCP`, which writes `mcp.json` behind.
struct MCPSettingsView: Component {
    let app: AppModel
    @State private var sheet: MCPSheet?
    /// The server the Remove alert asks about.
    @State private var removing: UUID?

    static let removeMessage = "Its settings, stored tokens and cached files are deleted."

    static let lookUpHelp = "Off: a few small servers hand the model their tools directly. On: the model always asks for tools "
        + "by name first, which keeps long chats lighter."

    static let setupChangedText = "Changed since you switched it on. Check it and switch it on again."

    /// The red line under a found server: what keeps it from being filled, else why it was switched off.
    static func foundNote(_ problem: String?, entry: MCPFoundEntry?) -> String? {
        if let problem { return MCPServerEditor.shown(problem) }
        guard let entry, entry.setupChanged, !entry.enabled else { return nil }
        return setupChangedText
    }

    /// Whether the status is a reason the server isn't working, which is shown in red.
    static func isProblem(_ status: MCPServerStatus?, serverEnabled: Bool, masterEnabled: Bool) -> Bool {
        guard masterEnabled, serverEnabled else { return false }
        switch status {
        case .failed, .disconnected: return true
        default: return false
        }
    }

    /// The line under the switches when `mcp.json` holds server entries this version can't read.
    static func unreadableText(_ count: Int) -> String {
        count == 1 ? "1 entry this version can't read" : "\(count) entries this version can't read"
    }

    /// The status line of a server row.
    static func statusText(_ status: MCPServerStatus?, serverEnabled: Bool, masterEnabled: Bool) -> String {
        guard masterEnabled, serverEnabled else { return "Off" }
        switch status ?? .notStarted {
        case .notStarted: return "Not started"
        case .starting: return "Starting\u{2026}"
        case .connected: return "Connected"
        case .failed(let message): return "Failed: \(MCPServerEditor.shown(message))"
        case .disconnected(let message): return MCPServerEditor.shown(message)
        }
    }

    /// Only a program on this Mac can run outside the sandbox.
    private static func unsandboxed(_ sandbox: MCPSandbox, _ transport: MCPTransport) -> Bool {
        if case .http = transport { false } else { sandbox.unsandboxed }
    }

    /// "Unsandboxed" beside the name, the tool count after the status (under it when the status is a problem), and a
    /// found server's problem.
    static func facts(_ base: String, unsandboxed: Bool, tools: String?, problem: Bool, note: String?) -> [SettingsFact] {
        var facts: [SettingsFact] = []
        if unsandboxed { facts.append(SettingsFact(text: "Unsandboxed", ink: .errorInk, id: "\(base).unsandboxed", place: .title)) }
        if let tools { facts.append(SettingsFact(text: tools, id: "\(base).tools", place: problem ? .below : .status)) }
        if let note { facts.append(SettingsFact(text: note, ink: .errorInk, id: "\(base).problem")) }
        return facts
    }

    var content: some ElementGroup {
        let app = app
        let settings = app.mcpSettings
        let enabled = Binding(get: { app.mcpSettings.enabled }, set: { value in app.updateMCP { $0.enabled = value } })
        let lookUp = Binding(get: { app.mcpSettings.alwaysLookUp }, set: { value in app.updateMCP { $0.alwaysLookUp = value } })
        let findOthers = Binding(get: { app.mcpSettings.findInOtherApps }, set: { value in app.updateMCP { $0.findInOtherApps = value } })
        let presented = Binding<MCPSheet?>(get: { sheet }, set: { sheet = $0 })
        let removingID = removing
        let removingName = removingID.flatMap { id in settings.servers.first { $0.id == id }.map { MCPServerEditor.shown($0.name) } } ?? ""
        let confirmingRemove = Binding<Bool>(get: { removing != nil }, set: { if !$0 { removing = nil } })
        let counts = Dictionary(app.mcp.listings().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let findable = app.mcpSettings.findInOtherApps
        let foundServers = findable ? app.foundServers : []
        ScrollView {
            SettingsPage(startsWithCard: app.mcpSaveError == nil) {
                if let failure = app.mcpSaveError {
                    Text(verbatim: "Couldn\u{2019}t save these settings: \(failure)").font(size: 12).foregroundColor(.errorInk)
                        .accessibilityIdentifier("settings.mcp.saveError")
                }
                SettingsCard {
                    SettingsRow(title: "Use MCP servers", isOn: enabled, id: "settings.mcp.enabled")
                    SettingsRule()
                    SettingsRow(title: "Find servers in other apps", isOn: findOthers, id: "settings.mcp.findInOtherApps")
                    SettingsRule()
                    SettingsRow(title: "Always look tools up", help: Self.lookUpHelp, isOn: lookUp, id: "settings.mcp.alwaysLookUp")
                }
                SettingsHeader("Your servers") {
                    IconButton(.add, help: "Add server", id: "settings.mcp.add") { sheet = .editor(MCPServerDraft()) }
                    IconButton(.pasteJSON, id: "settings.mcp.paste") { sheet = .paste }
                }
                if !settings.unreadable.isEmpty {
                    Text(verbatim: Self.unreadableText(settings.unreadable.count)).font(size: 12).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("settings.mcp.unreadable")
                }
                SettingsCard {
                    if settings.servers.isEmpty {
                        SettingsRow(title: "No MCP servers yet.", titleInk: .mutedInk, titleID: "settings.mcp.empty") { EmptyGroup() }
                    }
                    ForEach(Array(settings.servers.enumerated()), id: \.element.id) { index, server in
                        VStack(spacing: Pixels(0)) {
                            if index > 0 { SettingsRule() }
                            serverRow(server, tools: counts[server.id], masterEnabled: settings.enabled)
                        }
                    }
                }
                if !foundServers.isEmpty {
                    VStack(alignment: .leading, spacing: Pixels(4)) {
                        SettingsHeader("Found on this Mac")
                        SettingsCard {
                            ForEach(Array(foundServers.enumerated()), id: \.element.id) { index, server in
                                VStack(spacing: Pixels(0)) {
                                    if index > 0 { SettingsRule() }
                                    foundRow(server, tools: counts[server.id], masterEnabled: settings.enabled)
                                }
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("settings.mcp.found")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("settings.mcp")
        .onAppear { Task { await app.refreshFoundServers() } }
        .sheet(item: presented) { item in
            switch item {
            case .editor(let draft): MCPServerEditor(app: app, draft: draft)
            case .paste: MCPPasteSheet(app: app)
            }
        }
        .alert("Remove \(removingName)?", isPresented: confirmingRemove) {
            Button("Remove", role: .destructive) {
                if let id = removingID { Task { await app.removeMCPServer(id) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: Self.removeMessage)
        }
    }

    @ElementBuilder
    private func serverRow(_ server: MCPServerConfig, tools: MCPServerManager.Listing?, masterEnabled: Bool) -> some ElementGroup {
        let app = app
        let id = server.id
        let on = Binding(get: { app.mcpSettings.servers.first { $0.id == id }?.enabled ?? false },
                         set: { value in app.updateMCP { settings in
                             if let index = settings.servers.firstIndex(where: { $0.id == id }) { settings.servers[index].enabled = value }
                         } })
        let base = "settings.mcp.row.\(server.name)"
        let name = MCPServerEditor.shown(server.name)
        let count = tools?.listed == true ? "\(tools?.toolCount ?? 0) tools" : nil
        let problem = Self.isProblem(app.mcp.status[id], serverEnabled: server.enabled, masterEnabled: masterEnabled)
        VStack(spacing: Pixels(0)) {
            SettingsRow(
                title: name, status: Self.statusText(app.mcp.status[id], serverEnabled: server.enabled, masterEnabled: masterEnabled),
                statusInk: problem ? .errorInk : .mutedInk, titleLines: 1, statusID: "\(base).status",
                facts: Self.facts(base, unsandboxed: Self.unsandboxed(server.sandbox, server.transport), tools: count, problem: problem, note: nil),
                toggle: on
            ) {
                HStack(spacing: Pixels(4)) {
                    IconButton(.edit, help: "Edit \(name)", id: "\(base).edit") {
                        sheet = .editor(MCPServerDraft(server, rules: app.permissionSettings.rules, secrets: app.secrets))
                    }
                    IconButton(.again, help: "Restart \(name)", id: "\(base).restart",
                               isDisabled: !masterEnabled || !server.enabled) { Task { await app.mcp.restart(id) } }
                    IconButton(.remove, help: "Remove \(name)", id: "\(base).remove") { removing = id }
                    SettingsSwitch(title: name, isOn: on, id: "\(base).enabled")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(base)
    }

    /// One found server: its name, the status line, Details and the switch. Never the source app or a connection.
    @ElementBuilder
    private func foundRow(_ server: MCPFoundServer, tools: MCPServerManager.Listing?, masterEnabled: Bool) -> some ElementGroup {
        let app = app
        let id = server.id
        let on = Binding(get: { app.mcpSettings.found.first { $0.id == id }?.enabled ?? false },
                         set: { value in app.setFoundEnabled(id, value) })
        let entryOn = on.wrappedValue
        let name = MCPServerEditor.shown(server.name)
        let base = "settings.mcp.found.\(server.name)"
        let count = tools?.listed == true ? "\(tools?.toolCount ?? 0) tools" : nil
        let stored = app.mcpSettings.found.first { $0.id == id }
        let unsandboxed = stored.map { Self.unsandboxed($0.sandbox, server.transport) } ?? false
        let problem = Self.isProblem(app.mcp.status[id], serverEnabled: entryOn, masterEnabled: masterEnabled)
        VStack(spacing: Pixels(0)) {
            SettingsRow(
                title: name, status: Self.statusText(app.mcp.status[id], serverEnabled: entryOn, masterEnabled: masterEnabled),
                statusInk: problem ? .errorInk : .mutedInk, titleLines: 1, statusID: "\(base).status",
                facts: Self.facts(base, unsandboxed: unsandboxed, tools: count, problem: problem,
                                  note: Self.foundNote(server.problem, entry: stored)),
                toggle: on
            ) {
                HStack(spacing: Pixels(4)) {
                    IconButton(.details, help: "Details for \(name)", id: "\(base).details") {
                        if let entry = app.mcpSettings.found.first(where: { $0.id == id }) {
                            sheet = .editor(MCPServerDraft(found: server, entry: entry, rules: app.permissionSettings.rules))
                        }
                    }
                    SettingsSwitch(title: name, isOn: on, id: base)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(base).row")
    }

}
