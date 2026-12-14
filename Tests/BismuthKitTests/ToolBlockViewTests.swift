import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

/// A scripted host that records approvals.
@MainActor @Observable
private final class ToolStubHost: ChatHost {
    var log = ChatLog()
    var isGenerating = false
    var thinking = false
    let ui = ChatUIState()
    var approvals: [(id: String, always: Bool)] = []
    var denials: [String] = []

    func send(_ text: String) {}
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
    func approve(_ blockID: String, always: Bool) { approvals.append((blockID, always)) }
    func deny(_ blockID: String) { denials.append(blockID) }
}

@MainActor
@Suite struct ToolBlockViewTests {
    @Test func reopenedNotRunChipSaysWhy() {
        #expect(ToolBlockView.chip(.notRun, result: "Not run (Bismuth was closed)").text == "Not run (Bismuth was closed)")
        #expect(ToolBlockView.chip(.notRun, result: "Not run.").text == "Not run")
        #expect(ToolBlockView.chip(.notRun).text == "Not run")
    }

    private func window<Host: ChatHost>(_ host: Host) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    private func present(_ window: TestWindow, id: String) -> Bool { (try? window.element(identifier: id)) != nil }
    private func present(_ window: TestWindow, label: String) -> Bool { (try? window.element(label: label)) != nil }

    private func call(_ name: String, _ arguments: [String: JSONValue]) -> ToolCall {
        ToolCall(id: "c1", name: name, arguments: arguments)
    }

    @Test func awaitingBlockShowsButtonsAndReason() async throws {
        let host = ToolStubHost()
        let id = host.log.appendToolCall(call("run_shell", ["command": .string("ls -la")]))
        host.log.updateTool(id) { $0.status = .awaitingApproval; $0.askReason = "Asking because this runs a shell command." }
        let window = try window(host)
        try await window.runUntil { present(window, id: "tool-allow-\(id)") }
        #expect(present(window, id: "tool-always-\(id)"))
        #expect(present(window, id: "tool-deny-\(id)"))
        #expect(present(window, label: "Asking because this runs a shell command."))
        #expect(present(window, label: "Needs approval"))
        try window.click(window.element(identifier: "tool-always-\(id)"))
        try window.click(window.element(identifier: "tool-deny-\(id)"))
        try await window.runUntil { host.approvals.count == 1 && host.denials == [id] }
        #expect(host.approvals.first?.always == true)
    }

    @Test func doneBlockCollapsedWithSummary() async throws {
        let host = ToolStubHost()
        let id = host.log.appendToolCall(call("web_search", ["query": .string("swift jinja")]))
        host.log.updateTool(id) { $0.status = .done; $0.result = "result body text" }
        let window = try window(host)
        try await window.runUntil { present(window, label: "Searched the web: swift jinja") }
        #expect(!present(window, label: "result body text"))
        #expect(!present(window, id: "tool-allow-\(id)"))
        try window.click(window.element(identifier: "block-header-\(id)"))
        try await window.runUntil { present(window, label: "result body text") }
    }

    @Test func summaries() {
        func summary(_ name: String, _ arguments: [String: JSONValue]) -> String {
            ToolBlockView.summary(ToolCall(id: "c", name: name, arguments: arguments))
        }
        #expect(summary("read_file", ["path": .string("/a/b.txt")]) == "Read /a/b.txt")
        #expect(summary("list_directory", ["path": .string("/a")]) == "Listed /a")
        #expect(summary("run_shell", ["command": .string("echo hi\nsecond")]) == "Ran echo hi")
        #expect(summary("run_shell", ["command": .string(String(repeating: "x", count: 100))]) == "Ran " + String(repeating: "x", count: 60))
        #expect(summary("web_open", ["url": .string("https://example.com/page")]) == "Opened example.com")
        #expect(summary("web_follow", ["url": .string("https://example.org/x")]) == "Opened example.org")
        #expect(summary("web_read", ["url": .string("https://example.com/page")]) == "Read example.com")
        #expect(summary("web_back", [:]) == "Went back")
    }

    private func mcpRecord(_ arguments: [String: JSONValue], unsandboxed: Bool = false,
                           status: ToolStatus = .done, ask: String? = nil) -> ToolBlockRecord {
        ToolBlockRecord(call: call("search_issues", arguments), status: status, askReason: ask,
                        origin: ToolOrigin(server: "github", tool: "search_issues", outsideContent: true, unsandboxed: unsandboxed))
    }

    @Test func mcpTitle() {
        let long = String(repeating: "y", count: 80)
        #expect(ToolBlockView.title(mcpRecord(["query": .string("repo:foo\nis:open"), "limit": .number(5)]))
            == "github \u{00B7} search_issues repo:foo is:open")
        // Sorted key order: `a` comes before `query`.
        #expect(ToolBlockView.title(mcpRecord(["query": .string("q"), "a": .string(long)]))
            == "github \u{00B7} search_issues " + String(repeating: "y", count: 60) + "\u{2026}")
    }

    @Test func mcpTitleNoStringArgument() {
        #expect(ToolBlockView.title(mcpRecord(["limit": .number(5)])) == "github \u{00B7} search_issues")
        #expect(ToolBlockView.title(mcpRecord([:])) == "github \u{00B7} search_issues")
    }

    @Test func findToolsTitle() {
        let record = ToolBlockRecord(call: call(MCPToolsInUse.findTools, ["query": .string("issues")]), status: .done)
        #expect(ToolBlockView.title(record) == "Looked up tools: issues")
    }

    @Test func approvalNamesServer() async throws {
        let record = mcpRecord(["query": .string("q")], status: .awaitingApproval, ask: "Asking because it is new.")
        #expect(ToolBlockView.approvalReason(record) == "From the github MCP server. Asking because it is new.")
        #expect(ToolBlockView.approvalReason(mcpRecord([:], status: .awaitingApproval)) == "From the github MCP server.")
        #expect(ToolBlockView.approvalReason(ToolBlockRecord(call: call("run_shell", [:]), status: .awaitingApproval,
                                                             askReason: "x")) == "x")
        let host = ToolStubHost()
        let id = host.log.appendToolCall(call("search_issues", [:]))
        host.log.updateTool(id) { $0 = record }
        let window = try window(host)
        try await window.runUntil { present(window, label: "From the github MCP server. Asking because it is new.") }
    }

    @Test func unsandboxedChip() async throws {
        let host = ToolStubHost()
        let id = host.log.appendToolCall(call("search_issues", [:]))
        host.log.updateTool(id) { $0 = mcpRecord([:], unsandboxed: true) }
        let other = host.log.appendToolCall(call("search_issues", [:]))
        host.log.updateTool(other) { $0 = mcpRecord([:], unsandboxed: false) }
        let window = try window(host)
        try await window.runUntil { present(window, id: "tool.unsandboxed") }
        #expect(present(window, label: "Unsandboxed"))
    }

    @Test func resultShowsFirst4000CharactersUntilShowAll() async throws {
        let host = ToolStubHost()
        let id = host.log.appendToolCall(call("read_file", ["path": .string("/big")]))
        host.log.updateTool(id) { $0.status = .done; $0.result = String(repeating: "a", count: 4_000) + "TAIL" + String(repeating: "b", count: 6_000) }
        host.ui.overrides[id] = false
        let window = try window(host)
        try await window.runUntil { present(window, id: "tool-show-all-\(id)") }
        let shown = try window.element(identifier: "tool-result-\(id)")
        #expect(shown.value?.count == 4_000)
        try window.click(window.element(identifier: "tool-show-all-\(id)"))
        try await window.runUntil { host.ui.fullResults.contains(id) && !present(window, id: "tool-show-all-\(id)") }
    }

    @Test func streamingTextDoesNotRebuildToolBlocks() async throws {
        let host = ToolStubHost()
        host.log.appendUser("go")
        let id = host.log.appendToolCall(call("web_search", ["query": .string("q")]))
        host.log.updateTool(id) { $0.status = .done; $0.result = "r" }
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        host.log.applyPiece("start ")
        let window = try window(host)
        window.tick()
        let before = ToolBlockView.buildCount
        #expect(before > 0)
        for i in 0..<50 {
            host.log.applyPiece("t\(i) ")
            window.tick()
        }
        #expect(ToolBlockView.buildCount == before)
    }

    // MARK: - Real session

    private func callText(_ name: String, _ arguments: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])
        return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
    }

    @Test func clickingAllowRunsTool() async throws {
        let tool = StubTool(name: "run_shell", group: .shell, readOnly: false, answer: "done output")
        try await withFixture(script: ["replies": [[callText("run_shell", ["command": "ls"])], ["All done."]], "delayMs": 1],
                               tools: ToolRegistry(tools: [tool])) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.permissionLevel = .askFirst
            let window = try window(session)
            session.send("run it")
            var blockID = ""
            try await window.runUntil {
                guard let id = session.log.blocks.compactMap({ block -> String? in
                    if case .tool(let id, let r) = block, r.status == .awaitingApproval { id } else { nil }
                }).first else { return false }
                blockID = id
                return present(window, id: "tool-allow-\(id)")
            }
            #expect(tool.calls.isEmpty)
            try window.click(window.element(identifier: "tool-allow-\(blockID)"))
            try await window.runUntil { tool.calls.count == 1 && !session.isGenerating }
            guard case .tool(_, let record)? = session.log.blocks.first(where: { $0.id == blockID }) else { Issue.record("no block"); return }
            #expect(record.status == .done)
        }
    }

    @Test func sandboxOffBadgeShows() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let window = try TestWindow(size: Size(width: Pixels(1000), height: Pixels(700))) { rootView(app: f.app) }
            window.tick()
            window.tick()
            try await window.runUntil { present(window, id: "permission-level") }
            #expect(!present(window, id: "sandbox.off"))
            f.app.updatePermissions { $0.scopes.sandbox = false }
            try await window.runUntil { present(window, id: "sandbox.off") }
            #expect(present(window, label: "Sandbox off"))
            f.app.updatePermissions { $0.scopes.sandbox = true }
            try await window.runUntil { !present(window, id: "sandbox.off") }
        }
    }

    @Test func fullAccessBadgeShowsOnlyWhenOn() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            let window = try TestWindow(size: Size(width: Pixels(1000), height: Pixels(700))) { rootView(app: f.app) }
            window.tick()
            window.tick()
            try await window.runUntil { present(window, id: "permission-level") }
            #expect(!present(window, id: "full-access-badge"))
            session.permissionLevel = .fullAccess
            try await window.runUntil { present(window, id: "full-access-badge") }
            #expect(present(window, label: "Full access"))
            session.permissionLevel = .trusted
            try await window.runUntil { !present(window, id: "full-access-badge") }
        }
    }

    @Test func levelMenuSetsChatOverride() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            await f.send("hello")
            let window = try TestWindow(size: Size(width: Pixels(1000), height: Pixels(700))) { rootView(app: f.app) }
            window.tick()
            window.tick()
            try await window.runUntil { present(window, id: "permission-level") }
            try window.click(window.element(identifier: "permission-level"))
            try window.chooseMenuItem("Trusted")
            try await window.runUntil { session.permissionLevel == .trusted }
            await f.app.flushSaves()
            let saved = try await f.chats.load(session.id)
            #expect(saved.permissionLevel == .trusted)
            // The first entry names the global level and clears the override.
            try window.click(window.element(identifier: "permission-level"))
            try window.chooseMenuItem("Use default (Ask first)")
            try await window.runUntil { session.permissionLevel == nil }
        }
    }
}
