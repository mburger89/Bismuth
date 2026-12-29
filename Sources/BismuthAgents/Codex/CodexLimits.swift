import Foundation

/// How `codex` is started for a chat: with the user's own sign-in, and with everything but the web switched off for this run
/// only. `scripts/check-agent-limits.py` checks these against the installed program.
public enum CodexLimits {
    static let featuresOff = [
        "apps", "browser_use", "browser_use_external", "browser_use_full_cdp_access", "code_mode", "code_mode_only",
        "computer_use", "goals", "hooks", "image_generation", "in_app_browser", "multi_agent", "plugins", "remote_plugin",
        "shell_snapshot", "shell_tool", "skill_mcp_dependency_install", "skill_search", "sleep_tool", "tool_suggest",
        "unified_exec", "unified_exec_tty", "view_image", "workspace_dependencies", "worktrees",
    ]

    /// Without these Codex can't be limited: the first two run commands, and hooks and plugins can start the user's own
    /// programs outside the sandbox, with no item to show for it.
    static let required: Set<String> = ["shell_tool", "unified_exec", "hooks", "plugins"]
    static let cannotLimit = "This version of Codex can't be limited to chatting, so it wasn't started."
    /// A plugin's MCP server isn't in the settings and can't be switched off by name, so plugins are off for the list.
    static let listSwitches = ["plugins", "remote_plugin"]

    /// `codex app-server` with the limits. `features` are the names `codex features list` knows: Codex exits on any other.
    /// `servers` are the user's MCP servers, which are switched off by name.
    public static func arguments(webSearch: Bool, servers: [String], features: Set<String>) -> [String] {
        // `code_mode_host` stays on: newer models search through a script tool, which without it fails.
        var all = ["app-server"] + disable(featuresOff.filter(features.contains))
            + (features.contains("code_mode_host") ? ["--enable", "code_mode_host"] : []) + settings(webSearch: webSearch)
        // `-c` splits its key at every "." and takes quotes literally, so a name that is not a bare TOML key only works
        // inside an inline table. The table comes first: it would replace the switches before it.
        let odd = servers.filter { !isBare($0) }
        if !odd.isEmpty {
            all += ["-c", "mcp_servers={\(odd.map { "\(quoted($0))={enabled=false}" }.joined(separator: ","))}"]
        }
        return all + servers.filter(isBare).flatMap { ["-c", "mcp_servers.\($0).enabled=false"] }
    }

    /// Each of them known, with a stage, and not only a name that is left of a removed feature.
    static func canLimit(_ stages: [String: String]) -> Bool {
        required.allSatisfy { !["", "removed"].contains(stages[$0] ?? "") }
    }

    /// The command that names the user's MCP servers. It starts none of them.
    static func listArguments(webSearch: Bool, disabling: [String]) -> [String] {
        disable(disabling) + settings(webSearch: webSearch) + ["mcp", "list", "--json"]
    }

    /// Each line of `codex features list` is a name, a stage that can be several words, and whether it is on.
    static func featureStages(fromList output: Data) -> [String: String] {
        let lines = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline)
        return lines.reduce(into: [:]) { stages, line in
            let words = line.split(whereSeparator: \.isWhitespace)
            if let name = words.first { stages[String(name)] = words.dropFirst().dropLast().joined(separator: " ") }
        }
    }

    /// Only the names: the rest of the list can hold secrets.
    static func serverNames(fromList json: Data) throws -> [String] {
        struct Server: Decodable { var name: String }
        return try JSONDecoder().decode([Server].self, from: json).map(\.name)
    }

    private static func disable(_ features: [String]) -> [String] { features.flatMap { ["--disable", $0] } }

    private static func settings(webSearch: Bool) -> [String] {
        [
            "notify=[]", "project_doc_max_bytes=0", "skills.include_instructions=false", "skills.bundled.enabled=false",
            "web_search=\"\(webSearch ? "live" : "disabled")\"",
        ].flatMap { ["-c", $0] }
    }

    private static func isBare(_ name: String) -> Bool {
        !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// The name as a TOML basic string, whose escapes JSON's are among.
    private static func quoted(_ name: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(name)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }
}
