import Foundation

public struct MCPServerInfo: Codable, Sendable, Equatable {
    public var name: String
    public var version: String?
    public var protocolVersion: String
    public var instructions: String?

    public init(name: String, version: String? = nil, protocolVersion: String, instructions: String? = nil) {
        self.name = name
        self.version = version
        self.protocolVersion = protocolVersion
        self.instructions = instructions
    }
}

public struct MCPToolDescriptor: Codable, Sendable, Equatable {
    public var name: String
    public var title: String?
    public var description: String
    public var inputSchema: JSONValue
    /// The server's own claim. Displayed, never trusted.
    public var readOnlyHint: Bool?

    public init(name: String, title: String? = nil, description: String, inputSchema: JSONValue, readOnlyHint: Bool? = nil) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.readOnlyHint = readOnlyHint
    }
}

public enum MCPContent: Sendable, Equatable {
    case text(String)
    case image(Data, mimeType: String)
    /// Any other content block (audio, resource, ...), as its JSON text.
    case other(String)
}

public struct MCPCallResult: Sendable, Equatable {
    public var content: [MCPContent]
    public var structured: JSONValue?
    public var isError: Bool

    public init(content: [MCPContent], structured: JSONValue? = nil, isError: Bool = false) {
        self.content = content
        self.structured = structured
        self.isError = isError
    }
}

public enum MCPError: Error, Equatable {
    case unsupportedVersion(String)
    case initializeTimedOut
    case timedOut
    case serverExited(code: Int32, stderrTail: String)
    case http(status: Int, body: String)
    case protocolError(String)
    /// The connection ended while the server may still be running (a broken stream, a closed channel).
    case connectionLost
}

extension MCPError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version): "The server speaks MCP \(version), which Bismuth doesn't support."
        case .initializeTimedOut: "The server didn't answer within 30 seconds of starting."
        case .timedOut: "The tool didn't answer in time."
        case .serverExited(let code, _): "The server stopped (exit code \(code))."
        case .http(let status, _): "The server answered with HTTP \(status)."
        case .protocolError(let message): message
        case .connectionLost: "The connection closed."
        }
    }
}
