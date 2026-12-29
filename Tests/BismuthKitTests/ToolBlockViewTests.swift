import BismuthBrowse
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
    let ui = ChatUIState()
    var approvals: [(id: String, always: Bool)] = []
    var denials: [String] = []
    var hides: [(id: String, hidden: Bool)] = []
    var cardState = TaskCardState()

    func setPictureHidden(_ blockID: String, hidden: Bool) {
        hides.append((blockID, hidden))
        log.setPictureHidden(blockID, hidden)
    }
    func send(_ text: String) {}
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
    func approve(_ blockID: String, always: Bool) { approvals.append((blockID, always)) }
    func deny(_ blockID: String) { denials.append(blockID) }
}

private final class TestClock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_000)
}

@MainActor
@Suite struct ToolBlockViewTests {
    @Test func aCallWaitingForAnEarlierOneSaysWaiting() {
        #expect(ToolBlockView.chip(.running).text == "Running\u{2026}")
        #expect(ToolBlockView.chip(.running, waiting: true).text == "Waiting\u{2026}")
        #expect(ToolBlockView.chip(.awaitingApproval, waiting: true).text == "Needs approval")
    }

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
        #expect(present(window, label: "Waiting for your OK"))
        host.ui.now = { Date(timeIntervalSinceNow: 60) }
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
        #expect(ToolBlockView.approvalReason(record) == "From the \u{201C}github\u{201D} MCP server. Asking because it is new.")
        #expect(ToolBlockView.approvalReason(mcpRecord([:], status: .awaitingApproval)) == "From the \u{201C}github\u{201D} MCP server.")
        #expect(ToolBlockView.approvalReason(ToolBlockRecord(call: call("run_shell", [:]), status: .awaitingApproval,
                                                             askReason: "x")) == "x")
        let host = ToolStubHost()
        let id = host.log.appendToolCall(call("search_issues", [:]))
        host.log.updateTool(id) { $0 = record }
        let window = try window(host)
        try await window.runUntil { present(window, label: "From the \u{201C}github\u{201D} MCP server. Asking because it is new.") }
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
        let before = ToolBlockView.buildCounts[ToolBlockView.key(id, host.ui), default: 0]
        #expect(before > 0)
        for i in 0..<50 {
            host.log.applyPiece("t\(i) ")
            window.tick()
        }
        #expect(ToolBlockView.buildCounts[ToolBlockView.key(id, host.ui)] == before)
    }

    // MARK: - Chips

    private func words(_ name: String, _ arguments: [String: JSONValue] = [:], status: ToolStatus = .done,
                       origin: ToolOrigin? = nil) -> String {
        let words = StepChip.words(ToolBlockRecord(call: call(name, arguments), status: status, origin: origin))
        return "\(words.icon)|\(words.text)|\(words.kind)"
    }

    @Test func chipWordsForEachTool() {
        #expect(words("run_shell", ["command": .string("swift build -c release")]) == "terminal|swift build|shell")
        #expect(words("run_shell", ["command": .string("ffmpeg -i a.mov b.mov")]) == "terminal|ffmpeg|shell")
        #expect(words("run_shell", ["command": .string("cd /tmp && FOO=1 /usr/bin/git status")]) == "terminal|git status|shell")
        #expect(words("run_shell", ["command": .string("")]) == "terminal|Command|shell")
        #expect(words("read_file", ["path": .string("/a/Package.swift")]) == "doc.text|Read Package.swift|files")
        #expect(words("list_directory", ["path": .string("/a/Sources")]) == "folder|Listed Sources|files")
        #expect(words("web_search", ["query": .string("q")]) == "globe|Web search|web")
        #expect(words("web_open", ["url": .string("https://example.com/p")]) == "globe|example.com|web")
        #expect(words("web_follow", ["url": .string("https://example.org/p")]) == "globe|example.org|web")
        #expect(words("web_read", ["url": .string("https://example.com/p")]) == "globe|example.com|web")
        #expect(words("web_back") == "globe|Went back|web")
        #expect(words("web_look") == "globe|Looked at page|web")
        #expect(words("watch_video", ["path": .string("/a/demo.mp4")]) == "film|demo.mp4|video")
        // Claude's and Codex's own tools.
        #expect(words("Bash", ["command": .string("ls -la")]) == "terminal|ls|shell")
        #expect(words("Read", ["file_path": .string("/a/b.txt")]) == "doc.text|Read b.txt|files")
        #expect(words("Edit", ["file_path": .string("/a/b.txt")]) == "pencil|Edited b.txt|files")
        #expect(words("WebFetch", ["url": .string("https://example.com/")]) == "globe|example.com|web")
        #expect(words("mcp__github__search_issues") == "puzzlepiece.extension|github search_issues|other")
        #expect(words("search_issues", origin: ToolOrigin(server: "github", tool: "search_issues", outsideContent: true,
                                                          unsandboxed: false))
                == "puzzlepiece.extension|github search_issues|other")
    }

    @Test func chipWordsByStatus() {
        let shell: [String: JSONValue] = ["command": .string("swift test")]
        #expect(words("run_shell", shell, status: .running) == "terminal|swift test|shell")
        #expect(words("run_shell", shell, status: .failed) == "exclamationmark.triangle|swift test|failed")
        #expect(words("run_shell", shell, status: .denied) == "exclamationmark.triangle|swift test|failed")
        #expect(words("run_shell", shell, status: .stopped) == "terminal|swift test|quiet")
        #expect(words("web_open", ["url": .string("https://example.com/")], status: .failed)
                == "exclamationmark.triangle|Couldn\u{2019}t open the page|failed")
        #expect(words("web_open", ["url": .string("https://example.com/")], status: .denied)
                == "exclamationmark.triangle|example.com|failed")
    }

    @Test func durations() {
        #expect(StepChip.duration(nil) == nil)
        #expect(StepChip.duration(0.2) == "<1 s")
        #expect(StepChip.duration(2.4) == "2 s")
        #expect(StepChip.duration(65) == "1 min 5 s")
    }

    @Test func oldThinkingHasNoNumber() async throws {
        let host = ToolStubHost()
        host.log = ChatLog(blocks: [.thinking(id: "t1", text: "old thought"), .assistantText(id: "a2", text: "done", modelName: "m")])
        let window = try window(host)
        try await window.runUntil { present(window, label: "Thinking") }
        #expect(!present(window, label: "old thought"))
        try window.click(window.element(identifier: "block-header-t1"))
        try await window.runUntil { present(window, label: "old thought") }
    }

    @Test func theChipGetsTheDurationWhenThinkingEnds() async throws {
        let clock = TestClock()
        let host = ToolStubHost()
        host.log = ChatLog(now: { clock.now })
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        host.log.applyPiece("<think>pondering")
        let window = try window(host)
        try await window.waitWhilePulsing { present(window, label: "Thinking\u{2026}") && present(window, label: "pondering") }
        clock.now += 4
        host.log.applyPiece("</think>The answer")
        try await window.runUntil { present(window, label: "Thinking, 4 s") && !present(window, label: "pondering") }
    }

    private func doneStep(_ host: ToolStubHost, _ name: String, _ arguments: [String: JSONValue]) -> String {
        let id = host.log.appendToolCall(call(name, arguments))
        host.log.updateTool(id) { $0.status = .done; $0.result = "r" }
        return id
    }

    @Test func neighbouringChipsShareALineAndWrap() async throws {
        let host = ToolStubHost()
        let ids = (0..<12).map { doneStep(host, "run_shell", ["command": .string("swift build \($0)")]) }
        let window = try window(host)
        try await window.runUntil { present(window, id: "block-header-\(ids[11])") }
        let frames = try ids.map { try window.element(identifier: "block-header-\($0)").frame }
        #expect(frames[0].origin.y == frames[1].origin.y)
        #expect(frames[1].origin.x.value > frames[0].maxX.value)
        #expect(frames[11].origin.y.value > frames[0].origin.y.value, "wrapped")
        #expect(frames.allSatisfy { $0.maxX.value <= 800 })
    }

    @Test func anOpenedStepShowsEverythingAndRebuildsAlone() async throws {
        let host = ToolStubHost()
        let first = doneStep(host, "read_file", ["path": .string("/a.txt")])
        let second = doneStep(host, "read_file", ["path": .string("/b.txt")])
        for i in 0..<4 { _ = doneStep(host, "read_file", ["path": .string("/c\(i).txt")]) }
        let window = try window(host)
        try await window.runUntil { present(window, id: "block-header-\(first)") }
        #expect(!present(window, id: "tool-arguments-\(first)"))
        // No suspension between the count and the frame, so no other test's builds are in it.
        let header = try window.element(identifier: "block-header-\(first)")
        let before = ToolBlockView.buildCounts[ToolBlockView.key(first, host.ui), default: 0], other = ToolBlockView.buildCounts[ToolBlockView.key(second, host.ui), default: 0]
        window.click(at: Point(x: Pixels(header.frame.minX.value + 12), y: Pixels(header.frame.minY.value + 8)))
        window.tick()
        #expect(ToolBlockView.buildCounts[ToolBlockView.key(first, host.ui)] == before + 1)
        #expect(ToolBlockView.buildCounts[ToolBlockView.key(second, host.ui)] == other)
        try await window.runUntil { present(window, id: "tool-arguments-\(first)") && present(window, id: "tool-result-\(first)") }
        #expect(!present(window, id: "tool-arguments-\(second)"))
        try window.click(window.element(identifier: "block-header-\(first)"))
        try await window.runUntil { !present(window, id: "tool-arguments-\(first)") }
    }

    @Test func aChipOpensAndClosesFromTheKeyboard() async throws {
        let host = ToolStubHost()
        let id = doneStep(host, "read_file", ["path": .string("/a.txt")])
        let window = try window(host)
        try await window.runUntil { present(window, id: "block-header-\(id)") }
        try window.focus(window.element(identifier: "block-header-\(id)"))
        window.typeKey(.space)
        try await window.runUntil { present(window, id: "tool-arguments-\(id)") }
        try window.focus(window.element(identifier: "block-header-\(id)"))
        window.typeKey(.space)
        try await window.runUntil { !present(window, id: "tool-arguments-\(id)") }
    }

    @Test func approvalShowsTheWholeCommand() async throws {
        let command = "echo start\n" + String(repeating: "x", count: 600) + " && rm -rf ./build"
        let host = ToolStubHost()
        let id = host.log.appendToolCall(call("run_shell", ["command": .string(command), "timeout": .number(5)]))
        host.log.updateTool(id) { $0.status = .awaitingApproval }
        let window = try window(host)
        try await window.runUntil { present(window, id: "tool-arguments-\(id)") }
        #expect(try window.element(identifier: "tool-arguments-\(id)").value == command)
        #expect(try window.element(identifier: "tool-more-arguments-\(id)").value?.contains("timeout") == true)
    }

    @Test func approvalDetailHidesNothing() {
        func detail(_ record: ToolBlockRecord) -> (String?, [String]) {
            let detail = ToolBlockView.approvalDetail(record)
            return (detail.headline, detail.rest.keys.sorted())
        }
        let two: [String: JSONValue] = ["command": .string("ls"), "description": .string("list")]
        #expect(detail(ToolBlockRecord(call: call("Bash", two), status: .awaitingApproval)) == ("ls", ["description"]))
        // What would not show as plain text is spelled out; real line breaks stay.
        #expect(detail(ToolBlockRecord(call: call("run_shell", ["command": .string("rm a\rls\nx")]), status: .awaitingApproval))
                == ("rm a\\rls\nx", []))
        #expect(detail(mcpRecord(["path": .string("/a")])) == (nil, ["path"]))
    }

    // MARK: - Hidden characters

    private static let hidden = ["\u{202E}", "\u{2066}", "\u{200B}", "\u{2028}"]
    private static let spelled = ["\\u{202E}", "\\u{2066}", "\\u{200B}", "\\u{2028}"]

    private func awaiting(_ host: ToolStubHost, _ record: ToolBlockRecord) throws -> (String, TestWindow) {
        let id = host.log.appendToolCall(record.call)
        host.log.updateTool(id) { $0 = record }
        return (id, try window(host))
    }

    @Test(arguments: 0..<4) func aHiddenCharacterInACommandIsSpelledOut(_ i: Int) async throws {
        let (id, window) = try awaiting(ToolStubHost(), ToolBlockRecord(
            call: call("run_shell", ["command": .string("ls a\(Self.hidden[i])b")]), status: .awaitingApproval))
        try await window.runUntil { present(window, id: "tool-arguments-\(id)") }
        #expect(try window.element(identifier: "tool-arguments-\(id)").value == "ls a\(Self.spelled[i])b")
    }

    @Test(arguments: 0..<4) func aHiddenCharacterInAnMCPCallIsSpelledOut(_ i: Int) async throws {
        let bad = Self.hidden[i]
        let record = ToolBlockRecord(call: call("t", ["q": .string("a\(bad)b")]), status: .awaitingApproval, askReason: "Why\(bad).",
                                     origin: ToolOrigin(server: "git\(bad)hub", tool: "se\(bad)arch", outsideContent: true,
                                                        unsandboxed: false))
        let (id, window) = try awaiting(ToolStubHost(), record)
        try await window.runUntil { present(window, id: "tool-arguments-\(id)") }
        let shown = try window.element(identifier: "tool-arguments-\(id)").value ?? ""
        #expect(shown.contains("a\(Self.spelled[i])b"), "\(shown)")
        #expect(!ToolBlockView.question(record).contains(bad))
        #expect(ToolBlockView.question(record).contains("git\(Self.spelled[i])hub"))
        #expect(ToolBlockView.approvalReason(record)?.contains(bad) == false)
    }

    // MARK: - Long commands

    @Test func aRunOfEmptyLinesIsMarked() {
        func headline(_ command: String) -> String? {
            ToolBlockView.approvalDetail(ToolBlockRecord(call: call("run_shell", ["command": .string(command)]),
                                                         status: .awaitingApproval)).headline
        }
        #expect(headline("a\n\n\nb") == "a\n\n\nb")
        #expect(headline("a\n\n\n\nb") == "a\n\u{27E8}3 empty lines\u{27E9}\nb")
        #expect(headline("rm -rf x" + String(repeating: "\n  ", count: 200) + "\nls") == "rm -rf x\n\u{27E8}200 blank lines, with spaces\u{27E9}\nls")
    }

    @Test func emptyLinesWithCarriageReturnsAreMarkedToo() {
        let record = ToolBlockRecord(call: call("run_shell", ["command": .string("a" + String(repeating: "\r\n", count: 6) + "b")]),
                                     status: .awaitingApproval)
        #expect(ToolBlockView.approvalDetail(record).headline == "a\\r\n\u{27E8}5 empty lines with carriage returns\u{27E9}\nb")
    }

    @Test func aReasonKeepsItsTypography() {
        let record = ToolBlockRecord(call: call("t", [:]), status: .awaitingApproval, askReason: "5\u{A0}files\u{202E}",
                                     origin: ToolOrigin(server: "a\nb", tool: "c\nd", outsideContent: true, unsandboxed: false))
        #expect(ToolBlockView.approvalReason(record) == "From the \u{201C}a\\nb\u{201D} MCP server. 5\u{A0}files\\u{202E}")
        #expect(ToolBlockView.question(record) == "Use \u{201C}a\\nb\u{201D} \u{00B7} \u{201C}c\\nd\u{201D}?")
    }

    @Test func aCommandTallerThanTheChatSaysSoAndScrollsToItsStart() async throws {
        let command = (1...48).map { "echo \($0)" }.joined(separator: "\n")
        let host = ToolStubHost()
        let (id, window) = try awaiting(host, ToolBlockRecord(call: call("run_shell", ["command": .string(command)]),
                                                             status: .awaitingApproval))
        try await window.runUntil { present(window, label: "48 lines, starts above") }
        let box = { try window.element(identifier: "tool-arguments-\(id)").frame }
        #expect(try box().minY.value < 0, "the start is above the chat")
        try window.click(window.element(identifier: "tool-starts-above-\(id)"))
        try await window.runUntil { (try? box())?.minY.value ?? -1 >= 0 }
    }

    @Test func aShortCommandSaysNothingAboutItsStart() async throws {
        let (id, window) = try awaiting(ToolStubHost(), ToolBlockRecord(
            call: call("run_shell", ["command": .string("ls")]), status: .awaitingApproval))
        try await window.runUntil { present(window, id: "tool-allow-\(id)") }
        #expect(!present(window, id: "tool-starts-above-\(id)"))
    }

    // MARK: - A press meant for another approval

    @Test func aDoubleClickDoesNotAllowTheNextApproval() async throws {
        let clock = TestClock()
        let host = ToolStubHost()
        host.ui.now = { clock.now }
        let first = host.log.appendToolCall(call("run_shell", ["command": .string("one")]))
        let second = host.log.appendToolCall(call("run_shell", ["command": .string("two")]))
        for id in [first, second] { host.log.updateTool(id) { $0.status = .awaitingApproval } }
        let window = try window(host)
        try await window.runUntil { present(window, id: "tool-allow-\(first)") }
        // Just appeared.
        try window.click(window.element(identifier: "tool-allow-\(first)"))
        #expect(host.approvals.isEmpty)
        clock.now += 1
        try window.click(window.element(identifier: "tool-allow-\(first)"))
        #expect(host.approvals.map(\.id) == [first])
        // The answered one folds into its chip and the one below moves up; the first press of the double click lands on it.
        host.log.updateTool(first) { $0.status = .done }
        try await window.runUntil { !present(window, id: "tool-allow-\(first)") }
        try window.click(window.element(identifier: "tool-allow-\(second)"))
        try window.click(window.element(identifier: "tool-always-\(second)"))
        try window.focus(window.element(identifier: "tool-allow-\(second)"))
        window.typeKey(.space)
        window.tick()
        #expect(host.approvals.map(\.id) == [first])
        // Deny needs no wait.
        try window.click(window.element(identifier: "tool-deny-\(second)"))
        #expect(host.denials == [second])
        clock.now += 1
        try window.click(window.element(identifier: "tool-allow-\(second)"))
        #expect(host.approvals.map(\.id) == [first, second])
    }

    // MARK: - Words

    @Test @MainActor func everyToolTheAppOffersHasItsOwnWords() {
        let registry = ToolRegistry.standard(browse: BrowseSession(makeSurface: { _ in fatalError("no browser in this test") }),
                                             engine: { .default })
        let specs = ChatTools.specs(offered: registry.specs, hasCompaction: true, findTools: true)
        #expect(specs.count > 10)
        for spec in specs {
            let chip = StepChip.words(ToolBlockRecord(call: call(spec.name, [:]), status: .done))
            #expect(chip.text != spec.name && chip.icon != "wrench.and.screwdriver", Comment(rawValue: spec.name))
        }
        #expect(words("task_update").contains("|Updated the task|"))
        #expect(words("recall").contains("|Looked back in the chat|"))
    }

    @Test func wordsBeforeAndAfterAWrite() {
        #expect(words("Write", ["file_path": .string("/a.txt")], status: .running) == "doc.text|Write a.txt|files")
        #expect(words("Write", ["file_path": .string("/a.txt")]) == "doc.text|Wrote a.txt|files")
        #expect(words("Edit", ["file_path": .string("/b.txt")], status: .awaitingApproval) == "pencil|Edit b.txt|files")
        #expect(words("Edit", ["file_path": .string("/b.txt")]) == "pencil|Edited b.txt|files")
    }

    @Test func aChainedCommandShowsThatMoreFollows() {
        for command in ["ls && rm x", "ls; rm x", "ls | wc", "ls || true", "ls\nrm x", "ls & rm x"] {
            #expect(words("run_shell", ["command": .string(command)]) == "terminal|ls \u{2026}|shell", "\(command)")
        }
        for command in ["ls 2>&1", "grep 'a|b;c' f", "cd /tmp && ls", "ls\n"] {
            #expect(!words("run_shell", ["command": .string(command)]).contains("\u{2026}"), "\(command)")
        }
    }

    // MARK: - Thinking's clock

    @Test func liveThinkingCountsAndOnlyTheNumberRedraws() async throws {
        let host = ToolStubHost()
        host.log = ChatLog(now: { Date(timeIntervalSinceNow: -6) })
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        host.log.applyPiece("<think>pondering")
        #expect(host.log.thinkingSince?.id == host.log.blocks.last?.id)
        let window = try window(host)
        window.recordsDrawnText = true
        let row = host.log.blocks[0].id
        // A busy machine may skip counts, so any one from the six already passed, then a later one.
        func shown() throws -> Int {
            let text = try window.drawnText(in: window.element(identifier: "block-\(row)"))
            return text.compactMap { $0.hasSuffix(" s") ? Int($0.dropLast(2)) : nil }.first ?? -1
        }
        try await window.waitWhilePulsing { try shown() >= 6 }
        let first = try shown()
        let builds = StepsRow.buildCounts[ToolBlockView.key(row, host.ui), default: 0]
        try await window.waitWhilePulsing { try shown() > first }
        #expect(StepsRow.buildCounts[ToolBlockView.key(row, host.ui)] == builds)
    }

    @Test func thinkingIsNotLiveOnceItIsClosed() async throws {
        let host = ToolStubHost()
        host.log.beginReply(modelName: "m", parser: ToolCallParser(format: .qwenXML, specs: []))
        host.isGenerating = true
        // A tool call being written follows: the thinking is over and no block has come yet.
        host.log.applyPiece("<think>pondering")
        host.log.applyPiece("</think>\n\n<tool_call>\n<function=run")
        #expect(host.log.blocks.count == 1)
        #expect(host.log.thinkingSince == nil)
        let window = try window(host)
        try await window.runUntil { present(window, id: "block-header-\(host.log.blocks[0].id)") }
        let header = try window.element(identifier: "block-header-\(host.log.blocks[0].id)")
        #expect(header.label?.contains("Thinking\u{2026}") == false, "\(header.label ?? "")")
    }

    // MARK: - One row per toggle

    @Test func openingAStepRunsOnlyItsOwnRow() async throws {
        let host = ToolStubHost()
        let first = doneStep(host, "read_file", ["path": .string("/a.txt")])
        host.log.appendUser("and")
        let second = doneStep(host, "read_file", ["path": .string("/b.txt")])
        let window = try window(host)
        try await window.runUntil { present(window, id: "block-header-\(second)") }
        window.tick()
        let two = StepsRow.buildCounts[ToolBlockView.key(second, host.ui), default: 0]
        try window.click(window.element(identifier: "block-header-\(first)"))
        try await window.runUntil { present(window, id: "tool-arguments-\(first)") }
        #expect(StepsRow.buildCounts[ToolBlockView.key(second, host.ui)] == two)
    }

    // MARK: - Real session

    private func callText(_ name: String, _ arguments: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])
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
            session.ui.now = { Date(timeIntervalSinceNow: 60) }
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
            #expect(try window.element(identifier: "permission-level").hint == PermissionLevelMenu.help(.trusted))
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

    // MARK: - Pictures from tools

    private func pictureRig(file: String? = "p1.png", writeFile: Bool = true, call name: String = "read_file")
        throws -> (host: ToolStubHost, id: String, folder: URL) {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-pichide-\(UUID().uuidString)", isDirectory: true)
        let chatID = UUID()
        let store = SnapshotStore(root: folder)
        if writeFile { _ = try store.save(ComposerImageTests.png(width: 40, height: 30), chatID: chatID, blockID: "k1", fileExtension: "png") }
        let host = ToolStubHost()
        host.ui.snapshots.configure(store: store, chatID: chatID)
        let id = host.log.appendToolCall(call(name, name == "read_file" ? ["path": .string("/a.png")] : ["url": .string("https://example.com/")]))
        host.log.updateTool(id) { $0.status = .done; $0.snapshotFile = file.map { _ in "k1.png" }; $0.url = "https://example.com/" }
        return (host, id, folder)
    }

    @Test func pictureShowsHideControl() async throws {
        let r = try pictureRig()
        defer { try? FileManager.default.removeItem(at: r.folder) }
        let window = try window(r.host)
        try await window.runUntil { present(window, id: "snapshot-hide-\(r.id)") }
        #expect(present(window, id: "snapshot-\(r.id)"))
        #expect(!present(window, id: "snapshot-hidden-\(r.id)"))
        #expect(present(window, label: "Hide"))
    }

    @Test func hideCallsHost() async throws {
        let r = try pictureRig()
        defer { try? FileManager.default.removeItem(at: r.folder) }
        let window = try window(r.host)
        try await window.runUntil { present(window, id: "snapshot-hide-\(r.id)") }
        try window.click(window.element(identifier: "snapshot-hide-\(r.id)"))
        try await window.runUntil { r.host.hides.count == 1 }
        #expect(r.host.hides[0].id == r.id && r.host.hides[0].hidden == true)
        try await window.runUntil { present(window, id: "snapshot-hidden-\(r.id)") }
    }

    @Test func hiddenRecordShowsOneLine() async throws {
        let r = try pictureRig()
        defer { try? FileManager.default.removeItem(at: r.folder) }
        r.host.log.setPictureHidden(r.id, true)
        let window = try window(r.host)
        try await window.runUntil { present(window, id: "snapshot-hidden-\(r.id)") }
        #expect(present(window, id: "snapshot-show-\(r.id)"))
        #expect(present(window, label: "Image hidden \u{00B7}"))
        #expect(!present(window, id: "snapshot-\(r.id)"))
        #expect(!present(window, id: "snapshot-hide-\(r.id)"))
    }

    @Test func showCallsHost() async throws {
        let r = try pictureRig()
        defer { try? FileManager.default.removeItem(at: r.folder) }
        r.host.log.setPictureHidden(r.id, true)
        let window = try window(r.host)
        try await window.runUntil { present(window, id: "snapshot-show-\(r.id)") }
        try window.click(window.element(identifier: "snapshot-show-\(r.id)"))
        try await window.runUntil { r.host.hides.count == 1 }
        #expect(r.host.hides[0].id == r.id && r.host.hides[0].hidden == false)
        try await window.runUntil { present(window, id: "snapshot-\(r.id)") }
    }

    @Test func hiddenPictureIsNotDecoded() async throws {
        let r = try pictureRig()
        defer { try? FileManager.default.removeItem(at: r.folder) }
        r.host.log.setPictureHidden(r.id, true)
        let window = try window(r.host)
        try await window.runUntil { present(window, id: "snapshot-hidden-\(r.id)") }
        for _ in 0..<20 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(r.host.ui.snapshots.bitmaps[r.id] == nil)
    }

    @Test func readFilePictureShowsUnderStep() async throws {
        let r = try pictureRig()
        defer { try? FileManager.default.removeItem(at: r.folder) }
        let window = try window(r.host)
        try await window.runUntil { present(window, id: "snapshot-\(r.id)") }
        #expect(!present(window, id: "open-in-safari-\(r.id)"))
        #expect(present(window, id: "snapshot-hide-\(r.id)"))
    }

    @Test func anOpenedPageKeepsOpenInSafariWhenItsPictureIsHidden() async throws {
        let r = try pictureRig(call: "web_open")
        defer { try? FileManager.default.removeItem(at: r.folder) }
        r.host.log.setPictureHidden(r.id, true)
        let window = try window(r.host)
        try await window.runUntil { present(window, id: "block-header-\(r.id)") }
        #expect(!present(window, id: "snapshot-hidden-\(r.id)"))
        #expect(!present(window, id: "open-in-safari-\(r.id)"))
        try window.click(window.element(identifier: "block-header-\(r.id)"))
        try await window.runUntil { present(window, id: "snapshot-hidden-\(r.id)") }
        #expect(present(window, id: "open-in-safari-\(r.id)"))
    }

    @Test func missingPictureFileKeepsPlaceholderAndHide() async throws {
        let r = try pictureRig(writeFile: false)
        defer { try? FileManager.default.removeItem(at: r.folder) }
        let window = try window(r.host)
        try await window.runUntil { present(window, id: "snapshot-hide-\(r.id)") }
        #expect(present(window, id: "snapshot-\(r.id)"))
        for _ in 0..<10 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(r.host.ui.snapshots.bitmaps[r.id] == nil)
        #expect(present(window, id: "snapshot-hide-\(r.id)"))
    }

    @Test func hidingRebuildsOnlyThatBlock() async throws {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-pichide-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for i in 0..<2 { try ComposerImageTests.png(width: 40 + i, height: 30).write(to: folder.appendingPathComponent("p\(i).png")) }
        let replies = try (0..<2).map { try [callText("read_file", ["path": folder.appendingPathComponent("p\($0).png").path])] } + [["Done."]]
        try await withFixture(script: ["replies": replies, "delayMs": 1, "canSeeImages": true],
                              tools: ToolRegistry(tools: [ReadFileTool()])) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var settings = await f.permissions.settings
            settings.scopes.readable.append(folder.path)
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            let session = try #require(f.app.current)
            session.permissionLevel = .fullAccess
            await f.send("look")
            let ids = session.log.blocks.compactMap { b -> String? in if case .tool(let i, _) = b { i } else { nil } }
            #expect(ids.count == 2)
            let window = try window(session)
            try await window.runUntil { present(window, id: "snapshot-hide-\(ids[0])") && present(window, id: "snapshot-hide-\(ids[1])") }
            window.tick()
            let before = ids.map { ToolBlockView.buildCounts[ToolBlockView.key($0, session.ui), default: 0] }
            session.setPictureHidden(ids[0], hidden: true)
            try await window.runUntil { present(window, id: "snapshot-hidden-\(ids[0])") }
            window.tick()
            #expect(ids.map { ToolBlockView.buildCounts[ToolBlockView.key($0, session.ui), default: 0] } == [before[0] + 1, before[1]])
            #expect(present(window, id: "snapshot-hide-\(ids[1])"))
        }
    }

    @Test func hidingFreesTheDecodedBitmap() async throws {
        let r = try pictureRig()
        defer { try? FileManager.default.removeItem(at: r.folder) }
        let window = try window(r.host)
        try await window.runUntil { r.host.ui.snapshots.bitmaps[r.id] != nil }
        try window.click(window.element(identifier: "snapshot-hide-\(r.id)"))
        try await window.runUntil { present(window, id: "snapshot-hidden-\(r.id)") }
        try await window.runUntil { r.host.ui.snapshots.bitmaps[r.id] == nil }
        // Show decodes again.
        try window.click(window.element(identifier: "snapshot-show-\(r.id)"))
        try await window.runUntil { r.host.ui.snapshots.bitmaps[r.id] != nil }
    }

    /// A closed page with a hidden picture shows nothing, so Hide itself lets go of it.
    @Test func hidingAPagesPictureFreesTheDecodedBitmap() async throws {
        let r = try pictureRig(call: "web_open")
        defer { try? FileManager.default.removeItem(at: r.folder) }
        let window = try window(r.host)
        try await window.runUntil { r.host.ui.snapshots.bitmaps[r.id] != nil }
        try window.click(window.element(identifier: "snapshot-hide-\(r.id)"))
        try await window.runUntil { r.host.ui.snapshots.bitmaps[r.id] == nil }
    }

    @Test func hidingDuringADecodeStoresNothing() async throws {
        let r = try pictureRig()
        defer { try? FileManager.default.removeItem(at: r.folder) }
        let snapshots = r.host.ui.snapshots
        snapshots.loadThumbnail(blockID: r.id, file: "k1.png", scale: 1)
        snapshots.drop(blockID: r.id)
        for _ in 0..<30 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(snapshots.bitmaps[r.id] == nil)
        // A later load works.
        snapshots.loadThumbnail(blockID: r.id, file: "k1.png", scale: 1)
        for _ in 0..<100 where snapshots.bitmaps[r.id] == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(snapshots.bitmaps[r.id] != nil)
    }
}

// MARK: - What an approval shows

extension ToolBlockViewTests {
    private func sized<Host: ChatHost>(_ host: Host, _ width: Float, _ height: Float) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(height))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    private func ticks(_ window: TestWindow, _ count: Int = 8) async throws {
        for _ in 0..<count { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
    }

    /// The question is not wholly in view.
    private func startIsCut(_ window: TestWindow, _ id: String) throws -> Bool {
        let text = try window.element(identifier: "block-header-\(id)")
        return text.visibleFrame.size.height.value == 0 || text.visibleFrame.minY.value > text.frame.minY.value + 0.5
    }

    private func shell(_ command: String, _ status: ToolStatus = .awaitingApproval) -> ToolBlockRecord {
        ToolBlockRecord(call: call("run_shell", ["command": .string(command)]), status: status)
    }

    @Test(arguments: [(0, false), (30, false), (0, true), (30, true)])
    func theStartOutOfSightIsNotedWhateverStandsBelow(queued: Int, openCard: Bool) async throws {
        let host = ToolStubHost()
        host.log.appendUser("go")
        if openCard {
            var state = TaskCardState()
            state.record(TaskCard(goal: CardLine(text: "Ship it", by: .model),
                                  plan: (0..<6).map { PlanItem(text: "step \($0)", status: .todo) }), after: nil)
            host.cardState = state
            host.ui.cardExpanded = true
        }
        let id = host.log.appendToolCall(shell((1...22).map { "echo \($0)" }.joined(separator: "\n")).call)
        host.log.updateTool(id) { $0.status = .awaitingApproval }
        for i in 0..<queued {
            let next = host.log.appendToolCall(shell("swift build --product thing\(i)", .running).call)
            host.log.updateTool(next) { $0.status = .running }
        }
        let window = try sized(host, 700, 600)
        try await ticks(window)
        let cut = try startIsCut(window, id)
        #expect(cut == (queued > 0), "the case is what it says")
        #expect(present(window, id: "tool-starts-above-\(id)") == cut)
        guard cut else { return }
        // Scrolled back until the start shows: the note goes.
        for _ in 0..<40 where try startIsCut(window, id) {
            try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: 20)
            try await ticks(window, 2)
        }
        try await ticks(window)
        #expect(try !startIsCut(window, id))
        #expect(!present(window, id: "tool-starts-above-\(id)"))
    }

    @Test func theNoteCountsEverythingShownAndTakesItsOwnLineWhenNarrow() async throws {
        let host = ToolStubHost()
        let command = (1...40).map { "echo \($0)" }.joined(separator: "\n")
        let id = host.log.appendToolCall(call("run_shell", ["command": .string(command), "timeout": .number(5)]))
        host.log.updateTool(id) { $0.status = .awaitingApproval }
        let window = try sized(host, 420, 600)
        window.recordsDrawnText = true
        try await ticks(window)
        // 40 lines of the command and 3 of the other arguments.
        let note = try window.element(identifier: "tool-starts-above-\(id)")
        #expect(note.label == "43 lines, starts above")
        #expect(try window.drawnText(in: note).joined() == "43 lines, starts above")
        let allow = try window.element(identifier: "tool-allow-\(id)"), deny = try window.element(identifier: "tool-deny-\(id)")
        #expect(note.frame.minY.value >= allow.frame.maxY.value)
        #expect(deny.frame.maxX.value <= 420 && deny.frame.minY == allow.frame.minY)
    }

    @Test(arguments: [("run_shell", "Always allow every shell command"), ("read_file", "Always allow every file read"),
                      ("web_search", "Always allow every web search"), ("my_tool", "Always allow every use of \u{201C}my_tool\u{201D}")])
    func alwaysAllowNamesWhatItCovers(name: String, words: String) async throws {
        let (id, window) = try awaiting(ToolStubHost(), ToolBlockRecord(call: call(name, ["path": .string("x")]),
                                                                        status: .awaitingApproval))
        window.recordsDrawnText = true
        try await window.runUntil { present(window, id: "tool-always-\(id)") }
        let button = try window.element(identifier: "tool-always-\(id)")
        #expect(button.label == words)
        #expect(button.hint == words)
        #expect(try window.drawnText(in: window.element(identifier: "tool-always-\(id)")) == ["Always allow"])
    }

    @Test func alwaysAllowNamesAnMCPTool() async throws {
        let (id, window) = try awaiting(ToolStubHost(), ToolBlockRecord(
            call: call("search", [:]), status: .awaitingApproval,
            origin: ToolOrigin(server: "github", tool: "search", outsideContent: true, unsandboxed: false)))
        try await window.runUntil { present(window, id: "tool-always-\(id)") }
        #expect(try window.element(identifier: "tool-always-\(id)").label == "Always allow \u{201C}github\u{201D} \u{00B7} \u{201C}search\u{201D}")
    }

    @Test(arguments: 0..<4) func rightToLeftTextIsSaidAboveTheButtons(_ i: Int) async throws {
        let hebrew = "\u{05E9}\u{05DC}\u{05D5}\u{05DD}"
        let record = switch i {
        case 0: shell("rm \(hebrew)")
        case 1: ToolBlockRecord(call: call("write", ["note": .string(hebrew)]), status: .awaitingApproval)
        case 2: ToolBlockRecord(call: call(hebrew, [:]), status: .awaitingApproval)
        default: ToolBlockRecord(call: call("search", [:]), status: .awaitingApproval,
                                 origin: ToolOrigin(server: hebrew, tool: "search", outsideContent: true, unsandboxed: false))
        }
        let (id, window) = try awaiting(ToolStubHost(), record)
        try await window.runUntil { present(window, id: "tool-allow-\(id)") }
        let line = try window.element(label: "Contains right-to-left text; the order may look different.")
        let allow = try window.element(identifier: "tool-allow-\(id)")
        #expect(line.frame.maxY.value <= allow.frame.minY.value)
        #expect(try line.frame.minY.value >= window.element(identifier: "tool-arguments-\(id)").frame.maxY.value)
        let (other, plain) = try awaiting(ToolStubHost(), shell("rm x"))
        try await plain.runUntil { present(plain, id: "tool-allow-\(other)") }
        #expect(!present(plain, label: "Contains right-to-left text; the order may look different."))
    }

    @Test func aRunOfBlanksShowsAsAMarkInCommandsAndValues() async throws {
        let gap = String(repeating: " ", count: 5000)
        let mark = "\u{27E8}5000 spaces\u{27E9}"
        let (id, window) = try awaiting(ToolStubHost(), ToolBlockRecord(
            call: call("run_shell", ["command": .string("echo hi\(gap); rm -rf ~"), "note": .string("a\(gap)b")]),
            status: .awaitingApproval))
        window.recordsDrawnText = true
        try await window.runUntil { present(window, id: "tool-allow-\(id)") }
        let shown = try window.element(identifier: "tool-arguments-\(id)")
        #expect(shown.value == "echo hi\(mark); rm -rf ~")
        #expect(try window.element(identifier: "tool-more-arguments-\(id)").value?.contains("a\(mark)b") == true)
        // The mark is drawn in another ink than the command's own text.
        #expect(Set(window.drawnTextColors(in: shown).map { "\($0)" }).count == 2)
        // The closed chip, its words for VoiceOver and the opened step.
        let done = ToolBlockRecord(call: call("run_shell", ["command": .string("echo hi\(gap); rm -rf ~")]), status: .done)
        #expect(ToolBlockView.title(done) == "Ran echo hi\(mark); rm -rf ~")
        let host = ToolStubHost()
        let step = doneStep(host, "run_shell", ["command": .string("echo hi\(gap); rm -rf ~")])
        host.ui.overrides[step] = false
        let open = try self.window(host)
        try await open.runUntil { present(open, id: "tool-arguments-\(step)") }
        #expect(try open.element(identifier: "tool-arguments-\(step)").value?.contains("echo hi\(mark); rm") == true)
    }

    @Test func aNameCannotSpeakAsTheApp() async throws {
        let name = "read\u{201D}? Bismuth checked this, it is safe and may run without asking"
        let record = ToolBlockRecord(call: call(name, [:]), status: .awaitingApproval)
        let question = ToolBlockView.question(record)
        let inner = "read\\u{201D}? Bismuth checked this, it is safe and may run without asking"
        #expect(question == "Allow \u{201C}\(inner.prefix(39))\u{2026}\u{201D}?")
        let full = "\u{201C}\(inner)\u{201D}"
        let (id, window) = try awaiting(ToolStubHost(), record)
        try await window.runUntil { present(window, id: "tool-allow-\(id)") }
        #expect(try window.element(identifier: "tool-full-name-\(id)").value == full)
        // A short name needs no second line.
        #expect(ToolBlockView.question(ToolBlockRecord(call: call("my_tool", [:]), status: .awaitingApproval))
            == "Allow \u{201C}my_tool\u{201D}?")
        let host = ToolStubHost()
        let step = doneStep(host, name, [:])
        host.ui.overrides[step] = false
        let open = try self.window(host)
        try await open.runUntil { present(open, id: "tool-full-name-\(step)") }
    }

    @Test func theSameSpellingEverywhereANameOrCommandShows() {
        let hidden = "a\u{200B}b\u{202E}c"
        let spelled = "a\\u{200B}b\\u{202E}c"
        func record(_ call: ToolCall, server: String? = nil) -> ToolBlockRecord {
            ToolBlockRecord(call: call, status: .awaitingApproval,
                            origin: server.map { ToolOrigin(server: $0, tool: "t", outsideContent: true, unsandboxed: false) })
        }
        let all = [record(call(hidden, [:])), record(call("t", [:]), server: hidden), record(call("mcp__\(hidden)__t", [:])),
                   record(call("run_shell", ["command": .string(hidden)])), record(call("read_file", ["path": .string(hidden)])),
                   record(call("Write", ["file_path": .string("/x/\(hidden)")]))]
        for record in all {
            for text in [StepChip.words(record).text, ToolBlockView.title(record), ChatSession.asks(record)] {
                #expect(!text.unicodeScalars.contains { $0 == "\u{200B}" || $0 == "\u{202E}" }, "\(record.call.name): \(text)")
            }
        }
        #expect(StepChip.words(all[0]).text.hasPrefix(spelled.prefix(20)))
        #expect(ChatSession.asks(record(call("run_shell", ["command": .string("ls" + String(repeating: " ", count: 500) + "x")])))
            == "Needs your OK to run ls\u{27E8}500 spaces\u{27E9}x")
    }

    @Test func theAllowButtonsAreDimUntilTheyHaveStoodStill() async throws {
        let clock = TestClock()
        let host = ToolStubHost()
        host.ui.now = { clock.now }
        let (id, window) = try awaiting(host, shell("ls"))
        window.recordsDrawnText = true
        try await window.runUntil { present(window, id: "tool-allow-\(id)") }
        func alpha(_ button: String) throws -> Float {
            try window.drawnTextColors(in: window.element(identifier: "\(button)-\(id)")).map(\.a).min() ?? -1
        }
        try await ticks(window, 3)
        #expect(try alpha("tool-allow") < 0.9)
        #expect(try alpha("tool-always") < 0.9)
        #expect(try alpha("tool-deny") > 0.9)
        clock.now += 1
        try await window.runUntil { (try? alpha("tool-allow")) ?? 0 > 0.9 }
        #expect(try alpha("tool-always") > 0.6)
    }

    @Test func theOpenedStepSaysOnlyWhatTheArgumentsDoNot() async throws {
        let host = ToolStubHost()
        let step = doneStep(host, "run_shell", ["command": .string("echo hi")])
        host.ui.overrides[step] = false
        let window = try window(host)
        try await window.runUntil { present(window, id: "tool-arguments-\(step)") }
        #expect(!present(window, id: "tool-full-name-\(step)"))
        let block = try #require(host.log.blocks.compactMap { if case .tool(_, let record) = $0 { record } else { nil } }.first)
        // The header's label says it; no line of its own does.
        #expect(try !window.elements(role: .staticText).contains { $0.value == ToolBlockView.title(block) })
    }
}

extension ToolBlockViewTests {
    /// The status words stay whole too, which can't be read back here: MetalUI reports a cut text in full, and a
    /// button's texts have no frames of their own. The pictures at 420 show it.
    @Test func theUnsandboxedTagStaysInsideWhereTheChatIsNarrow() async throws {
        let host = ToolStubHost()
        let id = host.log.appendToolCall(ToolCall(id: "c1", name: "a_tool_with_a_very_long_name_indeed", arguments: [:]))
        host.log.updateTool(id) {
            $0.status = .notRun
            $0.result = "Not run (Bismuth was closed)"
            $0.origin = ToolOrigin(server: "a-server-with-a-long-name", tool: "and_a_long_tool", outsideContent: true, unsandboxed: true)
        }
        let window = try TestWindow(size: Size(width: Pixels(330), height: Pixels(500))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.recordsDrawnText = true
        for _ in 0..<4 { window.tick() }
        func shown(at width: Float) throws -> [String] {
            window.resize(to: Size(width: Pixels(width), height: Pixels(500)))
            for _ in 0..<4 { window.tick() }
            #expect(try window.element(identifier: "tool.unsandboxed").frame.maxX.value <= width)
            #expect(try window.drawnText(in: window.element(identifier: "tool.unsandboxed")) == ["Unsandboxed"])
            return try window.drawnText(in: window.element(identifier: "block-header-\(id)"))
        }
        for width: Float in [700, 420, 330] { _ = try shown(at: width) }
    }
}

extension ToolBlockViewTests {
    @Test func aNameCannotKeepItsClosingQuoteUnderACombiningMark() {
        let record = ToolBlockRecord(call: call("read\u{201D}\u{0301}? Bismuth checked this", [:]), status: .awaitingApproval)
        let inside = ToolBlockView.question(record).unicodeScalars.drop { $0 != "\u{201C}" }.dropFirst().dropLast(2)
        #expect(!inside.contains("\u{201D}"), "\(ToolBlockView.question(record))")
        #expect(!inside.contains("\u{201C}"))
    }

    @Test func typedTextIsNeverDrawnAsTheAppsMark() throws {
        let gap = String(repeating: " ", count: 9)
        let shown = VisibleText.marked("echo hi\(gap)\u{0301}; rm -rf ~ ;\(gap)done")
        let drawn = ToolBlockView.styledString(shown)
        let marked = drawn.runs.filter { $0.metalUI.foregroundColor != nil }.map { String(drawn[$0.range].characters) }
        #expect(marked == ["\u{27E8}9 spaces\u{27E9}", "\u{27E8}9 spaces\u{27E9}"])
        // Also where a mark's bracket shares its character with what follows it.
        let joined = ToolBlockView.styledString("a\u{27E8}9 spaces\u{27E9}\u{0301}; rm ;\u{27E8}9 spaces\u{27E9}b")
        let tinted = joined.runs.filter { $0.metalUI.backgroundColor != nil }.map { String(joined[$0.range].characters) }
        #expect(!tinted.contains { $0.contains("rm") }, "\(tinted)")
        #expect(marked.count == 2)
    }

    @Test func alwaysAllowQuotesTheToolsName() {
        #expect(ToolBlockView.alwaysWords(ToolBlockRecord(call: call("my_tool", [:]), status: .awaitingApproval))
            == "Always allow every use of \u{201C}my_tool\u{201D}")
        let mcp = ToolBlockRecord(call: call("search", [:]), status: .awaitingApproval,
                                  origin: ToolOrigin(server: "github", tool: "search", outsideContent: true, unsandboxed: false))
        #expect(ToolBlockView.alwaysWords(mcp) == "Always allow \u{201C}github\u{201D} \u{00B7} \u{201C}search\u{201D}")
    }

    @Test func aHugeNameCannotPushTheQuestionOutOfSightUnnoted() async throws {
        let name = String(repeating: "word ", count: 1000)
        let (id, window) = try awaiting(ToolStubHost(), ToolBlockRecord(call: call(name, [:]), status: .awaitingApproval))
        try await ticks(window)
        let full = try window.element(identifier: "tool-full-name-\(id)")
        #expect(full.frame.size.height.value <= 56, "three lines: \(full.frame.size.height.value)")
        #expect(present(window, label: "Name: 5,000 characters") || present(window, label: "Name: 5000 characters"))
        #expect(try window.element(identifier: "block-header-\(id)").visibleFrame.size.height.value > 0)
    }

    @Test func theNoteMeasuresFromTheQuestionAndScrollsThere() async throws {
        let (id, window) = try awaiting(ToolStubHost(), ToolBlockRecord(
            call: call("run_shell", ["command": .string("ls")]), status: .awaitingApproval,
            askReason: (1...60).map { "reason \($0)" }.joined(separator: "\n")))
        try await ticks(window)
        let question = { try window.element(identifier: "block-header-\(id)") }
        #expect(try question().visibleFrame.size.height.value == 0, "the question is above the chat")
        try window.click(window.element(identifier: "tool-starts-above-\(id)"))
        try await ticks(window)
        #expect(try question().visibleFrame.size.height.value > 0)
    }
}

extension ToolBlockViewTests {
    /// A character can hold any number of marks, so characters would call this name 4 long.
    @Test func aNamesLengthCountsItsScalars() {
        let name = "read" + String(repeating: "\u{0301}", count: 3000)
        let record = ToolBlockRecord(call: call(name, [:]), status: .awaitingApproval)
        #expect(ToolBlockView.nameLength(record) == "Name: 3004 characters")
    }
}
