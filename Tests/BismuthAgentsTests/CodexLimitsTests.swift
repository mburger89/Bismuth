import Foundation
import Testing
@testable import BismuthAgents

struct CodexLimitsTests {
    static let off = ["apps", "browser_use", "browser_use_external", "browser_use_full_cdp_access", "code_mode",
                      "code_mode_only", "computer_use", "goals", "hooks", "image_generation", "in_app_browser", "multi_agent",
                      "plugins", "remote_plugin", "shell_snapshot", "shell_tool", "skill_mcp_dependency_install",
                      "skill_search", "sleep_tool", "tool_suggest", "unified_exec", "unified_exec_tty", "view_image",
                      "workspace_dependencies", "worktrees"]
    static let settings = ["notify=[]", "project_doc_max_bytes=0", "skills.include_instructions=false",
                           "skills.bundled.enabled=false"]

    static func flags(web: String) -> [String] {
        off.flatMap { ["--disable", $0] } + ["--enable", "code_mode_host"]
            + (settings + [#"web_search="\#(web)""#]).flatMap { ["-c", $0] }
    }

    static let all = Set(off + ["code_mode_host"])

    private func arguments(webSearch: Bool = true, servers: [String] = [], features: Set<String> = all) -> [String] {
        CodexLimits.arguments(webSearch: webSearch, servers: servers, features: features)
    }

    /// Codex exits on a feature name it doesn't know, so only the ones it lists are named.
    @Test func onlyKnownFeaturesAreNamed() {
        let known = Self.all.subtracting(["apps", "worktrees", "code_mode_host"]).union(["new_thing"])
        let flags = Self.off.filter { $0 != "apps" && $0 != "worktrees" }.flatMap { ["--disable", $0] }
        #expect(arguments(features: known)
            == ["app-server"] + flags + (Self.settings + [#"web_search="live""#]).flatMap { ["-c", $0] })
    }

    private static let needed = ["shell_tool", "unified_exec", "hooks", "plugins"]

    private func stages(_ names: [String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: names.map { ($0, "stable") })
    }

    /// Commands, hooks and plugins can all start the user's programs, the last two without an item to see.
    @Test func theSwitchesThatMustWork() {
        #expect(CodexLimits.canLimit(stages(Self.needed)))
        for name in Self.needed {
            #expect(!CodexLimits.canLimit(stages(Self.needed.filter { $0 != name })), "\(name)")
            var removed = stages(Self.needed)
            removed[name] = "removed"
            #expect(!CodexLimits.canLimit(removed), "\(name)")
        }
        for name in Self.needed {
            var unnamed = stages(Self.needed)
            unnamed[name] = ""
            #expect(!CodexLimits.canLimit(unnamed), "\(name)")
        }
        var other = stages(Self.needed)
        other["apps"] = "removed"
        #expect(CodexLimits.canLimit(other))
        #expect(!CodexLimits.canLimit([:]))
    }

    @Test func featuresHaveANameAndAStage() {
        let list = "apps                 stable             true\nshell_tool  under development  false\n\nx removed true\n"
        #expect(CodexLimits.featureStages(fromList: Data(list.utf8))
            == ["apps": "stable", "shell_tool": "under development", "x": "removed"])
        #expect(CodexLimits.featureStages(fromList: Data("Error: no such command\n".utf8))["shell_tool"] == nil)
    }

    @Test func argumentsAreExact() {
        #expect(arguments() == ["app-server"] + Self.flags(web: "live"))
        #expect(arguments(webSearch: false) == ["app-server"] + Self.flags(web: "disabled"))
        #expect(arguments(servers: ["docs", "my-db_2"])
            == ["app-server"] + Self.flags(web: "live")
                + ["-c", "mcp_servers.docs.enabled=false", "-c", "mcp_servers.my-db_2.enabled=false"])
        // The list carries no other feature name: an unknown one would end it.
        #expect(CodexLimits.listArguments(webSearch: true, disabling: ["plugins", "remote_plugin"])
            == ["--disable", "plugins", "--disable", "remote_plugin"]
                + (Self.settings + [#"web_search="live""#]).flatMap { ["-c", $0] } + ["mcp", "list", "--json"])
    }

    /// `-c` splits its key at every "." and takes quotes literally, so other names go into one inline table, which comes
    /// first: a later one would replace the single switches.
    @Test func oddServerNamesAreQuoted() {
        let names = ["plain", "a.b", "with space", #"q"uote"#, #"back\slash"#, "ünï", "x=y", "a/b"]
        #expect(arguments(servers: names) == ["app-server"] + Self.flags(web: "live") + [
            "-c", #"mcp_servers={"a.b"={enabled=false},"with space"={enabled=false},"q\"uote"={enabled=false},"#
                + #""back\\slash"={enabled=false},"ünï"={enabled=false},"x=y"={enabled=false},"a/b"={enabled=false}}"#,
            "-c", "mcp_servers.plain.enabled=false",
        ])
    }

    @Test func onlyTheNamesAreRead() throws {
        let list = #"[{"name":"a","enabled":true,"transport":{"env":{"KEY":"secret"}}},{"name":"b.c","enabled":false}]"#
        #expect(try CodexLimits.serverNames(fromList: Data(list.utf8)) == ["a", "b.c"])
        #expect(try CodexLimits.serverNames(fromList: Data("[]".utf8)) == [])
        for broken in ["", "nothing", "{}", #"[{"enabled":true}]"#, #"[{"name":3}]"#] {
            #expect(throws: (any Error).self) { try CodexLimits.serverNames(fromList: Data(broken.utf8)) }
        }
    }

    /// The check script starts Codex with the same limits.
    @Test func theCheckScriptHasTheSameLimits() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/check-agent-limits.py"), encoding: .utf8)
        let list = try #require(script.components(separatedBy: "CODEX_OFF = \"\"\"").last?.components(separatedBy: "\"\"\"").first)
        #expect(list.split(whereSeparator: \.isWhitespace).map(String.init) == Self.off)
        for setting in Self.settings + [#"web_search="live""#] {
            #expect(script.contains(setting), "\(setting)")
        }
        #expect(script.contains(#"SYSTEM_PROMPT = "\#(AgentText.systemPrompt)""#))
        #expect(script.contains(#"CODEX_REQUIRED = ["shell_tool", "unified_exec", "hooks", "plugins"]"#))
        // The items the script accepts are the guard's, and the one a helper agent shows as.
        let items = try #require(script.components(separatedBy: "CODEX_ITEMS = {").last?.components(separatedBy: "}").first)
        let names = items.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"\n")) }
        let codex = ToolGuard(kind: .codex)
        #expect(Set(names.filter(codex.allows)) == codex.allowed)
        #expect(names.filter { !codex.allows($0) } == ["subAgentActivity"])
    }
}
