import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

@MainActor
@Suite struct EngineTurnLineTests {
    private func holder(_ label: String, chat: Bool = false) -> EngineTurnLine.Holder {
        .init(id: UUID(), label: label, isChat: chat)
    }

    /// Takes the turn in a task and records the answer.
    @MainActor private final class Taker {
        var result: Bool?
        init(_ line: EngineTurnLine, _ holder: EngineTurnLine.Holder, atFront: Bool = false) {
            Task { @MainActor in self.result = await line.take(holder, atFront: atFront) }
        }
    }

    private func settle() async { for _ in 0..<5 { await Task.yield() } }

    @Test func firstInFirstOut() async {
        let line = EngineTurnLine()
        let a = holder("a"), b = holder("b"), c = holder("c")
        #expect(await line.take(a))
        let tb = Taker(line, b)
        await settle()
        let tc = Taker(line, c)
        await settle()
        #expect(line.current == a)
        #expect(line.waiting == [b, c])
        line.release(a.id)
        await settle()
        #expect(line.current == b)
        #expect(tb.result == true)
        #expect(tc.result == nil)
        line.release(b.id)
        await settle()
        #expect(line.current == c)
        #expect(tc.result == true)
        line.release(c.id)
        #expect(line.current == nil)
    }

    @Test func atFrontJumpsTheQueue() async {
        let line = EngineTurnLine()
        let a = holder("a"), b = holder("b"), chat = holder("chat", chat: true)
        _ = await line.take(a)
        _ = Taker(line, b)
        await settle()
        _ = Taker(line, chat, atFront: true)
        await settle()
        #expect(line.waiting == [chat, b])
        line.release(a.id)
        await settle()
        #expect(line.current == chat)
    }

    @Test func withdrawWhileWaitingReturnsFalse() async {
        let line = EngineTurnLine()
        let a = holder("a"), b = holder("b")
        _ = await line.take(a)
        let tb = Taker(line, b)
        await settle()
        line.withdraw(b.id)
        await settle()
        #expect(tb.result == false)
        #expect(line.waiting.isEmpty)
        #expect(line.current == a)
        line.withdraw(b.id)   // twice: nothing
        line.release(UUID())  // unknown: nothing
        #expect(line.current == a)
    }

    @Test func withdrawWhileHoldingReleases() async {
        let line = EngineTurnLine()
        let a = holder("a"), b = holder("b")
        _ = await line.take(a)
        let tb = Taker(line, b)
        await settle()
        line.withdraw(a.id)
        await settle()
        #expect(line.current == b)
        #expect(tb.result == true)
        line.release(a.id)   // already gone: the holder is untouched
        #expect(line.current == b)
    }

    @Test func noPollingWhileWaiting() async {
        let line = EngineTurnLine()
        let a = holder("a"), b = holder("b")
        _ = await line.take(a)
        let tb = Taker(line, b)
        await settle()
        #expect(tb.result == nil)
        line.release(a.id)
        // No sleep: yielding is enough for the continuation to run.
        await settle()
        #expect(tb.result == true)
    }

    @Test func waitingAPICountCountsOnlyAPIWaiters() async {
        let line = EngineTurnLine()
        _ = await line.take(holder("x"))
        _ = Taker(line, holder("api"))
        _ = Taker(line, holder("chat", chat: true))
        await settle()
        #expect(line.waitingAPICount == 1)
    }

    @Test func pausedChatResumesAtFront() async {
        let line = EngineTurnLine()
        let chat = holder("chat", chat: true), api1 = holder("api1"), api2 = holder("api2")
        _ = await line.take(chat)
        let t1 = Taker(line, api1)
        await settle()
        line.release(chat.id)               // the chat pauses on an approval
        await settle()
        #expect(line.current == api1)
        let t2 = Taker(line, api2)
        await settle()
        let resumed = Taker(line, chat, atFront: true)   // approved
        await settle()
        #expect(line.waiting == [chat, api2])
        line.release(api1.id)
        await settle()
        #expect(line.current == chat)
        #expect(resumed.result == true)
        #expect(t1.result == true)
        #expect(t2.result == nil)
    }

    @Test func cancelledTakeLeavesTheLine() async {
        let line = EngineTurnLine()
        let a = holder("a"), b = holder("b")
        _ = await line.take(a)
        let task = Task { @MainActor in await line.take(b) }
        await settle()
        #expect(line.waiting == [b])
        task.cancel()
        #expect(await task.value == false)
        #expect(line.waiting.isEmpty)
        #expect(line.current == a)
        // Already cancelled before it starts: never queues.
        let early = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await line.take(holder("c"))
        }
        #expect(await early.value == false)
        #expect(line.waiting.isEmpty)
    }

    @Test func cancelAfterGrantKeepsTheTurn() async {
        let line = EngineTurnLine()
        let a = holder("a"), b = holder("b"), c = holder("c")
        _ = await line.take(a)
        let tb = Task { @MainActor in await line.take(b) }
        let tc = Taker(line, c)
        await settle()
        line.release(a.id)   // grants b; no suspension before the cancel, so the cancel hop has not run
        tb.cancel()
        await settle()       // the hop runs now
        #expect(await tb.value == true)
        #expect(line.current == b)
        #expect(tc.result == nil)
        line.release(b.id)
        await settle()
        #expect(line.current == c)
        #expect(tc.result == true)
    }

    @Test func chatAndAPITakeTurns() async throws {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-turn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = folder.appendingPathComponent("params.jsonl")
        try await withFixture(script: ["tokens": ["Hello", " world"], "delayMs": 30, "recordParamsTo": record.path]) { f in
            func generates() -> Int {
                ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").count
            }
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            let codex = EngineTurnLine.Holder(id: UUID(), label: "Codex", isChat: false)
            #expect(await f.app.turnLine.take(codex))
            session.send("hi")
            #expect(await waitUntil { session.waitingFor == "Codex" })
            // The API-like generate runs while the chat waits: the chat has not reached the engine.
            let params = GenerateParams(requestID: "api-1", messages: [WireMessage(role: "user", content: "api")],
                                        sampling: Sampling(temperature: 0.7, topP: 0.9, topK: 40, minP: 0), thinking: false)
            let stream = await f.app.engine.generate(params)
            for try await _ in stream {}
            #expect(generates() == 1)
            #expect(session.waitingFor == "Codex")
            f.app.turnLine.release(codex.id)
            #expect(await waitUntil { session.isGenerating == false })
            #expect(generates() == 2)
            #expect(session.waitingFor == nil)
            #expect(f.app.turnLine.current == nil)
        }
    }

    @Test func aPickWaitingBehindAnAPIRequestNeverLoadsDuringShutdown() async throws {
        try await withFixture(script: ["tokens": ["x"]]) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            let codex = EngineTurnLine.Holder(id: UUID(), label: "Codex", isChat: false)
            #expect(await f.app.turnLine.take(codex))
            let pick = Task { await f.app.select(model: small) }
            #expect(await waitUntil { f.app.pickWaitingFor == "Codex" })
            let quit = Task { await f.app.shutdown() }
            #expect(await waitUntil { f.app.isShuttingDown })
            f.app.turnLine.release(codex.id)
            await pick.value
            await quit.value
            #expect(f.app.loadHistory.isEmpty, "no load request reached the engine")
            #expect(await f.engine.state == .stopped, "no helper was spawned")
            #expect(f.app.pickWaitingFor == nil)
            #expect(f.app.turnLine.current == nil)
        }
    }

    @Test func aSupersededPickLeavesTheLineAndNeverTakesTheTurn() async throws {
        let roomy = MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)
        try await withFixture(script: ["tokens": ["x"]], budget: roomy) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), medium = try f.model(AppFixture.medium)
            let codex = EngineTurnLine.Holder(id: UUID(), label: "Codex", isChat: false)
            #expect(await f.app.turnLine.take(codex))
            let first = Task { await f.app.select(model: small) }
            #expect(await waitUntil { f.app.turnLine.waiting.count == 1 })
            let second = Task { await f.app.select(model: medium) }
            // The first pick left the line at once; only the newer one waits.
            await first.value
            #expect(f.app.turnLine.waiting.count == 1)
            #expect(f.app.pickWaitingFor == "Codex")
            f.app.turnLine.release(codex.id)
            await second.value
            #expect(f.app.loadHistory == [medium.id], "the superseded pick never loaded")
            #expect(f.app.pickWaitingFor == nil)
            #expect(f.app.turnLine.current == nil)
        }
    }
}
