@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private func callText(_ name: String) -> String {
    "<tool_call>\n{\"name\":\"\(name)\",\"arguments\":{}}\n</tool_call>"
}

/// A chat with a tool turn over the fake engine, which reports the prompt sizes a test asks for and holds a read-ahead for
/// `prefillMs` unless it is cancelled.
@MainActor
@Suite struct ReadAheadTests {
    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let folder: URL

        var paramsFile: URL { folder.appendingPathComponent("params.jsonl") }
        var cancelsFile: URL { folder.appendingPathComponent("cancels.jsonl") }

        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }

        var all: [GenerateParams] {
            guard let text = try? String(contentsOf: paramsFile, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(GenerateParams.self, from: Data($0.utf8)) }
        }
        var reads: [GenerateParams] { all.filter { $0.prefillOnly == true } }
        var real: [GenerateParams] { all.filter { $0.prefillOnly != true } }
        var cancelCount: Int {
            guard let text = try? String(contentsOf: cancelsFile, encoding: .utf8) else { return 0 }
            return text.split(separator: "\n").count
        }
        var chatFile: Data? { try? Data(contentsOf: f.root.appendingPathComponent("chats/\(session.id.uuidString).json")) }
    }

    private func tempFolder() -> URL {
        let url = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-ra-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func rig(replies: [[String]] = [[callText("read_file")], ["done"]], promptTokens: [Int] = [3_000, 3_200],
                     prefillMs: Int = 4_000, extra: [String: Any] = [:], mlx: Bool = false,
                     model: String = AppFixture.small) async throws -> Rig {
        let folder = tempFolder()
        var script: [String: Any] = ["replies": replies, "delayMs": 1, "reportPromptTokens": promptTokens,
                                     "recordParamsTo": folder.appendingPathComponent("params.jsonl").path,
                                     "recordCancelsTo": folder.appendingPathComponent("cancels.jsonl").path,
                                     "prefillMs": prefillMs]
        for (key, value) in extra { script[key] = value }
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let f = try AppFixture(script: script, tools: ToolRegistry(tools: [stub]), mlxModels: mlx, mlxEngine: mlx)
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(model))
            var settings = await f.permissions.settings
            settings.scopes.readable.append(folder.path)
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            let session = try #require(f.app.current)
            session.permissionLevel = .fullAccess
            return Rig(f: f, session: session, folder: folder)
        } catch {
            await f.tearDown()
            throw error
        }
    }

    private func idle(_ r: Rig) async { _ = await waitUntil { !r.session.isGenerating } }

    private func settleNothing() async { try? await Task.sleep(for: .milliseconds(400)) }

    // MARK: When it reads

    @Test func oneReadAfterAToolTurn() async throws {
        let r = try await rig()
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.reads.count == 1 })
        let read = try #require(r.reads.first)
        let real = r.real
        #expect(real.count == 2)
        // The same builder as a real turn: the history, then the placeholder message and card.
        #expect(read.messages.last?.role == "user")
        #expect(read.messages.last?.content == ReadAhead.placeholderMessage)
        #expect(read.taskCard == ReadAhead.placeholderCard)
        #expect(read.tools?.map(\.name) == real.last?.tools?.map(\.name))
        #expect(read.thinking == real.last?.thinking)
        #expect(read.messages.dropLast().last?.role == "assistant")   // the finished answer is in the history it reads
        #expect(r.f.app.readAheadStarted == 1)
        await settleNothing()
        #expect(r.reads.count == 1)   // one per finished reply
    }

    @Test func noReadAfterAPlainReply() async throws {
        let r = try await rig(replies: [["just text"]], promptTokens: [3_000])
        defer { await r.finish() }
        r.session.send("hi")
        await idle(r)
        await settleNothing()
        #expect(r.reads.isEmpty)
    }

    @Test func noReadInAShortChat() async throws {
        let r = try await rig(promptTokens: [400, 500])
        defer { await r.finish() }
        r.session.send("go")
        await idle(r)
        await settleNothing()
        #expect(r.reads.isEmpty)
    }

    @Test func noReadForTheMLXEngine() async throws {
        let r = try await rig(mlx: true, model: AppFixture.tinyMLX)
        defer { await r.finish() }
        r.session.send("go")
        await idle(r)
        await settleNothing()
        #expect(r.reads.isEmpty)
    }

    @Test func noReadWithAQueuedMessage() async throws {
        let r = try await rig(replies: [[callText("read_file")], ["done"], ["second"]])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.session.isGenerating })
        _ = r.session.submit("and then this", images: [], by: .window)   // queued behind the running reply
        await idle(r)
        #expect(await waitUntil { r.real.count >= 3 })
        await idle(r)
        await settleNothing()
        #expect(r.reads.isEmpty)
    }

    @Test func noReadInLowPowerMode() async throws {
        let r = try await rig()
        defer { await r.finish() }
        r.f.app.isLowPowerMode = { true }
        r.session.send("go")
        await idle(r)
        await settleNothing()
        #expect(r.reads.isEmpty)
    }

    @Test func noReadWhenTheMacRunsHot() async throws {
        let r = try await rig()
        defer { await r.finish() }
        r.f.app.thermalState = { .serious }
        r.session.send("go")
        await idle(r)
        await settleNothing()
        #expect(r.reads.isEmpty)
    }

    @Test func noReadOnBatteryIsNotAReasonToSkip() async throws {
        // Battery power is allowed: only Low Power Mode matters, and the app asks nothing else.
        let r = try await rig()
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.reads.count == 1 })
    }

    @Test func noReadWhenTheNextTurnWouldCompact() async throws {
        let probe = try await rig()
        let length = probe.f.app.imageContextLength
        await probe.finish()
        #expect(length > 0)
        // The second generate reports a prompt that fills the window.
        let full = try await rig(promptTokens: [3_000, length])
        defer { await full.finish() }
        full.session.send("go")
        await idle(full)
        await settleNothing()
        #expect(full.reads.isEmpty)
    }

    @Test func noReadAfterAStoppedReply() async throws {
        let r = try await rig(replies: [[callText("read_file")], ["a", "b", "c", "d", "e"]], extra: ["delayMs": 100])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.real.count == 2 })
        r.session.stop()
        await idle(r)
        await settleNothing()
        #expect(r.reads.isEmpty)
    }

    // MARK: Yielding

    @Test func aSendDuringAReadStopsItAndGoesAheadAtOnce() async throws {
        let r = try await rig(replies: [[callText("read_file")], ["done"], ["next answer"]])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.reads.count == 1 })
        let started = ContinuousClock.now
        r.session.send("and now?")
        #expect(await waitUntil { r.real.count == 3 })
        let waited = started.duration(to: .now)
        #expect(waited < .seconds(3))   // the fake engine stops at once; the limit leaves room for a loaded test machine
        #expect(r.cancelCount == 1)
        await idle(r)
        #expect(r.session.texts.last == "next answer")
        #expect(r.reads.count == 1, "no retry after a stop")
    }

    @Test func aModelSwitchDuringAReadStopsItFirst() async throws {
        let roomy = MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)
        let folder = tempFolder()
        let script: [String: Any] = ["replies": [[callText("read_file")], ["done"]], "delayMs": 1, "reportPromptTokens": [3_000, 3_200],
                                     "recordParamsTo": folder.appendingPathComponent("params.jsonl").path,
                                     "recordCancelsTo": folder.appendingPathComponent("cancels.jsonl").path, "prefillMs": 8_000]
        let f = try AppFixture(script: script, budget: roomy, tools: ToolRegistry(tools: [StubTool(name: "read_file", group: .files, readOnly: true)]))
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.permissionLevel = .fullAccess
            session.send("go")
            let r = Rig(f: f, session: session, folder: folder)
            #expect(await waitUntil { r.reads.count == 1 })
            let started = ContinuousClock.now
            await f.app.select(model: try f.model(AppFixture.medium))
            #expect(started.duration(to: .now) < .seconds(5))
            #expect(r.cancelCount == 1)
            #expect(f.app.loadedModelID == (try f.model(AppFixture.medium)).id)
            #expect(f.app.turnLine.current == nil)
        } catch {
            await f.tearDown()
            throw error
        }
        await f.tearDown()
    }

    @Test func anAPIRequestDuringAReadWaitsOnlyForItToStop() async throws {
        let r = try await rig()
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.reads.count == 1 })
        let api = EngineTurnLine.Holder(id: UUID(), label: "Codex", isChat: false)
        let started = ContinuousClock.now
        let got = await r.f.app.turnLine.take(api)
        #expect(got)
        #expect(started.duration(to: .now) < .seconds(1.5))
        #expect(r.cancelCount == 1)
        #expect(r.f.app.turnLine.current == api)
        r.f.app.turnLine.release(api.id)
    }

    @Test func aCompactionDuringAReadStopsItFirst() async throws {
        let r = try await rig(extra: ["summaryTokens": ["Summary."]])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.reads.count == 1 })
        #expect(r.session.compact(hint: nil) == nil)
        #expect(await waitUntil { r.cancelCount == 1 })
        await idle(r)
        #expect(await waitUntil { r.f.app.turnLine.current == nil && !r.f.app.readAheadRunning })
    }

    @Test func quitDuringAReadIsBounded() async throws {
        let r = try await rig(prefillMs: 60_000, extra: ["ignoreCancel": true])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.reads.count == 1 })
        let started = ContinuousClock.now
        await r.f.app.shutdown()
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(!r.f.app.readAheadRunning)
    }

    @Test func lowPowerModeTurningOnDuringAReadStopsIt() async throws {
        let r = try await rig()
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.reads.count == 1 })
        r.f.app.isLowPowerMode = { true }
        r.f.app.lowPowerModeChanged()
        #expect(await waitUntil { !r.f.app.readAheadRunning })
        #expect(r.cancelCount == 1)
        await settleNothing()
        #expect(r.reads.count == 1, "no retry")
    }

    // MARK: What it must not touch

    @Test func theReadIsInvisibleAndNoOneWaitsForIt() async throws {
        let r = try await rig()
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.reads.count == 1 })
        #expect(r.f.app.readAheadRunning)
        #expect(!r.session.isGenerating)
        #expect(r.session.waitingFor == nil)
        #expect(r.f.app.turnLine.waiting.isEmpty)
        #expect(r.f.app.turnLine.waitingAPICount == 0)
        #expect(r.f.app.activeReplies == 0)
        #expect(r.f.app.runningChatIDs.isEmpty)
    }

    @Test func theChatItsFileAndItsFiguresAreTheSameAfterARead() async throws {
        let r = try await rig(prefillMs: 150)
        defer { await r.finish() }
        r.session.send("go")
        await idle(r)
        await r.f.app.flushSaves()
        let fileBefore = r.chatFile
        let blocksBefore = r.session.log.blocks.map(\.id)
        let usedBefore = r.session.contextUsed
        let percentBefore = r.session.contextPercent
        let speedBefore = r.session.replySpeed
        let baselineBefore = r.session.promptBaseline?.baseline
        #expect(await waitUntil { r.reads.count == 1 })
        #expect(await waitUntil { !r.f.app.readAheadRunning })
        await r.f.app.flushSaves()
        #expect(r.chatFile == fileBefore)
        #expect(r.session.log.blocks.map(\.id) == blocksBefore)
        #expect(r.session.contextUsed == usedBefore)
        #expect(r.session.contextPercent == percentBefore)
        #expect(r.session.replySpeed == speedBefore)
        #expect(r.session.promptBaseline?.baseline == baselineBefore)
        #expect(r.f.app.imageCosts.isEmpty)
    }

    @Test func theNextRealRequestIsTheSameWithOrWithoutARead() async throws {
        let with = try await rig(replies: [[callText("read_file")], ["done"], ["next"]], prefillMs: 100)
        defer { await with.finish() }
        let without = try await rig(replies: [[callText("read_file")], ["done"], ["next"]])
        defer { await without.finish() }
        without.f.app.isLowPowerMode = { true }
        for r in [with, without] {
            r.session.send("go")
            await idle(r)
        }
        #expect(await waitUntil { with.reads.count == 1 })
        #expect(await waitUntil { !with.f.app.readAheadRunning })
        for r in [with, without] {
            r.session.send("again")
            #expect(await waitUntil { r.real.count == 3 })
            await idle(r)
        }
        let a = try #require(with.real.last), b = try #require(without.real.last)
        #expect(a.messages.map(\.role) == b.messages.map(\.role))
        #expect(a.messages.map(\.content) == b.messages.map(\.content))
        #expect(a.tools?.map(\.name) == b.tools?.map(\.name))
        #expect(a.taskCard == b.taskCard)
        #expect(a.thinking == b.thinking)
        #expect(a.preserveThinking == b.preserveThinking)
        #expect(a.prefillOnly == nil && b.prefillOnly == nil)
        #expect(without.reads.isEmpty)
    }

    @Test func aFailedReadIsIgnored() async throws {
        let r = try await rig(replies: [[callText("read_file")], ["done"], ["fine"]], extra: ["failPrefill": true])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await waitUntil { r.reads.count == 1 })
        #expect(await waitUntil { !r.f.app.readAheadRunning })
        #expect(!r.session.log.blocks.contains { if case .notice = $0 { true } else { false } })
        #expect(r.f.app.turnLine.current == nil)
        r.session.send("again")
        #expect(await waitUntil { r.real.count == 3 })
        await idle(r)
        #expect(r.session.texts.last == "fine")
    }

    @Test func theReadHoldsNoSleepAssertion() async throws {
        let r = try await rig()
        defer { await r.finish() }
        let backend = FakeSleepBackend()
        r.f.app.sleepGuard = SleepGuard(backend: backend)
        r.session.send("go")
        #expect(await waitUntil { r.reads.count == 1 })
        await idle(r)
        #expect(backend.held == 0)
    }
}

extension ChatSession {
    fileprivate var texts: [String] {
        log.blocks.compactMap { if case .assistantText(_, let t, _) = $0 { t } else { nil } }
    }
}
