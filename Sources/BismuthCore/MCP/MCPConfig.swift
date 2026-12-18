import Foundation

/// A setting that is either literal text or a reference to a Keychain item. `.secret` holds only the account.
public enum MCPValue: Codable, Sendable, Equatable {
    case plain(String)
    case secret(account: String)

    private struct Reference: Codable { let secret: String }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            self = .plain(text)
        } else {
            self = .secret(account: try container.decode(Reference.self).secret)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .plain(let text): try container.encode(text)
        case .secret(let account): try container.encode(Reference(secret: account))
        }
    }
}

public struct MCPStdio: Codable, Sendable, Equatable {
    public var command: String
    public var arguments: [String]
    public var environment: [String: MCPValue]
    public var workingDirectory: String?

    public init(command: String, arguments: [String] = [], environment: [String: MCPValue] = [:],
                workingDirectory: String? = nil) {
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        arguments = try c.decodeIfPresent([String].self, forKey: .arguments) ?? []
        environment = try c.decodeIfPresent([String: MCPValue].self, forKey: .environment) ?? [:]
        workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory)
    }
}

public struct MCPHTTP: Codable, Sendable, Equatable {
    public var url: String
    public var headers: [String: MCPValue]

    public init(url: String, headers: [String: MCPValue] = [:]) {
        self.url = url
        self.headers = headers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        headers = try c.decodeIfPresent([String: MCPValue].self, forKey: .headers) ?? [:]
    }
}

/// Flat on disk: `{"type":"stdio","command":...}` or `{"type":"http","url":...}`.
public enum MCPTransport: Codable, Sendable, Equatable {
    case stdio(MCPStdio)
    case http(MCPHTTP)

    private enum CodingKeys: String, CodingKey { case type }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "stdio": self = .stdio(try MCPStdio(from: decoder))
        case "http": self = .http(try MCPHTTP(from: decoder))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown transport \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .stdio(let stdio):
            try c.encode("stdio", forKey: .type)
            try stdio.encode(to: encoder)
        case .http(let http):
            try c.encode("http", forKey: .type)
            try http.encode(to: encoder)
        }
    }
}

public struct MCPSandbox: Codable, Sendable, Equatable {
    public var network: Bool
    public var readable: [String]
    public var writable: [String]
    public var unsandboxed: Bool

    public init(network: Bool = true, readable: [String] = [], writable: [String] = [], unsandboxed: Bool = false) {
        self.network = network
        self.readable = readable
        self.writable = writable
        self.unsandboxed = unsandboxed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        network = try c.decodeIfPresent(Bool.self, forKey: .network) ?? true
        readable = try c.decodeIfPresent([String].self, forKey: .readable) ?? []
        writable = try c.decodeIfPresent([String].self, forKey: .writable) ?? []
        unsandboxed = try c.decodeIfPresent(Bool.self, forKey: .unsandboxed) ?? false
    }
}

public struct MCPServerConfig: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var transport: MCPTransport
    public var enabled: Bool
    public var outsideContent: Bool
    public var sandbox: MCPSandbox
    public var timeoutSeconds: Int
    public var note: String?
    public var disabledTools: Set<String>
    public var safeTools: Set<String>

    public init(id: UUID = UUID(), name: String, transport: MCPTransport, enabled: Bool = true,
                outsideContent: Bool = true, sandbox: MCPSandbox = MCPSandbox(), timeoutSeconds: Int = 120,
                note: String? = nil, disabledTools: Set<String> = [], safeTools: Set<String> = []) {
        self.id = id
        self.name = name
        self.transport = transport
        self.enabled = enabled
        self.outsideContent = outsideContent
        self.sandbox = sandbox
        self.timeoutSeconds = timeoutSeconds
        self.note = note
        self.disabledTools = disabledTools
        self.safeTools = safeTools
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let rawName = try c.decode(String.self, forKey: .name)
        name = Self.isValidName(rawName) ? rawName : Self.normalizedName(rawName, taken: [])
        transport = try c.decode(MCPTransport.self, forKey: .transport)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        outsideContent = try c.decodeIfPresent(Bool.self, forKey: .outsideContent) ?? true
        sandbox = try c.decodeIfPresent(MCPSandbox.self, forKey: .sandbox) ?? MCPSandbox()
        timeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? 120
        note = try c.decodeIfPresent(String.self, forKey: .note)
        disabledTools = try c.decodeIfPresent(Set<String>.self, forKey: .disabledTools) ?? []
        safeTools = try c.decodeIfPresent(Set<String>.self, forKey: .safeTools) ?? []
    }

    public static let maxNameLength = 24

    /// Non-empty, `[a-z0-9-]` only and within the length limit.
    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= maxNameLength
            && name.unicodeScalars.allSatisfy { ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "-" }
    }

    /// Lowercase `[a-z0-9-]`, at most 24 characters, unique among `taken` (`-2`, `-3`, ...).
    public static func normalizedName(_ raw: String, taken: Set<String>) -> String {
        var base = ""
        for scalar in raw.lowercased().unicodeScalars {
            let isAllowed = (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9")
            if isAllowed {
                base.unicodeScalars.append(scalar)
            } else if !base.isEmpty, !base.hasSuffix("-") {
                base.append("-")
            }
        }
        func trimmed(_ text: String, to limit: Int) -> String {
            var cut = String(text.prefix(limit))
            while cut.hasSuffix("-") { cut.removeLast() }
            return cut
        }
        base = trimmed(base, to: maxNameLength)
        if base.isEmpty { base = "server" }
        guard taken.contains(base) else { return base }
        var number = 2
        while true {
            let suffix = "-\(number)"
            let candidate = trimmed(base, to: maxNameLength - suffix.count) + suffix
            if !taken.contains(candidate) { return candidate }
            number += 1
        }
    }

    /// Environment with secrets looked up; a missing secret resolves to an empty string.
    public func resolvedEnvironment(_ secrets: SecretStore) -> [String: String] {
        guard case .stdio(let stdio) = transport else { return [:] }
        return stdio.environment.mapValues { Self.resolve($0, secrets) }
    }

    public func resolvedHeaders(_ secrets: SecretStore) -> [String: String] {
        guard case .http(let http) = transport else { return [:] }
        return http.headers.mapValues { Self.resolve($0, secrets) }
    }

    /// Names (env keys or header names) whose secret is not in the store, sorted.
    public func missingSecrets(_ secrets: SecretStore) -> [String] {
        let values: [String: MCPValue]
        switch transport {
        case .stdio(let stdio): values = stdio.environment
        case .http(let http): values = http.headers
        }
        return values.compactMap { key, value in
            if case .secret(let account) = value, secrets.value(for: account) == nil { return key }
            return nil
        }.sorted()
    }

    private static func resolve(_ value: MCPValue, _ secrets: SecretStore) -> String {
        switch value {
        case .plain(let text): text
        case .secret(let account): secrets.value(for: account) ?? ""
        }
    }

    /// Every Keychain account this server references.
    public var secretAccounts: [String] {
        let values: [MCPValue]
        switch transport {
        case .stdio(let stdio): values = Array(stdio.environment.values)
        case .http(let http): values = Array(http.headers.values)
        }
        return values.compactMap { if case .secret(let account) = $0 { account } else { nil } }
    }
}

public struct MCPSettings: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var alwaysLookUp: Bool
    public var servers: [MCPServerConfig]
    /// Server entries this version can't read, kept as they were and written back after `servers` on every save, so an
    /// entry from a newer version (or a typo) is never erased.
    public var unreadable: [JSONValue]
    /// Bismuth's own settings for servers found in other apps. Never holds a connection.
    public var found: [MCPFoundEntry]
    public var findInOtherApps: Bool
    /// Found entries this version can't read (a newer app or scope kind), kept as they were and written back after `found`.
    public var foundUnreadable: [JSONValue]

    private enum CodingKeys: String, CodingKey {
        case enabled, alwaysLookUp, servers, found, findInOtherApps
    }

    public init(enabled: Bool = true, alwaysLookUp: Bool = false, servers: [MCPServerConfig] = [],
                unreadable: [JSONValue] = [], found: [MCPFoundEntry] = [], findInOtherApps: Bool = true,
                foundUnreadable: [JSONValue] = []) {
        self.foundUnreadable = foundUnreadable
        self.found = found
        self.findInOtherApps = findInOtherApps
        self.enabled = enabled
        self.alwaysLookUp = alwaysLookUp
        self.servers = servers
        self.unreadable = unreadable
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        alwaysLookUp = try c.decodeIfPresent(Bool.self, forKey: .alwaysLookUp) ?? false
        var foundDecoded: [MCPFoundEntry] = []
        var foundRaw: [JSONValue] = []
        if c.contains(.found), try !c.decodeNil(forKey: .found) {
            var list = try c.nestedUnkeyedContainer(forKey: .found)
            while !list.isAtEnd {
                if let entry = try? list.decode(MCPFoundEntry.self) {
                    foundDecoded.append(entry)
                } else {
                    foundRaw.append(try list.decode(JSONValue.self))
                }
            }
        }
        found = foundDecoded
        foundUnreadable = foundRaw
        findInOtherApps = try c.decodeIfPresent(Bool.self, forKey: .findInOtherApps) ?? true
        var decoded: [MCPServerConfig] = []
        var unreadable: [JSONValue] = []
        if c.contains(.servers), try !c.decodeNil(forKey: .servers) {
            // One by one: an entry that doesn't decode is kept as raw JSON instead of failing the whole file.
            var list = try c.nestedUnkeyedContainer(forKey: .servers)
            while !list.isAtEnd {
                if let server = try? list.decode(MCPServerConfig.self) {
                    decoded.append(server)
                } else {
                    unreadable.append(try list.decode(JSONValue.self))
                }
            }
        }
        var taken = Set<String>()
        for index in decoded.indices {
            if taken.contains(decoded[index].name) {
                decoded[index].name = MCPServerConfig.normalizedName(decoded[index].name, taken: taken)
            }
            taken.insert(decoded[index].name)
        }
        servers = decoded
        self.unreadable = unreadable
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(alwaysLookUp, forKey: .alwaysLookUp)
        var foundList = c.nestedUnkeyedContainer(forKey: .found)
        for entry in found { try foundList.encode(entry) }
        for entry in foundUnreadable { try foundList.encode(entry) }
        try c.encode(findInOtherApps, forKey: .findInOtherApps)
        var list = c.nestedUnkeyedContainer(forKey: .servers)
        for server in servers { try list.encode(server) }
        for entry in unreadable { try list.encode(entry) }
    }

    /// Takes a server out of the list and returns it. Touches nothing else: its Keychain items and state folder go with
    /// `discardState`, outside any settings edit, so an edit that is replayed never repeats them.
    @discardableResult
    public mutating func removeServer(id: UUID) -> MCPServerConfig? {
        guard let index = servers.firstIndex(where: { $0.id == id }) else { return nil }
        return servers.remove(at: index)
    }

    /// Removes a removed server's Keychain items and its `<data>/MCP/<name>/` folder. The folder (npm or uv caches, maybe
    /// hundreds of MB) is renamed to `<data>/MCP/.trash-<uuid>` at once, which is cheap, and deleted in the background.
    /// Returns the trash folder; nil when there was no folder, the name isn't a safe one or the rename failed (the folder
    /// is then deleted in place, in the background). Failures are ignored.
    @discardableResult
    public static func discardState(of server: MCPServerConfig, secrets: SecretStore, dataDirectory: URL) -> URL? {
        for account in server.secretAccounts { try? secrets.remove(account) }
        let root = dataDirectory.appendingPathComponent("MCP", isDirectory: true)
        guard MCPServerConfig.isValidName(server.name) else { return nil }
        let folder = root.appendingPathComponent(server.name, isDirectory: true)
        guard folder.standardizedFileURL.deletingLastPathComponent().path == root.standardizedFileURL.path,
              FileManager.default.fileExists(atPath: folder.path) else { return nil }
        let trash = root.appendingPathComponent(".trash-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.moveItem(at: folder, to: trash)) != nil else {
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
            return nil
        }
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: trash) }
        return trash
    }
}
