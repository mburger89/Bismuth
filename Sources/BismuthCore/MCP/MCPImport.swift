import Foundation

/// Other apps whose MCP server lists Bismuth can read. Reading only; the files are never written.
public enum MCPImportSource: String, CaseIterable, Sendable {
    case claudeCode, claudeDesktop, cursor, lmStudio

    public func path(home: URL) -> URL {
        switch self {
        case .claudeCode: home.appendingPathComponent(".claude.json")
        case .claudeDesktop:
            home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
        case .cursor: home.appendingPathComponent(".cursor/mcp.json")
        case .lmStudio: home.appendingPathComponent(".lmstudio/mcp.json")
        }
    }
}

/// A server read from another app. `secrets` maps Keychain account to value; the caller writes them to the
/// `SecretStore` only when the user confirms.
public struct MCPImportedServer: Sendable, Equatable {
    public var config: MCPServerConfig
    public var secrets: [String: String]
    public var problem: String?

    public init(config: MCPServerConfig, secrets: [String: String] = [:], problem: String? = nil) {
        self.config = config
        self.secrets = secrets
        self.problem = problem
    }
}

public enum MCPImport {
    public static let sseProblem = "Uses the older SSE transport, which Bismuth doesn't support."
    public static let emptyProblem = "Has no command or address."

    private static let secretPattern = try? NSRegularExpression(
        pattern: "(key|token|secret|password|passwd|auth|credential|cookie|session)|(?:^|[_-])pat(?:[_-]|$)", options: .caseInsensitive)

    /// Whether an env key or header name suggests its value is a secret.
    public static func looksSecret(_ name: String) -> Bool {
        let range = NSRange(name.startIndex..., in: name)
        return secretPattern?.firstMatch(in: name, range: range) != nil
    }

    /// Servers of one source, with names made unique against `taken`.
    public static func load(_ source: MCPImportSource, home: URL, taken: Set<String>) throws -> [MCPImportedServer] {
        let data = try Data(contentsOf: source.path(home: home))
        return try build(try entries(in: data, requireKey: true), taken: taken)
    }

    /// Accepts `{"mcpServers": {...}}` or a bare `{name: entry}` map.
    public static func parse(_ data: Data, taken: Set<String>) throws -> [MCPImportedServer] {
        try build(try entries(in: data, requireKey: false), taken: taken)
    }

    private static func entries(in data: Data, requireKey: Bool) throws -> [(String, [String: Any])] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }
        let map: [String: Any]
        if let servers = root["mcpServers"] as? [String: Any] {
            map = servers
        } else if requireKey || root["mcpServers"] != nil {
            throw CocoaError(.coderReadCorrupt)
        } else {
            map = root
        }
        let result = map.compactMap { name, value in (value as? [String: Any]).map { (name, $0) } }
        guard result.count == map.count else { throw CocoaError(.coderReadCorrupt) }
        return result.sorted { $0.0 < $1.0 }
    }

    private static func build(_ entries: [(String, [String: Any])], taken: Set<String>) throws -> [MCPImportedServer] {
        var taken = taken
        var result: [MCPImportedServer] = []
        for (rawName, entry) in entries {
            let name = MCPServerConfig.normalizedName(rawName, taken: taken)
            taken.insert(name)
            result.append(server(named: name, entry: entry))
        }
        return result
    }

    private static func server(named name: String, entry: [String: Any]) -> MCPImportedServer {
        let id = UUID()
        let type = (entry["type"] as? String)?.lowercased()
        let command = entry["command"] as? String
        let url = entry["url"] as? String
        var secrets: [String: String] = [:]
        var enabled = true
        var problem: String?
        let transport: MCPTransport

        switch type {
        case "sse":
            enabled = false
            problem = sseProblem
            transport = .http(MCPHTTP(url: url ?? "", headers: values(entry["headers"], id, "header", &secrets)))
        case "http", "streamable-http":
            transport = .http(MCPHTTP(url: url ?? "", headers: values(entry["headers"], id, "header", &secrets)))
            if url == nil { enabled = false; problem = emptyProblem }
        default:
            if type == nil || type == "stdio", let command {
                let args = (entry["args"] as? [Any])?.map { stringValue($0) } ?? []
                transport = .stdio(MCPStdio(command: command, arguments: args,
                                            environment: values(entry["env"], id, "env", &secrets),
                                            workingDirectory: entry["cwd"] as? String))
            } else if type == nil, let url {
                transport = .http(MCPHTTP(url: url, headers: values(entry["headers"], id, "header", &secrets)))
            } else {
                enabled = false
                problem = emptyProblem
                transport = .stdio(MCPStdio(command: ""))
            }
        }
        let config = MCPServerConfig(id: id, name: name, transport: transport, enabled: enabled)
        return MCPImportedServer(config: config, secrets: secrets, problem: problem)
    }

    /// An own copy of a (resolved) config: plain values whose key `looksSecret`, or a header `Authorization`, move to
    /// secrets under fresh accounts for `config.id`. The caller writes the secrets to the store.
    /// `secretEnv` and `secretHeaders` name values that must be secrets whatever their key (they came from the shell).
    public static func ownCopy(of config: MCPServerConfig, secretEnv: Set<String> = [],
                               secretHeaders: Set<String> = []) -> MCPImportedServer {
        var copy = config
        var secrets: [String: String] = [:]
        func split(_ values: [String: MCPValue], kind: String, forced: Set<String>) -> [String: MCPValue] {
            var out = values
            for (key, value) in values {
                guard case .plain(let text) = value, !text.isEmpty,
                      forced.contains(key) || looksSecret(key) || (kind == "header" && key.lowercased() == "authorization")
                else { continue }
                let account = MCPSecrets.account(server: config.id, kind: kind, key: key)
                secrets[account] = text
                out[key] = .secret(account: account)
            }
            return out
        }
        switch config.transport {
        case .stdio(var stdio):
            stdio.environment = split(stdio.environment, kind: "env", forced: secretEnv)
            copy.transport = .stdio(stdio)
        case .http(var http):
            http.headers = split(http.headers, kind: "header", forced: secretHeaders)
            copy.transport = .http(http)
        }
        return MCPImportedServer(config: copy, secrets: secrets)
    }

    private static func values(_ raw: Any?, _ id: UUID, _ kind: String,
                               _ secrets: inout [String: String]) -> [String: MCPValue] {
        guard let dict = raw as? [String: Any] else { return [:] }
        var out: [String: MCPValue] = [:]
        for (key, value) in dict {
            let text = stringValue(value)
            let isSecret = !text.isEmpty
                && (looksSecret(key) || (kind == "header" && key.lowercased() == "authorization"))
            if isSecret {
                let account = MCPSecrets.account(server: id, kind: kind, key: key)
                secrets[account] = text
                out[key] = .secret(account: account)
            } else {
                out[key] = .plain(text)
            }
        }
        return out
    }

    private static func stringValue(_ value: Any) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
        }
        return ""
    }
}
