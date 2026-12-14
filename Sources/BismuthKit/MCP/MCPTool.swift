import BismuthBrowse
import BismuthCore
import Foundation

/// One switched-on MCP tool as a chat tool: it runs the call through the manager and maps the result.
struct MCPTool: BismuthTool {
    let spec: ToolSpec
    let handle: MCPToolHandle
    let manager: MCPServerManager
    let snapshots: SnapshotStore?
    /// Whether the loaded model can see images, read when a call finishes.
    let canSeeImages: @Sendable () async -> Bool

    init(handle: MCPToolHandle, exposedName: String, manager: MCPServerManager, snapshots: SnapshotStore?,
         canSeeImages: @escaping @Sendable () async -> Bool) {
        self.handle = handle
        self.manager = manager
        self.snapshots = snapshots
        self.canSeeImages = canSeeImages
        let schema: JSONValue
        if case .object = handle.descriptor.inputSchema {
            schema = handle.descriptor.inputSchema
        } else {
            schema = .object(["type": .string("object"), "properties": .object([:])])
        }
        spec = ToolSpec(name: exposedName, description: handle.descriptor.description, parameters: schema,
                        isReadOnly: handle.safe, group: .mcp, choosesTarget: false,
                        origin: MCPOrigin(serverID: handle.serverID, server: handle.server, tool: handle.descriptor.name,
                                          outsideContent: handle.outsideContent, unsandboxed: handle.unsandboxed,
                                          readOnlyHint: handle.descriptor.readOnlyHint))
    }

    func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        do {
            let result = try await manager.call(handle, arguments: call.arguments)
            let canSee = await canSeeImages()
            let store = snapshots, chatID = context.chatID
            return MCPResultMapping.output(result, budgetTokens: context.resultBudgetTokens, canSeeImages: canSee) { data, ext in
                guard let store else { throw CocoaError(.fileWriteUnknown) }
                let name = try store.save(data, chatID: chatID, blockID: "mcp-\(UUID().uuidString)", fileExtension: ext)
                return store.url(chatID: chatID, file: name)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let stopped as MCPServerStopped {
            return ToolOutput(text: stopped.localizedDescription, isError: true)
        } catch {
            return ToolOutput(text: "The \(handle.server) server isn't working: \(error.localizedDescription)", isError: true)
        }
    }

    /// The registry's MCP tools for `handles`, named by `MCPToolNaming` against `reserved`.
    static func tools(_ handles: [MCPToolHandle], reserved: Set<String>, manager: MCPServerManager,
                      snapshots: SnapshotStore?, canSeeImages: @escaping @Sendable () async -> Bool) -> [MCPTool] {
        let names = MCPToolNaming.exposedNames(handles.map { ($0.server, $0.descriptor.name) }, reserved: reserved)
        return zip(handles, names).map {
            MCPTool(handle: $0, exposedName: $1, manager: manager, snapshots: snapshots, canSeeImages: canSeeImages)
        }
    }
}
