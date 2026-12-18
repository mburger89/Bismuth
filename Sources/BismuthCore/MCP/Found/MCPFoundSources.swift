import Foundation

/// Per-app readers: one parsed config document in, candidates out. Values are `.plain`; references stay as written
/// except Codex's name-only fields, which become `${NAME}` here.
enum MCPFoundSources {
    // MARK: Shared helpers

    static func scalar(_ value: Any?) -> String? {
        switch value {
        case let s as String: return s
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            return n.stringValue
        default: return nil
        }
    }

    static func strings(_ value: Any?) -> [String] { (value as? [Any])?.compactMap(scalar) ?? [] }

    static func plainMap(_ value: Any?) -> [String: MCPValue] {
        var out: [String: MCPValue] = [:]
        for (k, v) in (value as? [String: Any]) ?? [:] { if let s = scalar(v) { out[k] = .plain(s) } }
        return out
    }

    static func nonEmpty(_ value: Any?) -> String? {
        guard let s = value as? String, !s.isEmpty else { return nil }
        return s
    }

    static func stdio(_ e: [String: Any], command: String? = nil, arguments: [String]? = nil,
                      env: [String: MCPValue]? = nil) -> MCPTransport? {
        guard let command = command ?? nonEmpty(e["command"]) else { return nil }
        return .stdio(MCPStdio(command: command, arguments: arguments ?? strings(e["args"]),
                               environment: env ?? plainMap(e["env"]), workingDirectory: nonEmpty(e["cwd"])))
    }

    static func http(_ url: String?, _ headers: Any?) -> MCPTransport? {
        guard let url, !url.isEmpty else { return nil }
        return .http(MCPHTTP(url: url, headers: plainMap(headers)))
    }

    /// Remote type spellings Bismuth can run.
    private static func isHTTPType(_ type: String?) -> Bool {
        guard let type else { return true }
        return ["http", "streamable-http", "streamablehttp"].contains(type.lowercased())
    }

    // MARK: Entry conversion

    /// nil means skip (disabled, unsupported transport, nothing to run or connect to).
    static func transport(app: MCPFoundApp, _ e: [String: Any]) -> MCPTransport? {
        if e["disabled"] as? Bool == true { return nil }
        let type = (e["type"] as? String)?.lowercased()
        switch app {
        case .claudeCode:
            if type == nil || type == "stdio" { return stdio(e) }
            if isHTTPType(type), e["headersHelper"] == nil { return http(e["url"] as? String, e["headers"]) }
            return nil
        case .claudeDesktop:
            return stdio(e)
        case .cursor, .lmStudio:
            if e["command"] != nil { return stdio(e) }
            return isHTTPType(type) ? http(e["url"] as? String, e["headers"]) : nil
        case .windsurf, .devin:
            if e["disabled"] as? Bool == true { return nil }
            if e["command"] != nil { return stdio(e) }
            let transport = (e["transport"] as? String)?.lowercased()
            guard isHTTPType(type), transport == nil || transport == "http" else { return nil }
            return http(nonEmpty(e["serverUrl"]) ?? nonEmpty(e["url"]), e["headers"])
        case .vsCode, .vsCodeInsiders:
            if type == nil || type == "stdio" { return stdio(e) }
            return type == "http" ? http(e["url"] as? String, e["headers"]) : nil
        case .codex:
            return codexTransport(e)
        case .openCode:
            if e["disabled"] as? Bool == true || e["enabled"] as? Bool == false { return nil }
            if type == "remote" { return http(e["url"] as? String, e["headers"]) }
            guard type == nil || type == "local" else { return nil }
            var parts = strings(e["command"])
            if parts.isEmpty, let single = nonEmpty(e["command"]) { parts = [single] + strings(e["args"]) }
            guard let first = parts.first else { return nil }
            return stdio(e, command: first, arguments: Array(parts.dropFirst()), env: plainMap(e["environment"]))
        case .gemini:
            if e["command"] != nil { return stdio(e) }
            return http(e["httpUrl"] as? String, e["headers"])
        case .zed:
            if e["enabled"] as? Bool == false || (e["source"] as? String) == "extension" { return nil }
            if let object = e["command"] as? [String: Any] {
                guard let path = nonEmpty(object["path"]) else { return nil }
                return stdio(e, command: path, arguments: strings(object["args"]), env: plainMap(object["env"]))
            }
            if e["command"] != nil { return stdio(e) }
            return http(e["url"] as? String, e["headers"])
        }
    }

    static func codexTransport(_ e: [String: Any]) -> MCPTransport? {
        if e["enabled"] as? Bool == false { return nil }
        if e["command"] != nil {
            var env = plainMap(e["env"])
            for name in strings(e["env_vars"]) where env[name] == nil { env[name] = .plain("${\(name)}") }
            return stdio(e, env: env)
        }
        guard let url = nonEmpty(e["url"]) else { return nil }
        var headers = plainMap(e["http_headers"])
        for (header, name) in (e["env_http_headers"] as? [String: Any]) ?? [:] {
            if let name = scalar(name) { headers[header] = .plain("${\(name)}") }
        }
        if let name = nonEmpty(e["bearer_token_env_var"]) { headers["Authorization"] = .plain("Bearer ${\(name)}") }
        return .http(MCPHTTP(url: url, headers: headers))
    }

    // MARK: Documents

    /// The servers table(s) of a document, as name and entry.
    static func entries(app: MCPFoundApp, root: [String: Any]) -> [(String, [String: Any])] {
        func table(_ any: Any?) -> [(String, [String: Any])] {
            ((any as? [String: Any]) ?? [:]).sorted { $0.key < $1.key }.compactMap { k, v in (v as? [String: Any]).map { (k, $0) } }
        }
        switch app {
        case .vsCode, .vsCodeInsiders: return table(root["servers"])
        case .codex: return table(root["mcp_servers"])
        case .zed: return table(root["context_servers"])
        case .openCode:
            guard let mcp = root["mcp"] as? [String: Any] else { return [] }
            var out = table(mcp["servers"])
            for (name, any) in mcp.sorted(by: { $0.key < $1.key }) where name != "servers" && name != "timeout" {
                if let entry = any as? [String: Any], entry["type"] != nil { out.append((name, entry)) }
            }
            return out
        default: return table(root["mcpServers"])
        }
    }

    /// Candidates for one document. `project` is set for a project scope, which also drops servers that run
    /// something from inside that folder.
    static func candidates(app: MCPFoundApp, root: [String: Any], file: String,
                           extraExcluded: Set<String> = []) -> [MCPFoundCandidate] {
        var excluded = extraExcluded
        var list = entries(app: app, root: root)
        if app == .gemini, let mcp = root["mcp"] as? [String: Any] {
            excluded.formUnion(strings(mcp["excluded"]))
            let allowed = Set(strings(mcp["allowed"]))
            if !allowed.isEmpty { list = list.filter { allowed.contains($0.0) } }
        }
        return candidates(app: app, entries: list, scope: .user, file: file, excluded: excluded)
    }

    /// `~/.gemini/mcp-server-enablement.json`: `{ "name": { "enabled": false } }` (a bare `false` is accepted too).
    static func geminiDisabled(_ root: [String: Any]?) -> Set<String> {
        var off: Set<String> = []
        for (name, value) in root ?? [:] {
            if value as? Bool == false { off.insert(name) }
            if let object = value as? [String: Any],
               object["enabled"] as? Bool == false || object["disabled"] as? Bool == true { off.insert(name) }
        }
        return off
    }

    static func candidates(app: MCPFoundApp, entries: [(String, [String: Any])], scope: MCPFoundScope, file: String,
                           excluded: Set<String> = []) -> [MCPFoundCandidate] {
        var out: [MCPFoundCandidate] = []
        for (name, entry) in entries where !excluded.contains(name) {
            guard let transport = transport(app: app, entry) else { continue }
            if case .stdio(let s) = transport {
                if MCPFoundRules.isAppBundleProgram(s.command) { continue }
                if MCPFoundRules.isKnownAppBound(command: s.command, arguments: s.arguments) { continue }
                if case .project(let project) = scope,
                   MCPFoundRules.isInsideProject(command: s.command, arguments: s.arguments,
                                                 workingDirectory: s.workingDirectory, project: project) { continue }
            }
            out.append(MCPFoundCandidate(key: MCPFoundKey(app: app, scope: scope, sourceName: name),
                                         transport: transport, file: file))
        }
        return out
    }
}
