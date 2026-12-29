@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// A tool that records its calls and answers with fixed text.
final class StubTool: BismuthTool, @unchecked Sendable {
    let spec: ToolSpec
    let answer: String
    private let lock = NSLock()
    private var recorded: [ToolCall] = []

    init(name: String, group: ToolGroup, readOnly: Bool, answer: String = "ok", choosesTarget: Bool = false) {
        spec = ToolSpec(name: name, description: "stub", parameters: .object(["type": .string("object")]),
                        isReadOnly: readOnly, group: group, choosesTarget: choosesTarget)
        self.answer = answer
    }

    var calls: [ToolCall] { lock.withLock { recorded } }

    func targetURL(for call: ToolCall) async -> URL? {
        call.arguments["url"]?.stringValue.flatMap { URL(string: $0) }
    }

    func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        lock.withLock { recorded.append(call) }
        return ToolOutput(text: answer)
    }
}

private func callText(_ name: String, _ arguments: [String: Any] = [:]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

/// A fresh temp folder (a real path, so scope checks match).
private func tempFolder() -> URL {
    let url = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("bismuth-tt-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func readFileCall(_ path: String) throws -> String { try callText("read_file", ["path": path]) }

@MainActor
@Suite struct ToolTurnTests {
    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let paramsFile: URL
        let folder: URL

        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: paramsFile)
            try? FileManager.default.removeItem(at: folder)
        }

        var records: [ToolBlockRecord] {
            session.log.blocks.compactMap { if case .tool(_, let r) = $0 { r } else { nil } }
        }

        var toolIDs: [String] {
            session.log.blocks.compactMap { if case .tool(let id, _) = $0 { id } else { nil } }
        }

        var params: [GenerateParams] {
            guard let text = try? String(contentsOf: paramsFile, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(GenerateParams.self, from: Data($0.utf8)) }
        }

        var texts: [String] {
            session.log.blocks.compactMap { if case .assistantText(_, let t, _) = $0 { t } else { nil } }
        }

        var notices: [String] {
            session.log.blocks.compactMap { if case .notice(_, _, let t) = $0 { t } else { nil } }
        }
    }

    /// A fixture whose engine replays `replies` and records each generate's params.
    private func rig(replies: [[String]], tools: [any BismuthTool], level: PermissionLevel,
                     rules: [String: ToolRule] = [:], folder: URL = tempFolder()) async throws -> Rig {
        let record = folder.appendingPathComponent("params.jsonl")
        let f = try AppFixture(script: ["replies": replies, "delayMs": 1, "recordParamsTo": record.path],
                               tools: ToolRegistry(tools: tools))
        let session: ChatSession
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var settings = await f.permissions.settings
            settings.rules = rules
            settings.scopes.readable.append(folder.path)
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            session = try #require(f.app.current)
            session.permissionLevel = level
        } catch {
            await f.tearDown()
            throw error
        }
        return Rig(f: f, session: session, paramsFile: record, folder: folder)
    }

    @Test func toolCallRunsThenModelAnswers() async throws {
        let folder = tempFolder()
        try "hi".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let r = try await rig(replies: [[readFileCall(folder.appendingPathComponent("a.txt").path)], ["The file says hi."]],
                              tools: [ReadFileTool()], level: .fullAccess, folder: folder)
        defer { await r.finish() }
        await r.f.send("read it")
        let blocks = r.session.log.blocks
        #expect(blocks.count == 3)
        #expect(r.records.first?.status == .done)
        #expect(r.records.first?.result?.contains("hi") == true)
        #expect(r.texts == ["The file says hi."])
        let sent = r.params
        #expect(sent.count == 2)
        #expect(sent.last?.messages.contains { $0.role == "tool" } == true)
        #expect(sent.first?.tools?.map(\.name) == ["read_file", "task_update"])
        #expect(sent.first?.toolGrammar == true)
    }

    @Test func askFirstWaitsThenRunsOnApprove() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [[callText("read_file")], ["done"]], tools: [stub], level: .askFirst)
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        #expect(stub.calls.isEmpty)
        r.session.approve(r.toolIDs[0], always: false)
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(r.records.first?.status == .done)
        #expect(stub.calls.count == 1)
        #expect(await r.f.permissions.settings.rules.isEmpty)
    }

    @Test func stopRightAfterSendWhileAnotherHoldsTheLineReturnsPromptly() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let holder = EngineTurnLine.Holder(id: UUID(), label: "api", isChat: false)
            #expect(await f.app.turnLine.take(holder))
            let b = try #require(f.app.current)
            b.send("x")
            b.stop()   // same main-actor turn: before the run reaches the line
            #expect(await waitUntil(timeout: .seconds(1)) { !b.isGenerating })
            #expect(f.app.turnLine.waiting.isEmpty)
            f.app.turnLine.release(holder.id)
        }
    }

    @Test func stopDuringAToolCallDoesNotQueueBehindTheHolder() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [[callText("read_file")], ["done"]], tools: [stub], level: .askFirst)
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        let api = EngineTurnLine.Holder(id: UUID(), label: "api", isChat: false)
        #expect(await r.f.app.turnLine.take(api))
        r.session.stop()   // the paused chat is stopped; it must not queue for the engine
        #expect(await waitUntil(timeout: .seconds(1)) { !r.session.isGenerating })
        #expect(r.f.app.turnLine.waiting.isEmpty)
        r.f.app.turnLine.release(api.id)
    }

    @Test func approvedChatResumesBeforeAQueuedAPIRequest() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [[callText("read_file")], ["done"]], tools: [stub], level: .askFirst)
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        let line = r.f.app.turnLine
        #expect(line.current == nil)   // paused: the turn is released
        let api1 = EngineTurnLine.Holder(id: UUID(), label: "api1", isChat: false)
        let api2 = EngineTurnLine.Holder(id: UUID(), label: "api2", isChat: false)
        #expect(await line.take(api1))
        var api2Got = false
        var generatesWhenApi2Got = -1
        Task { @MainActor in
            api2Got = await line.take(api2)
            generatesWhenApi2Got = r.params.count
        }
        #expect(await waitUntil { line.waiting.contains(api2) })
        r.session.approve(r.toolIDs[0], always: false)
        #expect(await waitUntil { stub.calls.count == 1 && line.waiting.first?.isChat == true })
        #expect(line.waiting.map(\.label) == ["Chat", "api2"])
        #expect(r.params.count == 1)
        line.release(api1.id)
        #expect(await waitUntil { r.params.count == 2 })   // the chat generated before api2 had its turn
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(await waitUntil { line.current == api2 && api2Got })   // api2 gets the turn once the chat is done
        #expect(generatesWhenApi2Got == 2)   // and only after the chat's generate
        line.release(api2.id)
    }

    @Test func theMacStaysAwakeThroughAnApprovalWaitAndIsReleasedAfterTheRun() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [[callText("read_file")], ["done"]], tools: [stub], level: .askFirst)
        defer { await r.finish() }
        let backend = FakeSleepBackend()
        let clock = ManualClock()
        r.f.app.sleepGuard = SleepGuard(backend: backend, approvalCap: .seconds(7200), clock: clock)
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        #expect(r.f.app.sleepGuard.isHeld)
        #expect(await waitUntil { clock.sleeperCount == 1 })
        r.session.approve(r.toolIDs[0], always: false)
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(!r.f.app.sleepGuard.isHeld)
        #expect(backend.held == 0 && backend.acquired == 1)
        #expect(clock.sleeperCount == 0)
    }

    @Test func stopDuringAnApprovalWaitReleasesTheMac() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [[callText("read_file")], ["done"]], tools: [stub], level: .askFirst)
        defer { await r.finish() }
        let backend = FakeSleepBackend()
        r.f.app.sleepGuard = SleepGuard(backend: backend, clock: ManualClock())
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        r.session.stop()
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(!r.f.app.sleepGuard.isHeld)
        #expect(backend.held == 0)
    }

    @Test func approveAlwaysWritesRule() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [[callText("read_file")], ["done"]], tools: [stub], level: .askFirst)
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        r.session.approve(r.toolIDs[0], always: true)
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(await r.f.permissions.settings.rules["read_file"] == .always)
    }

    @Test func denyFeedsDenialToModel() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [[callText("read_file")], ["ok then"]], tools: [stub], level: .askFirst)
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        r.session.deny(r.toolIDs[0])
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(r.records.first?.status == .denied)
        #expect(stub.calls.isEmpty)
        #expect(r.params.last?.messages.last { $0.role == "tool" }?.content == "The user denied this tool call.")
    }

    @Test func chatOnlySendsNoTools() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [["plain"]], tools: [stub], level: .chatOnly)
        defer { await r.finish() }
        await r.f.send("hello")
        #expect(r.params.count == 1)
        #expect(r.params.first?.tools == nil)
        #expect(r.params.first?.toolGrammar == nil)
        #expect(r.texts == ["plain"])
    }

    @Test func taintAsksForShellAfterWebEvenIfAlways() async throws {
        let web = StubTool(name: "web_search", group: .web, readOnly: true)
        let shell = StubTool(name: "run_shell", group: .shell, readOnly: false)
        let r = try await rig(replies: [[callText("web_search")], [callText("run_shell")], ["done"]], tools: [web, shell],
                              level: .trusted, rules: ["run_shell": .always])
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.count == 2 && r.records[1].status == .awaitingApproval })
        #expect(r.records[0].status == .done)
        #expect(r.records[1].askReason == "Asking because this reply read web content.")
        #expect(shell.calls.isEmpty)
        r.session.deny(r.toolIDs[1])
        #expect(await waitUntil { !r.session.isGenerating })
    }

    @Test func newTurnIsUntainted() async throws {
        // A chat with no web blocks: the second message starts clean.
        let read = StubTool(name: "read_file", group: .files, readOnly: true)
        let shell = StubTool(name: "run_shell", group: .shell, readOnly: false)
        let r = try await rig(replies: [[callText("read_file")], ["read it"], [callText("run_shell")], ["ran it"]],
                              tools: [read, shell], level: .trusted, rules: ["run_shell": .always])
        defer { await r.finish() }
        await r.f.send("look")
        #expect(read.calls.count == 1)
        await r.f.send("now run")
        #expect(shell.calls.count == 1)
        #expect(r.records.map(\.status) == [.done, .done])
    }

    @Test func chatWithoutWebIsNotTainted() async throws {
        let shell = StubTool(name: "run_shell", group: .shell, readOnly: false)
        let r = try await rig(replies: [[callText("run_shell")], ["ran it"]], tools: [shell], level: .trusted,
                              rules: ["run_shell": .always])
        defer { await r.finish() }
        await r.f.send("run")
        #expect(shell.calls.count == 1)
        #expect(r.records.first?.askReason == nil)
    }

    @Test func taintCarriesAcrossMessagesAfterWeb() async throws {
        let web = StubTool(name: "web_search", group: .web, readOnly: true)
        let shell = StubTool(name: "run_shell", group: .shell, readOnly: false)
        let r = try await rig(replies: [[callText("web_search")], ["read it"], [callText("run_shell")], ["ran it"]],
                              tools: [web, shell], level: .trusted, rules: ["run_shell": .always])
        defer { await r.finish() }
        await r.f.send("search")
        #expect(web.calls.count == 1)
        r.f.app.current?.send("now run")
        #expect(await waitUntil { r.records.count == 2 && r.records[1].status == .awaitingApproval })
        #expect(r.records[1].askReason == "Asking because this reply read web content.")
        #expect(shell.calls.isEmpty)
        r.session.deny(r.toolIDs[1])
        #expect(await waitUntil { !r.session.isGenerating })
    }

    private func openAsk(url: String, level: PermissionLevel, rules: [String: ToolRule] = ["web_open": .always]) async throws -> (String?, Int) {
        let open = StubTool(name: "web_open", group: .web, readOnly: true, choosesTarget: true)
        let r = try await rig(replies: [[callText("web_open", ["url": url])], ["done"]], tools: [open], level: level,
                              rules: rules)
        r.f.app.current?.send("go")
        _ = await waitUntil(timeout: .seconds(60)) { r.records.first.map { $0.status != .running } ?? false }
        let reason = r.records.first?.askReason
        if r.records.first?.status == .awaitingApproval { r.session.deny(r.toolIDs[0]) }
        _ = await waitUntil { !r.session.isGenerating }
        let count = open.calls.count
        await r.finish()
        return (reason, count)
    }

    private static let localReason = "Asking because this opens an address on your Mac or local network."

    @Test func localhostAsks() async throws {
        let (reason, ran) = try await openAsk(url: "http://localhost:8080/x", level: .trusted)
        #expect(reason == Self.localReason && ran == 0)
    }

    @Test func routerIPAsks() async throws {
        let (reason, ran) = try await openAsk(url: "http://192.168.1.1/", level: .trusted)
        #expect(reason == Self.localReason && ran == 0)
    }

    @Test func dotLocalAsks() async throws {
        let (reason, ran) = try await openAsk(url: "http://printer.local/", level: .trusted)
        #expect(reason == Self.localReason && ran == 0)
    }

    @Test func publicHostRuns() async throws {
        let (reason, ran) = try await openAsk(url: "http://93.184.216.34/", level: .trusted)
        #expect(reason == nil && ran == 1)
    }

    @Test func fullAccessOpensLocal() async throws {
        let (reason, ran) = try await openAsk(url: "http://192.168.1.1/", level: .fullAccess, rules: [:])
        #expect(reason == nil && ran == 1)
    }

    @Test func malformedRetriedOnceThenNotice() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let bad = "<tool_call>{nope</tool_call>"
        let r = try await rig(replies: [[bad], [bad]], tools: [stub], level: .fullAccess)
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.records.count == 1)
        #expect(r.records.first?.status == .failed)
        #expect(r.records.first?.result?.hasPrefix("Error: couldn't read that tool call (") == true)
        #expect(r.records.first?.result?.hasSuffix("). Call the tool again with valid arguments.") == true)
        #expect(r.notices.last?.hasPrefix("The model kept writing tool calls Bismuth couldn't read: ") == true)
        #expect(r.params.count == 2)
    }

    @Test func malformedThenValidContinues() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [["<tool_call>{nope</tool_call>"], [callText("read_file")], ["fine"]], tools: [stub],
                              level: .fullAccess)
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.records.map(\.status) == [.failed, .done])
        #expect(r.texts == ["fine"])
        let ids = r.records.map(\.call.id)
        #expect(Set(ids).count == ids.count)
    }

    @Test func callInsideThinkingNeverRuns() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let reply = try "<think>I could \(callText("read_file"))</think>Done."
        let r = try await rig(replies: [[reply]], tools: [stub], level: .fullAccess)
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.records.isEmpty)
        #expect(stub.calls.isEmpty)
        #expect(r.texts == ["Done."])
    }

    @Test func stopWhileAwaitingApproval() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [[callText("read_file")], ["never"]], tools: [stub], level: .askFirst)
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        r.session.stop()
        #expect(await waitUntil(timeout: .seconds(1)) { !r.session.isGenerating })
        #expect(r.records.first?.status == .stopped)
        #expect(stub.calls.isEmpty)
        #expect(r.params.count == 1)
    }

    /// Where the shell tool reported its process group and run marker.
    private final class SpawnBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (Int32, String)?
        func set(_ pid: Int32, _ marker: String) { lock.withLock { value = (pid, marker) } }
        var spawned: (pgid: Int32, marker: String)? { lock.withLock { value } }
    }

    @Test func stopWhileShellRunsKillsIt() async throws {
        let box = SpawnBox()
        let shell = ShellTool(onSpawn: { pid, marker in box.set(pid, marker) })
        let r = try await rig(replies: [[callText("run_shell", ["command": "sleep 100 & sleep 100"])], ["never"]],
                              tools: [shell], level: .fullAccess)
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { box.spawned != nil })
        let (pgid, marker) = try #require(box.spawned)
        #expect(kill(-pgid, 0) == 0)
        r.session.stop()
        #expect(await waitUntil(timeout: .seconds(10)) { !r.session.isGenerating })
        #expect(r.records.first?.status == .stopped)
        #expect(kill(-pgid, 0) == -1 && errno == ESRCH)
        #expect(ProcessSweep.find(marker: marker).isEmpty)
    }

    @Test(arguments: [false, true]) func approveThenStopNeverRuns(always: Bool) async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [[callText("read_file")], ["never"]], tools: [stub], level: .askFirst)
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        r.session.approve(r.toolIDs[0], always: always)
        r.session.stop()
        #expect(await waitUntil(timeout: .seconds(5)) { !r.session.isGenerating })
        #expect(r.records.first?.status == .stopped)
        #expect(stub.calls.isEmpty)
        #expect(r.params.count == 1)
    }

    @Test func policyDenyIsSentWithItsOwnReason() async throws {
        let a = StubTool(name: "read_file", group: .files, readOnly: true)
        let b = StubTool(name: "list_directory", group: .files, readOnly: true)
        let r = try await rig(replies: [[callText("read_file") + callText("list_directory")], ["done"]], tools: [a, b],
                              level: .askFirst)
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        // The user rules the second tool out while the first waits.
        var settings = await r.f.permissions.settings
        settings.rules["list_directory"] = .never
        try await r.f.permissions.update(settings)
        await r.f.app.reloadPermissions()
        r.session.approve(r.toolIDs[0], always: false)
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(r.records.map(\.status) == [.done, .denied])
        let tools = r.params.last?.messages.filter { $0.role == "tool" }.map(\.content)
        #expect(tools == ["ok", "Blocked by your rule for list_directory."])
    }

    @Test func unreadableCallKeepsStreamOrder() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [["<tool_call>{nope</tool_call>" + callText("read_file")], ["fine"]], tools: [stub],
                              level: .fullAccess)
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.records.map(\.status) == [.failed, .done])
    }

    @Test func stopWhileWaitingForTheEngineReturnsTheComposer() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            // Another chat's reply holds the engine.
            let other = EngineTurnLine.Holder(id: UUID(), label: "Other chat", isChat: true)
            #expect(await f.app.turnLine.take(other))
            let b = try #require(f.app.current)
            b.send("waits")
            try await Task.sleep(for: .milliseconds(200))
            #expect(b.isGenerating)
            #expect(b.log.blocks.count == 1, "nothing was generated while the engine was held")
            b.stop()
            #expect(await waitUntil(timeout: .seconds(1)) { !b.isGenerating })
            f.app.turnLine.release(other.id)
        }
    }

    @Test func reopenedChatShowsNotRun() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let r = try await rig(replies: [["next"]], tools: [stub], level: .askFirst)
        defer { await r.finish() }
        // A chat saved while a call waited for approval.
        let call = ToolCall(id: "call-1", name: "read_file", arguments: [:])
        let saved = ChatBlock.tool(id: "k2", record: ToolBlockRecord(call: call, status: .awaitingApproval))
        var record = ChatRecord(blocks: [StoredBlock(.user(id: "u1", text: "go")), StoredBlock(saved)])
        record.permissionLevel = .askFirst
        try await r.f.chats.save(record)
        await r.f.app.open(record.id)
        let reopened = try #require(r.f.app.current)
        #expect(reopened.id == record.id)
        let tool = reopened.log.blocks.compactMap { b -> ToolBlockRecord? in if case .tool(_, let t) = b { t } else { nil } }.first
        #expect(tool?.status == .notRun)
        #expect(tool?.result == "Not run (Bismuth was closed)")
        #expect(reopened.permissionLevel == .askFirst)
        // A new message works, and the model is told the call did not run.
        await r.f.send("next")
        #expect(r.params.count == 1)
        let message = r.params.first?.messages.first { $0.role == "tool" }
        #expect(message?.content == "Not run.")
        #expect(message?.toolCallID == "call-1")
        #expect(reopened.log.blocks.contains { if case .assistantText(_, "next", _) = $0 { true } else { false } })
    }

    // MARK: - P14 (D): the repeat-read note

    @Test func repeatedReadOfAnUnchangedFileGetsTheNote() async throws {
        let folder = tempFolder()
        let file = folder.appendingPathComponent("a.txt")
        try "line one\nline two\n".write(to: file, atomically: true, encoding: .utf8)
        let path = file.path
        let r = try await rig(replies: [[readFileCall(path)], [readFileCall(path)],
                                        [callText("read_file", ["path": path, "offset": 2])], ["done"],
                                        [readFileCall(path)], ["done"], [readFileCall(path)], ["done"]],
                              tools: [ReadFileTool()], level: .fullAccess, folder: folder)
        defer { await r.finish() }
        await r.f.send("read it twice")
        let note = "[Bismuth: you already read this file at step 1, and it hasn't changed.]"
        #expect(r.records.map(\.status) == [.done, .done, .done])
        #expect(r.records[0].result == "line one\nline two\n")
        // The content is still there, after the note; the model is sent the same text the block stores.
        #expect(r.records[1].result == note + "\nline one\nline two\n")
        #expect(r.params.last?.messages.contains { $0.role == "tool" && $0.content.hasPrefix(note) } == true)
        // The earlier reads returned the whole file, so another range of it is a repeat too; the newest whole read is named.
        #expect(r.records[2].result == "[Bismuth: you already read this file at step 2, and it hasn't changed.]\nline two\n")
        // The fact's size leaves the note out.
        #expect(TaskFacts.facts(from: r.session.log.blocks, covering: nil).map(\.chars) == [18, 18, 9])

        // A changed file is read afresh, and the next read names that newer step.
        try "line one\nline two\nline three\n".write(to: file, atomically: true, encoding: .utf8)
        await r.f.send("read it again")
        #expect(r.records[3].result?.hasPrefix("[Bismuth:") == false)
        await r.f.send("and again")
        #expect(r.records[4].result?.hasPrefix("[Bismuth: you already read this file at step 4, and it hasn't changed.]\n") == true)
    }

    @Test func failedReadsGetNoNoteAndCountForNothing() async throws {
        let folder = tempFolder()
        let file = folder.appendingPathComponent("a.txt")
        let path = file.path
        let r = try await rig(replies: [[readFileCall(path)], ["missing"], [readFileCall(path)], [readFileCall(path)], ["done"],
                                        [readFileCall(path)], ["gone"]],
                              tools: [ReadFileTool()], level: .fullAccess, folder: folder)
        defer { await r.finish() }
        // A read of a file that isn't there fails, and gives the later reads nothing to repeat.
        await r.f.send("read it")
        #expect(r.records[0].status == .failed)
        try "text".write(to: file, atomically: true, encoding: .utf8)
        await r.f.send("now read it twice")
        #expect(r.records[1].result == "text")
        #expect(r.records[2].result == "[Bismuth: you already read this file at step 2, and it hasn't changed.]\ntext")
        // A failed read after a good one gets no note either: the error is all it says.
        try FileManager.default.removeItem(at: file)
        await r.f.send("and again")
        #expect(r.records[3].status == .failed)
        #expect(r.records[3].result?.hasPrefix("[Bismuth:") == false)
    }

    @Test func partialReadsRepeatOnlyForTheSameRange() async throws {
        let folder = tempFolder()
        let file = folder.appendingPathComponent("a.txt")
        try "one\ntwo\nthree\n".write(to: file, atomically: true, encoding: .utf8)
        let path = file.path
        let r = try await rig(replies: [[callText("read_file", ["path": path, "limit": 1])],
                                        [callText("read_file", ["path": path, "offset": 2, "limit": 1])],
                                        [callText("read_file", ["path": path, "limit": 1])], ["done"]],
                              tools: [ReadFileTool()], level: .fullAccess, folder: folder)
        defer { await r.finish() }
        await r.f.send("read it a line at a time")
        #expect(r.records.map(\.status) == [.done, .done, .done])
        // A part of the file is not the whole: the next part is new, the same part again is a repeat.
        #expect(r.records[0].result?.hasPrefix("one\n[… 2 more lines. Call read_file with offset 2.]") == true)
        #expect(r.records[1].result?.hasPrefix("[Bismuth:") == false)
        #expect(r.records[2].result?.hasPrefix("[Bismuth: you already read this file at step 1, and it hasn't changed.]\none") == true)
    }

    @Test func repeatReadNoteForgetsReadsNoLongerInTheChat() async throws {
        let folder = tempFolder()
        let file = folder.appendingPathComponent("a.txt")
        try "text".write(to: file, atomically: true, encoding: .utf8)
        let r = try await rig(replies: [[readFileCall(file.path)], ["done"], [readFileCall(file.path)], ["done"]],
                              tools: [ReadFileTool()], level: .fullAccess, folder: folder)
        defer { await r.finish() }
        await r.f.send("read it")
        let first = try #require(r.session.log.blocks.first { if case .user = $0 { true } else { false } })
        // Editing the first message drops the earlier read, so the new one gets no note.
        r.session.edit(first.id, newText: "read it, please")
        #expect(await waitUntil { !r.session.isGenerating && r.records.count == 1 && r.records[0].status == .done })
        #expect(r.records[0].result == "text")
    }
}
