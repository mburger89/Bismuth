import Foundation

/// What a tool block keeps of an MCP tool's origin, stored when the call is made. Names can change later, so history
/// reads this and not the registry.
public struct ToolOrigin: Codable, Sendable, Equatable {
    public var server: String
    public var tool: String
    public var outsideContent: Bool
    public var unsandboxed: Bool

    public init(server: String, tool: String, outsideContent: Bool, unsandboxed: Bool) {
        self.server = server
        self.tool = tool
        self.outsideContent = outsideContent
        self.unsandboxed = unsandboxed
    }
}

/// One tool call the model made.
public struct ToolCall: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var arguments: [String: JSONValue]

    public init(id: String, name: String, arguments: [String: JSONValue]) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}
