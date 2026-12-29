@testable import BismuthCore
import Foundation
import Testing

@Suite struct MCPDiscoveryTests {
    private final class Home {
        let url: URL
        init() throws {
            url = FileManager.default.temporaryDirectory.appendingPathComponent("found-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: url) }
        var path: String { url.path }
        /// The physical path (`realpath`: /private/var, not /var), which is what the watcher gets.
        var real: String {
            guard let r = realpath(url.path, nil) else { return url.path }
            defer { free(r) }
            return String(cString: r)
        }
        func write(_ relative: String, _ text: String) throws {
            let file = url.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        func read() -> MCPDiscoveryReading { MCPDiscovery.read(home: url, previous: nil) }
    }

    private func find(_ r: MCPDiscoveryReading, _ app: MCPFoundApp, _ name: String) -> MCPFoundCandidate? {
        r.candidates.first { $0.key.app == app && $0.key.sourceName == name }
    }
    private func stdio(_ c: MCPFoundCandidate?) -> MCPStdio? {
        if case .stdio(let s) = c?.transport { return s }
        return nil
    }
    private func http(_ c: MCPFoundCandidate?) -> MCPHTTP? {
        if case .http(let h) = c?.transport { return h }
        return nil
    }

    @Test func claudeUserAndProjectServers() throws {
        let h = try Home()
        let p = h.path + "/p"
        try h.write(".claude.json", """
        {"mcpServers":{"memory2":{"command":"npx","args":["-y","pkg"],"env":{"K":"${K}"}}},
         "projects":{"\(p)":{"mcpServers":{"sketch":{"type":"http","url":"http://localhost:8080/mcp"}}}}}
        """)
        let r = h.read()
        let user = find(r, .claudeCode, "memory2")
        #expect(user?.key.scope == .user)
        #expect(stdio(user)?.command == "npx")
        #expect(stdio(user)?.environment["K"] == .plain("${K}"))
        let sketch = find(r, .claudeCode, "sketch")
        #expect(sketch?.key.scope == .project(p))
        #expect(http(sketch)?.url == "http://localhost:8080/mcp")
        #expect(sketch?.file == h.path + "/.claude.json")
    }

    @Test func claudeUrlWithoutTypeIsError() throws {
        let h = try Home()
        try h.write(".claude.json", #"{"mcpServers":{"a":{"url":"https://x.example/mcp"},"b":{"type":"streamable-http","url":"https://y.example/mcp"}}}"#)
        let r = h.read()
        #expect(find(r, .claudeCode, "a") == nil)
        #expect(http(find(r, .claudeCode, "b")) != nil)
    }

    @Test func projectServerRunningFromProjectIsSkipped() throws {
        let h = try Home()
        let p = h.path + "/p"
        try h.write(".claude.json", """
        {"projects":{"\(p)":{"mcpServers":{
          "abs":{"command":"\(p)/bin/tool"},
          "rel":{"command":"node","args":["./server.js"]},
          "ok":{"command":"npx","args":["-y","pkg"]}}}}}
        """)
        let r = h.read()
        #expect(find(r, .claudeCode, "abs") == nil)
        #expect(find(r, .claudeCode, "rel") == nil)
        #expect(find(r, .claudeCode, "ok") != nil)
    }

    private func projectHome(settingsLocal: String? = nil, settings: String? = nil, claudeProject: String = "",
                             base: String = "p") throws -> (Home, MCPDiscoveryReading, String) {
        let h = try Home()
        let p = h.path + "/" + base
        try h.write(".claude.json", #"{"projects":{"\#(p)":{\#(claudeProject)}}}"#)
        try h.write(base + "/.mcp.json", #"{"mcpServers":{"x":{"command":"npx","args":["-y","pkg"]}}}"#)
        if let settingsLocal { try h.write(base + "/.claude/settings.local.json", settingsLocal) }
        if let settings { try h.write(base + "/.claude/settings.json", settings) }
        return (h, h.read(), p)
    }

    @Test func unapprovedProjectMcpJsonSkipped() throws {
        let (_, r, _) = try projectHome()
        #expect(find(r, .claudeCode, "x") == nil)
    }

    @Test func approvedInLocalSettingsFound() throws {
        let (_, r, p) = try projectHome(settingsLocal: #"{"enabledMcpjsonServers":["x"]}"#)
        let c = find(r, .claudeCode, "x")
        #expect(c?.key.scope == .project(p))
        #expect(c?.file == p + "/.mcp.json")
    }

    @Test func approvedInOlderProjectKeysFound() throws {
        let (_, r, _) = try projectHome(claudeProject: #""enabledMcpjsonServers":["x"]"#)
        #expect(find(r, .claudeCode, "x") != nil)
    }

    @Test func disabledListWinsOverApproval() throws {
        let (_, r, _) = try projectHome(settingsLocal: #"{"enableAllProjectMcpServers":true,"disabledMcpjsonServers":["x"]}"#)
        #expect(find(r, .claudeCode, "x") == nil)
    }

    @Test func committedApprovalIgnored() throws {
        let (_, r, _) = try projectHome(settings: #"{"enableAllProjectMcpServers":true,"enabledMcpjsonServers":["x"]}"#)
        #expect(find(r, .claudeCode, "x") == nil)
    }

    @Test func userSettingsApprovalCounts() throws {
        let h = try Home()
        let p = h.path + "/p"
        try h.write(".claude.json", #"{"projects":{"\#(p)":{}}}"#)
        try h.write(".claude/settings.json", #"{"enableAllProjectMcpServers":true}"#)
        try h.write("p/.mcp.json", #"{"mcpServers":{"x":{"command":"npx"}}}"#)
        #expect(find(h.read(), .claudeCode, "x") != nil)
    }

    @Test func protectedProjectFolderNotRead() throws {
        let (h, r, p) = try projectHome(settingsLocal: #"{"enableAllProjectMcpServers":true}"#, base: "Documents/p")
        #expect(find(r, .claudeCode, "x") == nil)
        #expect(!r.watched.contains { $0.path.hasPrefix(p) })
        _ = h
    }

    @Test func disabledEntriesSkipped() throws {
        let h = try Home()
        try h.write(".config/zed/settings.json", """
        {// c
         "context_servers":{"off":{"command":"a","enabled":false},"on":{"command":"b",},}}
        """)
        try h.write(".config/opencode/opencode.json", """
        {"mcp":{"servers":{"off":{"type":"local","command":["a"],"disabled":true},"on":{"type":"local","command":["b"]}},
                "legacy":{"type":"local","command":["c"],"enabled":false}}}
        """)
        try h.write(".gemini/settings.json", #"{"mcp":{"excluded":["off"]},"mcpServers":{"off":{"command":"a"},"on":{"command":"b"}}}"#)
        try h.write(".codeium/windsurf/mcp_config.json", #"{"mcpServers":{"off":{"command":"a","disabled":true},"on":{"command":"b"}}}"#)
        let r = h.read()
        for app in [MCPFoundApp.zed, .openCode, .gemini, .windsurf] {
            #expect(find(r, app, "off") == nil, "\(app)")
            #expect(find(r, app, "on") != nil, "\(app)")
        }
        #expect(find(r, .openCode, "legacy") == nil)
    }

    @Test func zedExtensionSkipped() throws {
        let h = try Home()
        try h.write(".config/zed/settings.json", #"{"context_servers":{"ext":{"source":"extension","enabled":true,"settings":{}}}}"#)
        #expect(h.read().candidates.isEmpty)
    }

    @Test func appBundleProgramSkipped() throws {
        let h = try Home()
        try h.write(".codex/config.toml", "[mcp_servers.repl]\ncommand = \"/Applications/X.app/Contents/Resources/bin/t\"\n")
        #expect(h.read().candidates.isEmpty)
    }

    @Test func claudeDbMemorySkipped() throws {
        let h = try Home()
        try h.write(".claude.json", #"{"mcpServers":{"memory":{"command":"node","args":["/opt/homebrew/lib/node_modules/claude-db/dist/mcp/server.js"]}}}"#)
        #expect(h.read().candidates.isEmpty)
    }

    @Test func sseAndWsSkipped() throws {
        let h = try Home()
        try h.write(".claude.json", #"{"mcpServers":{"a":{"type":"sse","url":"https://a.example"},"b":{"type":"ws","url":"wss://b.example"},"c":{"type":"sdk","name":"c"}}}"#)
        try h.write(".cursor/mcp.json", #"{"mcpServers":{"d":{"type":"sse","url":"https://d.example"},"e":{"url":"https://e.example/mcp"}}}"#)
        try h.write("Library/Application Support/Code/User/mcp.json", #"{"servers":{"f":{"type":"sse","url":"https://f.example"},"g":{"type":"http","url":"https://g.example/mcp"}}}"#)
        let r = h.read()
        #expect(r.candidates.map(\.key.sourceName).sorted() == ["e", "g"])
    }

    @Test func openCodeArrayCommand() throws {
        let h = try Home()
        try h.write(".config/opencode/opencode.jsonc", """
        {"mcp":{"servers":{"a":{"type":"local","command":["npx","-y","pkg"],"environment":{"T":"{env:T}"}},
                           "r":{"type":"remote","url":"https://r.example/mcp","headers":{"H":"v"}}}}}
        """)
        let r = h.read()
        #expect(stdio(find(r, .openCode, "a"))?.command == "npx")
        #expect(stdio(find(r, .openCode, "a"))?.arguments == ["-y", "pkg"])
        #expect(stdio(find(r, .openCode, "a"))?.environment["T"] == .plain("${T}"))
        #expect(http(find(r, .openCode, "r"))?.headers["H"] == .plain("v"))
    }

    @Test func zedBothCommandShapes() throws {
        let h = try Home()
        try h.write(".config/zed/settings.json", """
        {"context_servers":{
          "new":{"command":"npx","args":["-y","a"],"env":{"A":"1"}},
          "old":{"source":"custom","command":{"path":"node","args":["x.js"],"env":{"B":"2"}}},
          "remote":{"url":"https://z.example/mcp","headers":{"X":"y"}}}}
        """)
        let r = h.read()
        #expect(stdio(find(r, .zed, "new"))?.arguments == ["-y", "a"])
        #expect(stdio(find(r, .zed, "old"))?.command == "node")
        #expect(stdio(find(r, .zed, "old"))?.environment["B"] == .plain("2"))
        #expect(http(find(r, .zed, "remote"))?.url == "https://z.example/mcp")
    }

    @Test func geminiHttpUrlVsUrl() throws {
        let h = try Home()
        try h.write(".gemini/settings.json", #"{"mcpServers":{"h":{"httpUrl":"https://h.example/mcp"},"s":{"url":"https://s.example/sse"}}}"#)
        let r = h.read()
        #expect(http(find(r, .gemini, "h"))?.url == "https://h.example/mcp")
        #expect(find(r, .gemini, "s") == nil)
    }

    @Test func vsCodeServersKey() throws {
        let h = try Home()
        try h.write("Library/Application Support/Code/User/mcp.json", """
        // c
        {"servers":{"a":{"type":"stdio","command":"npx","args":["${input:x}"]}},"inputs":[]}
        """)
        try h.write("Library/Application Support/Code - Insiders/User/mcp.json", #"{"servers":{"b":{"command":"npx"}}}"#)
        let r = h.read()
        #expect(find(r, .vsCode, "a") != nil)
        #expect(find(r, .vsCodeInsiders, "b") != nil)
    }

    @Test func codexToml() throws {
        let h = try Home()
        try h.write(".codex/config.toml", """
        [mcp_servers.local]
        command = "npx"
        args = ["-y", "pkg"]
        env_vars = ["TOKEN_A", "KEEP"]
        cwd = "/opt/w"
        [mcp_servers.local.env]
        KEEP = "literal"
        [mcp_servers.remote]
        url = "https://figma.example/mcp"
        bearer_token_env_var = "FIG_TOKEN"
        http_headers = { "X-Region" = "us" }
        env_http_headers = { "X-Key" = "KEY_NAME" }
        [mcp_servers.off]
        command = "x"
        enabled = false
        """)
        let r = h.read()
        let local = stdio(find(r, .codex, "local"))
        #expect(local?.arguments == ["-y", "pkg"])
        #expect(local?.workingDirectory == "/opt/w")
        #expect(local?.environment["TOKEN_A"] == .plain("${TOKEN_A}"))
        #expect(local?.environment["KEEP"] == .plain("literal"))
        let remote = http(find(r, .codex, "remote"))
        #expect(remote?.headers["Authorization"] == .plain("Bearer ${FIG_TOKEN}"))
        #expect(remote?.headers["X-Key"] == .plain("${KEY_NAME}"))
        #expect(remote?.headers["X-Region"] == .plain("us"))
        #expect(find(r, .codex, "off") == nil)
    }

    @Test func otherAppsRead() throws {
        let h = try Home()
        try h.write("Library/Application Support/Claude/claude_desktop_config.json", #"{"mcpServers":{"d":{"command":"npx"}}}"#)
        try h.write(".lmstudio/mcp.json", #"{"mcpServers":{"l":{"url":"https://l.example/mcp","headers":{"A":"b"}}}}"#)
        try h.write(".config/devin/mcp_config.json", #"{"mcpServers":{"v":{"url":"https://v.example/mcp","transport":"sse"},"w":{"command":"c"}}}"#)
        let r = h.read()
        #expect(find(r, .claudeDesktop, "d") != nil)
        #expect(http(find(r, .lmStudio, "l"))?.headers["A"] == .plain("b"))
        #expect(find(r, .devin, "v") == nil)
        #expect(find(r, .devin, "w") != nil)
    }

    @Test func unreadableFileKeepsLastGoodReading() throws {
        let h = try Home()
        try h.write(".cursor/mcp.json", #"{"mcpServers":{"a":{"command":"npx"}}}"#)
        try h.write(".gemini/settings.json", #"{"mcpServers":{"g":{"command":"npx"}}}"#)
        let first = h.read()
        #expect(first.candidates.count == 2)
        try h.write(".cursor/mcp.json", "{ not json")
        let second = MCPDiscovery.read(home: h.url, previous: first)
        #expect(second.unreadable == [h.path + "/.cursor/mcp.json"])
        #expect(Set(second.candidates.map(\.key.sourceName)) == ["a", "g"])
        #expect(second.candidates.first { $0.key.sourceName == "a" } == first.candidates.first { $0.key.sourceName == "a" })
        let third = h.read()
        #expect(third.candidates.map(\.key.sourceName) == ["g"])
    }

    @Test func missingFilesAreFine() throws {
        let h = try Home()
        let r = h.read()
        #expect(r.candidates.isEmpty)
        #expect(r.unreadable.isEmpty)
        #expect(r.watched.map(\.path) == [h.real])   // the home folder (for .claude.json); missing folders are not watched
    }

    @Test func largeClaudeFileReadsQuickly() throws {
        let h = try Home()
        let filler = String(repeating: "x", count: 8_000)
        var projects: [String] = []
        for i in 0..<500 {
            projects.append(#""\#(h.path)/proj\#(i)":{"history":"\#(filler)","mcpServers":{"s\#(i)":{"type":"http","url":"http://localhost:\#(3000 + i)/mcp"}}}"#)
        }
        try h.write(".claude.json", #"{"mcpServers":{"u":{"command":"npx"}},"projects":{\#(projects.joined(separator: ","))}}"#)
        let size = try FileManager.default.attributesOfItem(atPath: h.path + "/.claude.json")[.size] as? Int ?? 0
        #expect(size > 4_000_000)
        // This thread's CPU time: other work on the Mac does not add to it.
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let r = h.read()
        let seconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        print("largeClaudeFileReadsQuickly \(seconds) s of CPU")
        #expect(seconds < 1)
        #expect(r.candidates.count == 501)
    }

    // MARK: Fix round 1

    @Test func brokenApprovalFileDoesNotDuplicateCarriedServers() throws {
        let h = try Home()
        let p = h.path + "/p"
        try h.write(".claude.json", #"{"projects":{"\#(p)":{}}}"#)
        try h.write("p/.mcp.json", #"{"mcpServers":{"x":{"command":"npx"}}}"#)
        try h.write("p/.claude/settings.local.json", #"{"enabledMcpjsonServers":["x"]}"#)
        try h.write(".claude/settings.json", #"{"enableAllProjectMcpServers":true}"#)
        let first = h.read()
        #expect(first.candidates.count == 1)
        try h.write(".claude/settings.json", "{ broken")
        let second = MCPDiscovery.read(home: h.url, previous: first)
        #expect(second.candidates.filter { $0.key.sourceName == "x" }.count == 1)
        try h.write(".claude/settings.json", #"{"enableAllProjectMcpServers":true}"#)
        try h.write("p/.claude/settings.local.json", "{ broken")
        let third = MCPDiscovery.read(home: h.url, previous: first)
        #expect(third.candidates.filter { $0.key.sourceName == "x" }.count == 1)
    }

    @Test func brokenClaudeJsonCarriesProjectMcpJsonServers() throws {
        let h = try Home()
        let p = h.path + "/p"
        try h.write(".claude.json", #"{"mcpServers":{"u":{"command":"npx"}},"projects":{"\#(p)":{}}}"#)
        try h.write("p/.mcp.json", #"{"mcpServers":{"x":{"command":"npx"}}}"#)
        try h.write("p/.claude/settings.local.json", #"{"enableAllProjectMcpServers":true}"#)
        let first = h.read()
        #expect(first.candidates.count == 2)
        try h.write(".claude.json", "{ broken")
        let second = MCPDiscovery.read(home: h.url, previous: first)
        #expect(Set(second.candidates.map(\.key.sourceName)) == ["u", "x"])
        #expect(second.candidates.count == 2)
    }

    @Test func symlinkedProjectFilesNotRead() throws {
        let h = try Home()
        let p = h.path + "/p"
        try h.write(".claude.json", #"{"projects":{"\#(p)":{}}}"#)
        try h.write("elsewhere/mcp.json", #"{"mcpServers":{"x":{"command":"npx"}}}"#)
        try h.write("elsewhere/local.json", #"{"enableAllProjectMcpServers":true}"#)
        try FileManager.default.createDirectory(atPath: p + "/.claude", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: p + "/.mcp.json", withDestinationPath: h.path + "/elsewhere/mcp.json")
        try FileManager.default.createSymbolicLink(atPath: p + "/.claude/settings.local.json",
                                                   withDestinationPath: h.path + "/elsewhere/local.json")
        try h.write(".claude/settings.json", #"{"enableAllProjectMcpServers":true}"#)
        let r = h.read()
        #expect(r.candidates.isEmpty)
        #expect(r.unreadable.isEmpty)
    }

    @Test func symlinkedClaudeFolderNotFollowed() throws {
        let h = try Home()
        let p = h.path + "/p"
        try h.write(".claude.json", #"{"projects":{"\#(p)":{}}}"#)
        try h.write("p/.mcp.json", #"{"mcpServers":{"x":{"command":"npx"}}}"#)
        try h.write("elsewhere/settings.local.json", #"{"enableAllProjectMcpServers":true}"#)
        try FileManager.default.createSymbolicLink(atPath: p + "/.claude", withDestinationPath: h.path + "/elsewhere")
        #expect(find(h.read(), .claudeCode, "x") == nil)
    }

    @Test func projectSymlinkIntoProtectedFolderNotRead() throws {
        let h = try Home()
        try h.write("Documents/real/.mcp.json", #"{"mcpServers":{"x":{"command":"npx"}}}"#)
        try h.write("Documents/real/.claude/settings.local.json", #"{"enableAllProjectMcpServers":true}"#)
        let p = h.path + "/link"
        try FileManager.default.createSymbolicLink(atPath: p, withDestinationPath: h.path + "/Documents/real")
        try h.write(".claude.json", #"{"projects":{"\#(p)":{}}}"#)
        let r = h.read()
        #expect(find(r, .claudeCode, "x") == nil)
        #expect(!r.watched.contains { $0.path.hasPrefix(p) })
    }

    @Test func fifoProjectFileDoesNotHang() throws {
        let h = try Home()
        let p = h.path + "/p"
        try h.write(".claude.json", #"{"projects":{"\#(p)":{}}}"#)
        #expect(mkfifo(p + "/.mcp.json", 0o600) == -1) // folder missing yet
        try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        #expect(mkfifo(p + "/.mcp.json", 0o600) == 0)
        let r = h.read()
        #expect(r.candidates.isEmpty)
    }

    @Test func oversizedFileSkipped() throws {
        let h = try Home()
        let filler = String(repeating: "x", count: 17 * 1024 * 1024)
        try h.write(".cursor/mcp.json", #"{"pad":"\#(filler)","mcpServers":{"a":{"command":"npx"}}}"#)
        let r = h.read()
        #expect(r.candidates.isEmpty)
        #expect(r.unreadable == [h.path + "/.cursor/mcp.json"])
    }

    @Test func geminiAllowedAndEnablementFile() throws {
        let h = try Home()
        try h.write(".gemini/settings.json", #"{"mcp":{"allowed":["a","b"]},"mcpServers":{"a":{"command":"x"},"b":{"command":"x"},"c":{"command":"x"}}}"#)
        try h.write(".gemini/mcp-server-enablement.json", #"{"b":{"enabled":false},"a":{"enabled":true}}"#)
        let r = h.read()
        #expect(r.candidates.map(\.key.sourceName) == ["a"])
        #expect(r.watched.contains { $0.path == h.real + "/.gemini" })
    }

    @Test func claudeProjectDisabledMcpServers() throws {
        let h = try Home()
        let p = h.path + "/p"
        try h.write(".claude.json", """
        {"mcpServers":{"user":{"command":"npx"}},
         "projects":{"\(p)":{"disabledMcpServers":["user","own","x"],
           "mcpServers":{"own":{"command":"npx"},"keep":{"command":"npx"}}}}}
        """)
        try h.write("p/.mcp.json", #"{"mcpServers":{"x":{"command":"npx"}}}"#)
        try h.write("p/.claude/settings.local.json", #"{"enableAllProjectMcpServers":true}"#)
        let r = h.read()
        #expect(Set(r.candidates.map(\.key.sourceName)) == ["user", "keep"])
    }

    @Test func genericDisabledFlag() throws {
        let h = try Home()
        let json = #"{"mcpServers":{"off":{"command":"a","disabled":true},"on":{"command":"b"}}}"#
        try h.write(".claude.json", json)
        try h.write("Library/Application Support/Claude/claude_desktop_config.json", json)
        try h.write(".cursor/mcp.json", json)
        try h.write(".lmstudio/mcp.json", json)
        try h.write(".gemini/settings.json", json)
        try h.write("Library/Application Support/Code/User/mcp.json", #"{"servers":{"off":{"command":"a","disabled":true},"on":{"command":"b"}}}"#)
        let r = h.read()
        #expect(r.candidates.count == 6)
        #expect(!r.candidates.contains { $0.key.sourceName == "off" })
    }

    // MARK: Fix round 2

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        func probe(_ path: String) -> FileProbe {
            lock.lock(); paths.append(path); lock.unlock()
            return FileProbe.real(path)
        }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return paths }
    }

    private func isProtected(_ path: String, _ home: String) -> Bool {
        [home + "/Documents", home + "/Desktop", home + "/Downloads", home + "/Library/Mobile Documents", "/Volumes"]
            .contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    @Test func protectedProjectsAreNeverProbed() throws {
        let h = try Home()
        let resolvedHome = h.url.resolvingSymlinksInPath().path
        let fm = FileManager.default
        try h.write("Documents/real/.mcp.json", #"{"mcpServers":{"x":{"command":"npx"}}}"#)
        try h.write("Documents/real/.claude/settings.local.json", #"{"enableAllProjectMcpServers":true}"#)
        try fm.createDirectory(atPath: h.path + "/Desktop/d", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: h.path + "/link", withDestinationPath: h.path + "/Documents/real")
        try fm.createSymbolicLink(atPath: h.path + "/rel", withDestinationPath: "Desktop/d")
        try fm.createSymbolicLink(atPath: h.path + "/vol", withDestinationPath: "/Volumes")
        let recorded = ["Documents/real", "Desktop/d", "link", "rel", "vol", "Downloads/z"].map { h.path + "/" + $0 } + ["/Volumes/Disk/p"]
        let entries = recorded.map { #""\#($0)":{}"# }.joined(separator: ",")
        try h.write(".claude.json", #"{"projects":{\#(entries)}}"#)
        let recorder = Recorder()
        let r = MCPDiscovery.read(home: h.url, previous: nil, probe: recorder.probe)
        #expect(r.candidates.isEmpty)
        #expect(!recorder.all.isEmpty)
        for path in recorder.all {
            #expect(!isProtected(path, h.path) && !isProtected(path, resolvedHome), "probed \(path)")
        }
        #expect(!r.watched.contains { isProtected($0.path, h.path) && $0.path != h.path })
    }

    @Test func symlinkedProjectInsideHomeIsWalkedAndRead() throws {
        let h = try Home()
        try h.write("real/.mcp.json", #"{"mcpServers":{"x":{"command":"npx"}}}"#)
        try h.write("real/.claude/settings.local.json", #"{"enableAllProjectMcpServers":true}"#)
        try FileManager.default.createSymbolicLink(atPath: h.path + "/link", withDestinationPath: h.path + "/real")
        try h.write(".claude.json", #"{"projects":{"\#(h.path)/link":{}}}"#)
        #expect(find(h.read(), .claudeCode, "x") != nil)
    }

    @Test func symlinkLoopStops() throws {
        let h = try Home()
        try FileManager.default.createSymbolicLink(atPath: h.path + "/a", withDestinationPath: h.path + "/b")
        try FileManager.default.createSymbolicLink(atPath: h.path + "/b", withDestinationPath: h.path + "/a")
        try h.write(".claude.json", #"{"projects":{"\#(h.path)/a":{}}}"#)
        #expect(h.read().candidates.isEmpty)
    }

    // MARK: Final fix pass

    @Test func watchedHoldsFoldersOnlyAndNeverResolvesProjectLinks() throws {
        let h = try Home()
        let fm = FileManager.default
        let resolvedHome = h.url.resolvingSymlinksInPath().path
        // A project whose .mcp.json and settings.local.json are links into a (fake) protected folder.
        try h.write("Documents/secret/mcp.json", #"{"mcpServers":{"x":{"command":"npx"}}}"#)
        try h.write("Documents/secret/local.json", #"{"enableAllProjectMcpServers":true}"#)
        let p = h.path + "/proj"
        try fm.createDirectory(atPath: p + "/.claude", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: p + "/.mcp.json", withDestinationPath: h.path + "/Documents/secret/mcp.json")
        try fm.createSymbolicLink(atPath: p + "/.claude/settings.local.json", withDestinationPath: h.path + "/Documents/secret/local.json")
        try h.write(".claude.json", #"{"projects":{"\#(p)":{}}}"#)
        try h.write(".cursor/mcp.json", #"{"mcpServers":{}}"#)
        let recorder = Recorder()
        let r = MCPDiscovery.read(home: h.url, previous: nil, probe: recorder.probe)
        #expect(r.candidates.isEmpty)
        for url in r.watched {
            var isDirectory: ObjCBool = false
            #expect(fm.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue, "not a folder: \(url.path)")
            #expect(!isProtected(url.path, h.path) && !isProtected(url.path, resolvedHome))
        }
        #expect(r.watched.contains { $0.path == h.real + "/proj" })   // the project folder, for its .mcp.json
        #expect(r.watched.contains { $0.path == h.real + "/.cursor" })
        #expect(!r.watched.contains { $0.lastPathComponent == ".mcp.json" || $0.lastPathComponent.hasSuffix(".json") })
    }

    @Test func emptyHomeWatchesOnlyItself() throws {
        let h = try Home()
        let r = h.read()
        #expect(r.watched.map(\.path) == [h.real])
    }

    @Test func userLevelSymlinkIntoProtectedFolderIsSkipped() throws {
        let h = try Home()
        let fm = FileManager.default
        try h.write("Documents/cfg/mcp.json", #"{"mcpServers":{"hidden":{"command":"npx"}}}"#)
        try fm.createDirectory(atPath: h.path + "/.cursor", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: h.path + "/.cursor/mcp.json", withDestinationPath: h.path + "/Documents/cfg/mcp.json")
        // a link to a plain place inside home is still read
        try h.write("dotfiles/lm.json", #"{"mcpServers":{"visible":{"command":"npx"}}}"#)
        try fm.createDirectory(atPath: h.path + "/.lmstudio", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: h.path + "/.lmstudio/mcp.json", withDestinationPath: "../dotfiles/lm.json")
        let recorder = Recorder()
        let r = MCPDiscovery.read(home: h.url, previous: nil, probe: recorder.probe)
        #expect(find(r, .cursor, "hidden") == nil)
        #expect(find(r, .lmStudio, "visible") != nil)
        let resolvedHome = h.url.resolvingSymlinksInPath().path
        for path in recorder.all { #expect(!isProtected(path, h.path) && !isProtected(path, resolvedHome), "probed \(path)") }
    }
}
