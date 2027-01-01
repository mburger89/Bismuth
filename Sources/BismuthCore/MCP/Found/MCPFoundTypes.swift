import Foundation

/// An app Bismuth can find MCP servers in. Declaration order is the order a shared server picks the one it follows.
public enum MCPFoundApp: String, Codable, CaseIterable, Sendable {
    case claudeCode, claudeDesktop, cursor, lmStudio, vsCode, vsCodeInsiders, codex, openCode, windsurf, devin, gemini, zed

    public var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .claudeDesktop: "Claude Desktop"
        case .cursor: "Cursor"
        case .lmStudio: "LM Studio"
        case .vsCode: "VS Code"
        case .vsCodeInsiders: "VS Code Insiders"
        case .codex: "Codex"
        case .openCode: "OpenCode"
        case .windsurf: "Windsurf"
        case .devin: "Devin"
        case .gemini: "Gemini CLI"
        case .zed: "Zed"
        }
    }
}

/// Where in an app a server is set up: for the whole user, or for one project folder (absolute path).
/// Encodes as `{"user":{}}` or `{"project":"/path"}`.
public enum MCPFoundScope: Codable, Hashable, Sendable {
    case user
    case project(String)

    private enum CodingKeys: String, CodingKey { case user, project }
    private struct Empty: Codable {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let path = try c.decodeIfPresent(String.self, forKey: .project) {
            self = .project(path)
        } else if c.contains(.user) {
            self = .user
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unknown found scope"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .user: try c.encode(Empty(), forKey: .user)
        case .project(let path): try c.encode(path, forKey: .project)
        }
    }
}

public struct MCPFoundKey: Codable, Hashable, Sendable {
    public var app: MCPFoundApp
    public var scope: MCPFoundScope
    public var sourceName: String

    public init(app: MCPFoundApp, scope: MCPFoundScope, sourceName: String) {
        self.app = app
        self.scope = scope
        self.sourceName = sourceName
    }
}

/// As read. Values are `.plain`, holding canonical references (`${NAME}`, `${NAME:-default}`) unexpanded.
public struct MCPFoundCandidate: Sendable, Equatable {
    public var key: MCPFoundKey
    public var transport: MCPTransport
    public var file: String
    public var problem: String?

    public init(key: MCPFoundKey, transport: MCPTransport, file: String, problem: String? = nil) {
        self.key = key
        self.transport = transport
        self.file = file
        self.problem = problem
    }
}

/// Bismuth's own record of a found server; never holds a command, URL, argument or value.
public struct MCPFoundEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// The source it follows.
    public var key: MCPFoundKey
    /// Every source it was set up in at the last merge, followed first. Identity only, never a connection.
    public var sources: [MCPFoundKey]
    public var name: String
    public var enabled = false
    public var announced = false
    public var outsideContent = true
    public var sandbox = MCPSandbox()
    public var timeoutSeconds = 120
    public var disabledTools: Set<String> = []
    public var safeTools: Set<String> = []
    /// The own server made from this one with "Make a copy". The found server stays hidden while that server exists.
    public var copiedTo: UUID?
    /// Digest of the setup that was switched on; nil for entries from earlier versions until the next reading.
    public var approvedDigest: String?
    /// Switched off because the setup changed; cleared by switching it on.
    public var setupChanged = false

    public mutating func setEnabled(_ on: Bool, shown: MCPTransport?) {
        enabled = on
        guard on else { return }
        setupChanged = false
        // Without a reading yet there is nothing shown: what was approved before still counts.
        if let shown { approvedDigest = MCPFoundMerge.digest(id: id, shown) }
    }

    public init(id: UUID = UUID(), key: MCPFoundKey, name: String) {
        self.id = id
        self.key = key
        self.sources = [key]
        self.name = name
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        key = try c.decode(MCPFoundKey.self, forKey: .key)
        sources = try c.decodeIfPresent([MCPFoundKey].self, forKey: .sources) ?? [key]
        name = try c.decode(String.self, forKey: .name)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        announced = try c.decodeIfPresent(Bool.self, forKey: .announced) ?? false
        outsideContent = try c.decodeIfPresent(Bool.self, forKey: .outsideContent) ?? true
        sandbox = try c.decodeIfPresent(MCPSandbox.self, forKey: .sandbox) ?? MCPSandbox()
        timeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? 120
        disabledTools = try c.decodeIfPresent(Set<String>.self, forKey: .disabledTools) ?? []
        safeTools = try c.decodeIfPresent(Set<String>.self, forKey: .safeTools) ?? []
        copiedTo = try c.decodeIfPresent(UUID.self, forKey: .copiedTo)
        approvedDigest = try c.decodeIfPresent(String.self, forKey: .approvedDigest)
        setupChanged = try c.decodeIfPresent(Bool.self, forKey: .setupChanged) ?? false
    }
}

public struct MCPFoundServer: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    /// The source it follows.
    public var key: MCPFoundKey
    /// Every app it is set up in, followed first.
    public var sources: [MCPFoundKey]
    public var transport: MCPTransport
    public var problem: String?

    public init(id: UUID, name: String, key: MCPFoundKey, sources: [MCPFoundKey], transport: MCPTransport,
                problem: String? = nil) {
        self.id = id
        self.name = name
        self.key = key
        self.sources = sources
        self.transport = transport
        self.problem = problem
    }
}
