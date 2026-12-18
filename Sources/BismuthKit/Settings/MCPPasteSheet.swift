import BismuthCore
import Foundation
import MetalUI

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
                    let taken = app.mcpSettings.takenNames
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
