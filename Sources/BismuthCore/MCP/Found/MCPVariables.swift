import Foundation

/// Why a found server can't be filled or shown as is. `message` is shown to the user.
public struct MCPFoundProblem: Error, Equatable, Sendable {
    public var message: String
    public init(message: String) { self.message = message }
}

/// Canonical references in found servers: `${NAME}` and `${NAME:-default}` with `NAME` = `[A-Za-z_][A-Za-z0-9_]*`.
/// Any other text containing `$` is literal.
public enum MCPVariables {
    /// App syntax → canonical. `${env:NAME}` (Cursor, VS Code, Windsurf, Devin), `{env:NAME}` (OpenCode) and Gemini's
    /// bare `$NAME` become `${NAME}`; `${userHome}` becomes `home.path`. A reference that can't be filled sets the
    /// problem (the first one stays): VS Code `${input:…}` "Needs a value <App> asks for when it starts", Cursor/VS Code
    /// `${workspaceFolder…}` and OpenCode `{file:…}` "Needs a value only <App> knows". `.secret` values are untouched.
    public static func canonicalize(_ candidate: MCPFoundCandidate, app: MCPFoundApp, home: URL) -> MCPFoundCandidate {
        var result = candidate
        var problem = candidate.problem
        func convert(_ text: String) -> String {
            var text = text.replacingOccurrences(of: "${userHome}", with: home.path)
            func note(_ message: String) { if problem == nil { problem = message } }
            switch app {
            case .cursor, .vsCode, .vsCodeInsiders, .windsurf, .devin:
                text = rewrite(text, #"\$\{env:([A-Za-z_][A-Za-z0-9_]*)\}"#, "${$1}")
                if app != .windsurf, app != .devin {
                    text = text.replacingOccurrences(of: "${pathSeparator}", with: "/").replacingOccurrences(of: "${/}", with: "/")
                    for unknown in ["${workspaceFolder", "${cwd}", "${execPath}", "${fileWorkspaceFolder", "${config:", "${command:"]
                    where text.contains(unknown) {
                        note("Needs a value only \(app.displayName) knows")
                    }
                }
                if app == .vsCode || app == .vsCodeInsiders, text.contains("${input:") {
                    note("Needs a value \(app.displayName) asks for when it starts")
                }
            case .openCode:
                text = rewrite(text, #"\{env:([A-Za-z_][A-Za-z0-9_]*)\}"#, "${$1}")
                if text.contains("{file:") { note("Needs a value only OpenCode knows") }
            case .gemini:
                text = rewrite(text, #"\$([A-Za-z_][A-Za-z0-9_]*)"#, "${$1}")
            default: break
            }
            return text
        }
        func convert(_ values: [String: MCPValue]) -> [String: MCPValue] {
            values.mapValues { if case .plain(let text) = $0 { return .plain(convert(text)) } else { return $0 } }
        }
        switch candidate.transport {
        case .stdio(var stdio):
            stdio.command = convert(stdio.command)
            stdio.arguments = stdio.arguments.map(convert)
            stdio.environment = convert(stdio.environment)
            stdio.workingDirectory = stdio.workingDirectory.map(convert)
            result.transport = .stdio(stdio)
        case .http(var http):
            http.url = convert(http.url)
            http.headers = convert(http.headers)
            result.transport = .http(http)
        }
        result.problem = problem
        return result
    }

    private static func rewrite(_ text: String, _ pattern: String, _ template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    /// The names of every reference in the plain values of `transport`. `.secret` values are skipped.
    public static func names(in transport: MCPTransport) -> Set<String> {
        var found = Set<String>()
        for text in plainTexts(of: transport) {
            _ = scan(text) { name, _ in found.insert(name); return "" }
        }
        return found
    }

    /// Fills canonical references. An unset name without default → `.failure("Needs \(name) set in your shell")`.
    public static func expand(_ transport: MCPTransport, environment: [String: String]) -> Result<MCPTransport, MCPFoundProblem> {
        var problem: MCPFoundProblem?
        func fill(_ text: String) -> String {
            scan(text) { name, fallback in
                if let value = environment[name], !(value.isEmpty && fallback != nil) { return value }
                if let fallback { return fallback }
                if problem == nil { problem = MCPFoundProblem(message: "Needs \(name) set in your shell") }
                return ""
            }
        }
        func fill(_ values: [String: MCPValue]) -> [String: MCPValue] {
            values.mapValues { if case .plain(let text) = $0 { return .plain(fill(text)) } else { return $0 } }
        }
        let result: MCPTransport
        switch transport {
        case .stdio(var stdio):
            stdio.command = fill(stdio.command)
            stdio.arguments = stdio.arguments.map(fill)
            stdio.environment = fill(stdio.environment)
            stdio.workingDirectory = stdio.workingDirectory.map(fill)
            result = .stdio(stdio)
        case .http(var http):
            http.url = fill(http.url)
            http.headers = fill(http.headers)
            result = .http(http)
        }
        if let problem { return .failure(problem) }
        return .success(result)
    }

    /// What `fillForCopy` made.
    public struct CopyFill: Sendable, Equatable {
        public var transport: MCPTransport
        /// Env keys and header names whose value had a reference filled from the shell: they must become secrets.
        public var secretEnvKeys: Set<String> = []
        public var secretHeaderKeys: Set<String> = []
        /// A reference in the command, arguments, working directory or URL was left as text because its name looks secret.
        public var keptSecretReferences = false
    }

    /// Fills the references of a found server for an own copy, one reference at a time: the shell's value if set, else
    /// the reference's default, else the original reference text (default part included). In the arguments, command,
    /// working directory and URL (plain strings that can't hold secrets) a reference whose NAME looks secret is not
    /// filled. A value (env or header) that got something from the shell is reported so it can be stored as a secret.
    public static func fillForCopy(_ transport: MCPTransport, shell: [String: String]) -> CopyFill {
        var result = CopyFill(transport: transport)
        func fill(_ text: String, secretContext: Bool, fromShell: inout Bool) -> String {
            scan(text) { name, fallback in
                let original = fallback.map { "${\(name):-\($0)}" } ?? "${\(name)}"
                if !secretContext, MCPImport.looksSecret(name) {
                    result.keptSecretReferences = true
                    return original
                }
                if let value = shell[name], !(value.isEmpty && fallback != nil) {
                    fromShell = true
                    return value
                }
                return fallback ?? original
            }
        }
        func plain(_ text: String) -> String {
            var ignored = false
            return fill(text, secretContext: false, fromShell: &ignored)
        }
        func values(_ values: [String: MCPValue], into keys: inout Set<String>) -> [String: MCPValue] {
            var out = values
            for (key, value) in values {
                guard case .plain(let text) = value else { continue }
                var fromShell = false
                out[key] = .plain(fill(text, secretContext: true, fromShell: &fromShell))
                if fromShell { keys.insert(key) }
            }
            return out
        }
        switch transport {
        case .stdio(var stdio):
            stdio.command = plain(stdio.command)
            stdio.arguments = stdio.arguments.map(plain)
            stdio.workingDirectory = stdio.workingDirectory.map(plain)
            var keys = Set<String>()
            stdio.environment = values(stdio.environment, into: &keys)
            result.secretEnvKeys = keys
            result.transport = .stdio(stdio)
        case .http(var http):
            http.url = plain(http.url)
            var keys = Set<String>()
            http.headers = values(http.headers, into: &keys)
            result.secretHeaderKeys = keys
            result.transport = .http(http)
        }
        return result
    }

    private static func plainTexts(of transport: MCPTransport) -> [String] {
        func plain(_ values: [String: MCPValue]) -> [String] {
            values.values.compactMap { if case .plain(let text) = $0 { return text } else { return nil } }
        }
        switch transport {
        case .stdio(let stdio):
            return [stdio.command] + stdio.arguments + plain(stdio.environment) + (stdio.workingDirectory.map { [$0] } ?? [])
        case .http(let http):
            return [http.url] + plain(http.headers)
        }
    }

    /// Replaces each `${NAME}` / `${NAME:-default}` with `replace(name, default)`; everything else is copied.
    private static func scan(_ text: String, _ replace: (String, String?) -> String) -> String {
        guard text.contains("${") else { return text }
        let chars = Array(text)
        var out = ""
        var i = 0
        while i < chars.count {
            if chars[i] == "$", i + 1 < chars.count, chars[i + 1] == "{", let (name, fallback, end) = reference(chars, from: i + 2) {
                out += replace(name, fallback)
                i = end
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    /// Parses `NAME}` or `NAME:-default}` starting after `${`. Returns the index after the closing brace.
    private static func reference(_ chars: [Character], from start: Int) -> (String, String?, Int)? {
        var i = start
        guard i < chars.count, isStart(chars[i]) else { return nil }
        while i < chars.count, isStart(chars[i]) || chars[i].isASCII && chars[i].isNumber { i += 1 }
        let name = String(chars[start ..< i])
        guard i < chars.count else { return nil }
        if chars[i] == "}" { return (name, nil, i + 1) }
        guard chars[i] == ":", i + 1 < chars.count, chars[i + 1] == "-" else { return nil }
        let bodyStart = i + 2
        guard let close = chars[bodyStart...].firstIndex(of: "}") else { return nil }
        return (name, String(chars[bodyStart ..< close]), close + 1)
    }

    private static func isStart(_ c: Character) -> Bool { c == "_" || (c.isASCII && c.isLetter) }
}
