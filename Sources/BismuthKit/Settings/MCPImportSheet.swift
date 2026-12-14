import BismuthCore
import Foundation
import MetalUI

/// One app's servers, as the import sheet lists them.
struct MCPImportGroup: Identifiable {
    var source: MCPImportSource
    var servers: [MCPImportedServer]
    var id: String { source.rawValue }

    var title: String {
        switch source {
        case .claudeCode: "Claude Code"
        case .claudeDesktop: "Claude Desktop"
        case .cursor: "Cursor"
        case .lmStudio: "LM Studio"
        }
    }
}

/// Lists the servers other apps have configured, each with a checkbox, and adds the ones the user keeps ticked.
/// Reading only: the other apps' files are never written.
struct MCPImportSheet: Component {
    let app: AppModel
    @State private var groups: [MCPImportGroup] = []
    @State private var loaded = false
    @State private var unchecked: Set<UUID> = []
    @State private var failure: String?
    @Environment(\.dismiss) var dismiss

    /// The servers of every source that has some, with names unique against `taken` and against each other.
    static func load(home: URL, taken: Set<String>) -> [MCPImportGroup] {
        var taken = taken
        var out: [MCPImportGroup] = []
        for source in MCPImport.available(home: home) {
            guard let servers = try? MCPImport.load(source, home: home, taken: taken) else { continue }
            taken.formUnion(servers.map(\.config.name))
            out.append(MCPImportGroup(source: source, servers: servers))
        }
        return out
    }

    var content: some ElementGroup {
        let app = app, dismiss = dismiss
        let listed = groups
        let chosen = listed.flatMap(\.servers).filter { !unchecked.contains($0.config.id) }
        VStack(alignment: .leading, spacing: Pixels(10)) {
            Text(verbatim: "Import MCP servers").font(size: 15)
            Text(verbatim: "Bismuth reads these files and never changes them. Secrets go to your Keychain.")
                .font(size: 12).foregroundColor(.mutedInk)
            ScrollView {
                VStack(alignment: .leading, spacing: Pixels(8)) {
                    if loaded, listed.isEmpty {
                        Text(verbatim: "No servers found.").font(size: 12).foregroundColor(.mutedInk)
                    }
                    ForEach(listed) { group in
                        VStack(alignment: .leading, spacing: Pixels(4)) {
                            Text(verbatim: group.title).font(size: 13)
                                .accessibilityIdentifier("settings.mcp.import.source.\(group.source.rawValue)")
                            ForEach(group.servers, id: \.config.id) { server in serverRow(server, source: group.source) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let failure {
                Text(verbatim: failure).font(size: 12).foregroundColor(.errorInk)
                    .accessibilityIdentifier("settings.mcp.import.error")
            }
            HStack(spacing: Pixels(8)) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("settings.mcp.import.cancel")
                Button("Import") {
                    let result = app.addImportedMCPServers(chosen)
                    if let message = result.failure {
                        // What went in stays in; only the rest can be retried.
                        failure = message
                        unchecked.formUnion(result.added)
                    } else {
                        dismiss()
                    }
                }
                .disabled(chosen.isEmpty)
                .accessibilityIdentifier("settings.mcp.import.confirm")
            }
        }
        .padding(Pixels(16))
        .frame(width: Pixels(520), height: Pixels(460))
        .onAppear {
            guard !loaded else { return }
            let taken = Set(app.mcpSettings.servers.map(\.name))
            let found = Self.load(home: app.toolHome, taken: taken)
            groups = found
            unchecked = Set(found.flatMap(\.servers).filter { $0.problem != nil }.map(\.config.id))
            loaded = true
        }
    }

    @ElementBuilder
    private func serverRow(_ server: MCPImportedServer, source: MCPImportSource) -> some ElementGroup {
        let id = server.config.id
        let on = Binding<Bool>(get: { !unchecked.contains(id) },
                               set: { if $0 { unchecked.remove(id) } else { unchecked.insert(id) } })
        VStack(alignment: .leading, spacing: Pixels(1)) {
            Toggle(isOn: on) { Text(verbatim: server.config.name).font(size: 13) }
                .accessibilityIdentifier("settings.mcp.import.\(source.rawValue).\(server.config.name)")
            if let problem = server.problem {
                Text(verbatim: problem).font(size: 11).foregroundColor(.errorInk)
                    .padding(Edges(top: Pixels(0), right: Pixels(0), bottom: Pixels(0), left: Pixels(22)))
            }
        }
    }
}

/// A text box for one `{"mcpServers": ...}` block (or a bare name-to-entry map), and an Add button.
struct MCPPasteSheet: Component {
    static let invalidMessage = "That isn\u{2019}t MCP server JSON. Paste a {\"mcpServers\": {\u{2026}}} block."

    let app: AppModel
    @State private var text = ""
    @State private var failure: String?
    @Environment(\.dismiss) var dismiss

    var content: some ElementGroup {
        let app = app, dismiss = dismiss
        let text = Binding(get: { self.text }, set: { self.text = $0 })
        VStack(alignment: .leading, spacing: Pixels(10)) {
            Text(verbatim: "Paste MCP server JSON").font(size: 15)
            Text(verbatim: "The block most servers show in their README, for example {\"mcpServers\": {\"name\": {\"command\": \u{2026}}}}.")
                .font(size: 12).foregroundColor(.mutedInk)
            TextEditor("", text: text).frame(height: Pixels(200))
                .accessibilityIdentifier("settings.mcp.paste.text")
            if let failure {
                Text(verbatim: failure).font(size: 12).foregroundColor(.errorInk)
                    .accessibilityIdentifier("settings.mcp.paste.error")
            }
            HStack(spacing: Pixels(8)) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("settings.mcp.paste.cancel")
                Button("Add") {
                    let taken = Set(app.mcpSettings.servers.map(\.name))
                    guard let servers = try? MCPImport.parse(Data(self.text.utf8), taken: taken), !servers.isEmpty else {
                        failure = Self.invalidMessage
                        return
                    }
                    let result = app.addImportedMCPServers(servers)
                    if let message = result.failure {
                        failure = result.added.isEmpty ? message : "\(message) The others were added."
                        if !result.added.isEmpty { self.text = "" }   // pasting it again would add them a second time
                    } else {
                        dismiss()
                    }
                }
                .disabled(self.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("settings.mcp.paste.add")
            }
        }
        .padding(Pixels(16))
        .frame(width: Pixels(520))
    }
}
