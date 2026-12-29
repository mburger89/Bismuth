@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Answers at once, except call number `holdAt`, which waits until `release()`.
private final class HoldTool: BismuthTool, @unchecked Sendable {
    let spec = ToolSpec(name: "list_directory", description: "stub", parameters: .object(["type": .string("object")]),
                        isReadOnly: true, group: .files, choosesTarget: false)
    let holdAt: Int
    private let lock = NSLock()
    private var count = 0
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false

    init(holdAt: Int) { self.holdAt = holdAt }

    var calls: Int { lock.withLock { count } }

    func release() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { waiting = nil }
            return waiting
        }
        waiter?.resume()
    }

    func targetURL(for call: ToolCall) async -> URL? { nil }

    func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        let hold = lock.withLock { () -> Bool in count += 1; return count == holdAt && !released }
        if hold {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if released { return true }
                    waiting = c
                    return false
                }
                if resumeNow { c.resume() }
            }
        }
        return ToolOutput(text: "ok")
    }
}

private let call = "<tool_call>\n{\"name\":\"list_directory\",\"arguments\":{}}\n</tool_call>"
/// A reply that streams for about a second, one token at a time.
private let slowReply = [String](repeating: "x", count: 40)

@MainActor
@Suite struct SteerTests {
    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let folder: URL
        let paramsFile: URL
        let tool: HoldTool

        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }

        var generates: Int {
            guard let text = try? String(contentsOf: paramsFile, encoding: .utf8) else { return 0 }
            return text.split(separator: "\n").count
        }

        var records: [ToolBlockRecord] {
            session.log.blocks.compactMap { if case .tool(_, let r) = $0 { r } else { nil } }
        }

        var users: [(id: String, text: String)] {
            session.log.blocks.compactMap { if case .user(let id, let text, _) = $0 { (id, text) } else { nil } }
        }

        var userTexts: [String] { users.map(\.text) }

        var notices: [String] {
            session.log.blocks.compactMap { if case .notice(_, _, let t) = $0 { t } else { nil } }
        }

        var texts: [String] {
            session.log.blocks.compactMap { if case .assistantText(_, let t, _) = $0 { t } else { nil } }
        }

        func done() async -> Bool { await waitUntil(timeout: .seconds(30)) { !session.isGenerating } }
    }

    private func rig(replies: [[String]], holdAt: Int = 0, level: PermissionLevel = .fullAccess, limit: Int? = nil) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-steer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = folder.appendingPathComponent("params.jsonl")
        let tool = HoldTool(holdAt: holdAt)
        let f = try AppFixture(script: ["replies": replies, "delayMs": 25, "recordParamsTo": record.path],
                               tools: ToolRegistry(tools: [tool]))
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var settings = await f.permissions.settings
            if let limit { settings.maxToolSteps = limit }
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            let session = try #require(f.app.current)
            session.permissionLevel = level
            return Rig(f: f, session: session, folder: folder, paramsFile: record, tool: tool)
        } catch {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Sends `text` and waits until the reply has started streaming text.
    private func sendAndStream(_ r: Rig, _ text: String = "first") async {
        r.session.send(text)
        _ = await waitUntil { r.session.log.blocks.contains { if case .assistantText = $0 { true } else { false } } }
    }

    @Test func steerDuringStreamingCutsWithoutStoppedNotice() async throws {
        let r = try await rig(replies: [slowReply, ["ok"]])
        defer { await r.finish() }
        await sendAndStream(r)
        let id = try #require(r.session.submit("steer me", images: []).queuedID)
        #expect(r.session.steerQueued(id) == .steering)
        #expect(await r.done())
        #expect(r.userTexts == ["first", "steer me"])
        #expect(r.session.log.steeredUserIDs == [r.users[1].id])
        let blocks = r.session.log.blocks
        #expect(blocks.count == 4)
        if case .assistantText(_, let partial, _) = blocks[1] { #expect(!partial.isEmpty && partial.count < 40) } else { Issue.record("no partial text") }
        #expect(r.texts.last == "ok")
        #expect(!r.notices.contains("Stopped."))
        #expect(r.session.lastStopOrigin == nil)
        #expect(r.session.queue.isEmpty)
    }

    @Test func steerDuringToolLetsItFinishAndSkipsLaterCalls() async throws {
        let r = try await rig(replies: [[call, call], ["done"]], holdAt: 1)
        defer { await r.finish() }
        r.session.send("first")
        #expect(await waitUntil { r.tool.calls == 1 })
        let id = try #require(r.session.submit("steer me", images: []).queuedID)
        #expect(r.session.steerQueued(id) == .steering)
        r.tool.release()
        #expect(await r.done())
        #expect(r.tool.calls == 1)
        #expect(r.records.map(\.status) == [.done, .notRun])
        #expect(r.records[0].result == "ok")
        #expect(r.records[1].result == "Not run.")
        #expect(r.userTexts == ["first", "steer me"])
        #expect(r.session.log.steeredUserIDs.count == 1)
    }

    @Test func steerDuringApprovalDeclinesAndSkipsLater() async throws {
        let r = try await rig(replies: [[call, call], ["done"]], holdAt: 0, level: .askFirst)
        defer { await r.finish() }
        r.session.send("first")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        let id = try #require(r.session.submit("steer me", images: []).queuedID)
        #expect(r.session.steerQueued(id) == .steering)
        #expect(await r.done())
        #expect(r.tool.calls == 0)
        #expect(r.records.map(\.status) == [.denied, .notRun])
        #expect(r.records[0].result == ToolTurn.denied)
        #expect(r.session.approvals.isEmpty)
        #expect(r.userTexts == ["first", "steer me"])
        #expect(r.session.log.steeredUserIDs.count == 1)
    }

    @Test func twoSteersJoinInSteerOrder() async throws {
        let r = try await rig(replies: [slowReply, ["ok"]])
        defer { await r.finish() }
        await sendAndStream(r)
        let a = try #require(r.session.submit("a", images: []).queuedID)
        let b = try #require(r.session.submit("b", images: []).queuedID)
        #expect(r.session.steerQueued(b) == .steering)
        #expect(r.session.steerQueued(a) == .steering)
        #expect(await r.done())
        #expect(r.userTexts == ["first", "b\n\na"])
    }

    @Test func steerWhileParamsAreBuiltStartsNoReplyBeforeIt() async throws {
        let r = try await rig(replies: [["ok"], ["more"]])
        defer { await r.finish() }
        r.session.paramsDelay = .milliseconds(300)
        r.session.send("first")
        // The request id is chosen before the parameters are built, and the delay holds the generate back.
        #expect(await waitUntil { r.session.requestID != nil })
        let id = try #require(r.session.submit("steer me", images: []).queuedID)
        #expect(r.session.steerQueued(id) == .steering)
        #expect(await r.done())
        #expect(r.userTexts == ["first", "steer me"])
        #expect(r.session.log.steeredUserIDs.count == 1)
        // The first reply never started: the engine saw one generate, and no answer sits before the steering message.
        #expect(r.generates == 1)
        #expect(r.texts == ["ok"])
        #expect(r.session.log.blocks.count == 3)
        if case .user = r.session.log.blocks[1] {} else { Issue.record("the steering message is not right after the first") }
        #expect(!r.notices.contains("Stopped."))
    }

    @Test func steerCutOfAStepWithCallsRunsNone() async throws {
        let r = try await rig(replies: [[call] + slowReply, ["done"]])
        defer { await r.finish() }
        r.session.send("first")
        #expect(await waitUntil { r.records.count == 1 })
        let id = try #require(r.session.submit("steer me", images: []).queuedID)
        #expect(r.session.steerQueued(id) == .steering)
        #expect(await r.done())
        #expect(r.tool.calls == 0)
        #expect(r.records.map(\.status) == [.notRun])
        #expect(r.records[0].result == "Not run.")
        #expect(r.userTexts == ["first", "steer me"])
    }

    @Test func steerBeforeApprovalOpensDeclinesTheCall() async throws {
        let r = try await rig(replies: [[call, call], ["done"]], level: .askFirst)
        defer { await r.finish() }
        // The steer lands after the policy decided to ask and before the prompt is registered.
        var steered = false
        r.session.beforeApproval = { [weak session = r.session] in
            guard !steered, let session else { return }
            steered = true
            if let id = session.submit("steer me", images: []).queuedID { _ = session.steerQueued(id) }
        }
        r.session.send("first")
        #expect(await r.done())
        #expect(steered)
        #expect(r.tool.calls == 0)
        #expect(r.records.map(\.status) == [.denied, .notRun])
        #expect(r.session.approvals.isEmpty)
        #expect(r.userTexts == ["first", "steer me"])
        #expect(r.session.log.steeredUserIDs.count == 1)
    }

    @Test func steerCutAtTheStepLimitRunsNoMoreSteps() async throws {
        let r = try await rig(replies: [slowReply, ["ok"]], limit: 1)
        defer { await r.finish() }
        await sendAndStream(r)
        let id = try #require(r.session.submit("steer me", images: []).queuedID)
        #expect(r.session.steerQueued(id) == .steering)
        _ = await waitUntil(timeout: .seconds(30)) { !r.session.isGenerating && r.userTexts.count == 2 }
        #expect(await r.done())
        #expect(r.notices.contains(ToolTurn.stepCapNotice(1)))
        // The steering message waited and went after the run, as an ordinary message: one generate each.
        #expect(r.userTexts == ["first", "steer me"])
        #expect(r.session.log.steeredUserIDs.isEmpty)
        #expect(r.generates == 2)
    }

    @Test func steerBeforeTheEngineKnowsTheRequestStillCuts() async throws {
        let r = try await rig(replies: [slowReply, ["ok"]])
        defer { await r.finish() }
        var steered = false
        r.session.beforeGenerate = { [weak session = r.session] in
            guard !steered, let session else { return }
            steered = true
            if let id = session.submit("steer me", images: []).queuedID { _ = session.steerQueued(id) }
        }
        r.session.send("first")
        #expect(await r.done())
        #expect(steered)
        #expect(r.userTexts == ["first", "steer me"])
        if let partial = r.texts.first { #expect(partial.count < 40) }
        #expect(!r.notices.contains("Stopped."))
    }

    @Test func steerUsesAStepAgainstTheLimit() async throws {
        let r = try await rig(replies: [[call]], holdAt: 1, limit: 3)
        defer { await r.finish() }
        r.session.send("first")
        #expect(await waitUntil { r.tool.calls == 1 })
        let id = try #require(r.session.submit("steer me", images: []).queuedID)
        #expect(r.session.steerQueued(id) == .steering)
        r.tool.release()
        #expect(await r.done())
        #expect(r.generates == 3)
        #expect(r.notices.last == ToolTurn.stepCapNotice(3))
        #expect(r.userTexts == ["first", "steer me"])
    }

    @Test func toolCountThisRunIgnoresSteer() async throws {
        let r = try await rig(replies: [[call], [call], ["done"]], holdAt: 1)
        defer { await r.finish() }
        r.session.send("first")
        #expect(await waitUntil { r.tool.calls == 1 })
        let id = try #require(r.session.submit("steer me", images: []).queuedID)
        #expect(r.session.steerQueued(id) == .steering)
        r.tool.release()
        #expect(await r.done())
        #expect(r.records.count == 2)
        #expect(r.session.toolCallsThisRun == 2)
    }

    @Test func goalSeedIgnoresSteer() async throws {
        let r = try await rig(replies: [slowReply, [call], ["done"]])
        defer { await r.finish() }
        await sendAndStream(r, "write the report")
        let id = try #require(r.session.submit("something else entirely", images: []).queuedID)
        #expect(r.session.steerQueued(id) == .steering)
        #expect(await r.done())
        #expect(r.records.count == 1)
        #expect(r.session.cardState.current.goal?.text == TaskCard.goalText(fromRequest: "write the report"))
    }

    @Test func rerunAfterSteerRerunsFromSteer() async throws {
        let r = try await rig(replies: [slowReply, ["ok"]])
        defer { await r.finish() }
        await sendAndStream(r)
        let id = try #require(r.session.submit("steer me", images: []).queuedID)
        #expect(r.session.steerQueued(id) == .steering)
        #expect(await r.done())
        let steerID = r.users[1].id
        r.session.rerunLast()
        #expect(await r.done())
        #expect(r.userTexts == ["first", "steer me"])
        #expect(r.users[1].id == steerID)
        #expect(r.texts.count == 2)
    }

    @Test func steerOfMissingItemIsGone() async throws {
        let r = try await rig(replies: [slowReply])
        defer { await r.finish() }
        await sendAndStream(r)
        #expect(r.session.steerQueued("nope") == .gone)
        r.session.stop()
        #expect(await r.done())
    }

    @Test func stopRightAfterSteerReturnsItAndSendsAfter() async throws {
        let r = try await rig(replies: [slowReply, ["ok"]])
        defer { await r.finish() }
        await sendAndStream(r)
        let a = try #require(r.session.submit("a", images: []).queuedID)
        _ = r.session.submit("b", images: [])
        #expect(r.session.steerQueued(a) == .steering)
        r.session.stop()
        _ = await waitUntil(timeout: .seconds(30)) { !r.session.isGenerating && r.userTexts.count == 2 }
        #expect(await r.done())
        #expect(r.notices.contains("Stopped."))
        #expect(r.userTexts == ["first", "a\n\nb"])
        #expect(r.session.log.steeredUserIDs.isEmpty)
        #expect(r.session.queue.isEmpty)
    }

    @Test func stepLimitWithPendingSteerSendsAfter() async throws {
        let r = try await rig(replies: [[call], ["done"]], holdAt: 1, limit: 1)
        defer { await r.finish() }
        r.session.send("first")
        #expect(await waitUntil { r.tool.calls == 1 })
        let id = try #require(r.session.submit("steer me", images: []).queuedID)
        #expect(r.session.steerQueued(id) == .steering)
        r.tool.release()
        _ = await waitUntil(timeout: .seconds(30)) { !r.session.isGenerating && r.userTexts.count == 2 }
        #expect(await r.done())
        #expect(r.notices.contains(ToolTurn.stepCapNotice(1)))
        #expect(r.userTexts == ["first", "steer me"])
        #expect(r.session.log.steeredUserIDs.isEmpty)
    }
}

private extension SubmitOutcome {
    var queuedID: String? { if case .queued(let id) = self { id } else { nil } }
}
