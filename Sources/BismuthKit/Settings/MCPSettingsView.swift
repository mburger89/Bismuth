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
        case .failed(let message): return "Failed: \(message)"
        case .disconnected(let message): return message
        }
    }

    var content: some ElementGroup {
        let app = app
        let settings = app.mcpSettings
        let enabled = Binding(get: { app.mcpSettings.enabled }, set: { value in app.updateMCP { $0.enabled = value } })
        let lookUp = Binding(get: { app.mcpSettings.alwaysLookUp }, set: { value in app.updateMCP { $0.alwaysLookUp = value } })
        let findOthers = Binding(get: { app.mcpSettings.findInOtherApps }, set: { value in app.updateMCP { $0.findInOtherApps = value } })
        let presented = Binding<MCPSheet?>(get: { sheet }, set: { sheet = $0 })
        let removingID = removing
        let removingName = removingID.flatMap { id in settings.servers.first { $0.id == id }?.name } ?? ""
        let confirmingRemove = Binding<Bool>(get: { removing != nil }, set: { if !$0 { removing = nil } })
        let counts = Dictionary(app.mcp.listings().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let findable = app.mcpSettings.findInOtherApps
        let foundServers = findable ? app.foundServers : []
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(12)) {
                if let failure = app.mcpSaveError {
                    Text(verbatim: "Couldn\u{2019}t save these settings: \(failure)").font(size: 12).foregroundColor(.errorInk)
                        .accessibilityIdentifier("settings.mcp.saveError")
                }
                Toggle(isOn: enabled) { Text("Use MCP servers").font(size: 13) }
                    .accessibilityIdentifier("settings.mcp.enabled")
                Toggle(isOn: findOthers) { Text("Find servers in other apps").font(size: 13) }
                    .accessibilityIdentifier("settings.mcp.findInOtherApps")
                Toggle(isOn: lookUp) { Text("Always look tools up").font(size: 13) }
                    .accessibilityIdentifier("settings.mcp.alwaysLookUp")
                Text(verbatim: "Off: a few small servers hand the model their tools directly. On: the model always asks for tools by name first, which keeps long chats lighter.")
                    .font(size: 11).foregroundColor(.mutedInk)
                HStack(spacing: Pixels(8)) {
                    Button("Add server\u{2026}") { sheet = .editor(MCPServerDraft()) }
                        .accessibilityIdentifier("settings.mcp.add")
                    Button("Paste JSON\u{2026}") { sheet = .paste }
                        .accessibilityIdentifier("settings.mcp.paste")
                    Spacer()
                }
                if !settings.unreadable.isEmpty {
                    Text(verbatim: Self.unreadableText(settings.unreadable.count)).font(size: 12).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("settings.mcp.unreadable")
                }
                if settings.servers.isEmpty {
                    Text(verbatim: "No MCP servers yet.").font(size: 12).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("settings.mcp.empty")
                }
                ForEach(settings.servers) { server in
                    serverRow(server, tools: counts[server.id], masterEnabled: settings.enabled)
                }
                if !foundServers.isEmpty {
                    VStack(alignment: .leading, spacing: Pixels(8)) {
                        Text(verbatim: "Found on this Mac").font(size: 14)
                        ForEach(foundServers) { server in
                            foundRow(server, tools: counts[server.id], masterEnabled: settings.enabled)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("settings.mcp.found")
                }
            }
            .padding(Pixels(16))
            .frame(maxWidth: .infinity, alignment: .leading)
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
        let count = tools?.listed == true ? "\(tools?.toolCount ?? 0) tools" : ""
        HStack(spacing: Pixels(8)) {
            Toggle(isOn: on) { Text(verbatim: server.name).font(size: 13).lineLimit(1) }
                .accessibilityIdentifier("\(base).enabled")
            Text(verbatim: Self.statusText(app.mcp.status[id], serverEnabled: server.enabled, masterEnabled: masterEnabled))
                .font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                .accessibilityIdentifier("\(base).status")
            Text(verbatim: count).font(size: 11).foregroundColor(.mutedInk)
                .accessibilityIdentifier("\(base).tools")
            if server.sandbox.unsandboxed {
                Text(verbatim: "Unsandboxed").font(size: 11).foregroundColor(.errorInk)
                    .padding(inset(6, 1))
                    .accessibilityIdentifier("\(base).unsandboxed")
            }
            Spacer()
            Button("Edit\u{2026}") {
                sheet = .editor(MCPServerDraft(server, rules: app.permissionSettings.rules, secrets: app.secrets))
            }
            .accessibilityIdentifier("\(base).edit")
            Button("Restart") { Task { await app.mcp.restart(id) } }
                .disabled(!masterEnabled || !server.enabled)
                .accessibilityIdentifier("\(base).restart")
            Button("Remove") { removing = id }
                .accessibilityIdentifier("\(base).remove")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(base)
    }

    /// One found server: the switch with its name, the status line, and Details. Never the source app or a connection.
    @ElementBuilder
    private func foundRow(_ server: MCPFoundServer, tools: MCPServerManager.Listing?, masterEnabled: Bool) -> some ElementGroup {
        let app = app
        let id = server.id
        let on = Binding(get: { app.mcpSettings.found.first { $0.id == id }?.enabled ?? false },
                         set: { value in app.setFoundEnabled(id, value) })
        let entryOn = on.wrappedValue
        let base = "settings.mcp.found.\(server.name)"
        let count = tools?.listed == true ? "\(tools?.toolCount ?? 0) tools" : ""
        let unsandboxed = app.mcpSettings.found.first { $0.id == id }?.sandbox.unsandboxed ?? false
        VStack(alignment: .leading, spacing: Pixels(1)) {
            HStack(spacing: Pixels(8)) {
                Toggle(isOn: on) { Text(verbatim: server.name).font(size: 13).lineLimit(1) }
                    .accessibilityIdentifier(base)
                Text(verbatim: Self.statusText(app.mcp.status[id], serverEnabled: entryOn, masterEnabled: masterEnabled))
                    .font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                    .accessibilityIdentifier("\(base).status")
                Text(verbatim: count).font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("\(base).tools")
                if unsandboxed {
                    Text(verbatim: "Unsandboxed").font(size: 11).foregroundColor(.errorInk)
                        .padding(inset(6, 1))
                        .accessibilityIdentifier("\(base).unsandboxed")
                }
                Spacer()
                Button("Details\u{2026}") {
                    if let entry = app.mcpSettings.found.first(where: { $0.id == id }) {
                        sheet = .editor(MCPServerDraft(found: server, entry: entry, rules: app.permissionSettings.rules))
                    }
                }
                .accessibilityIdentifier("\(base).details")
            }
            if let problem = server.problem {
                Text(verbatim: problem).font(size: 11).foregroundColor(.errorInk)
                    .padding(Edges(top: Pixels(0), right: Pixels(0), bottom: Pixels(0), left: Pixels(22)))
                    .accessibilityIdentifier("\(base).problem")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(base).row")
    }
}
