@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private func callText(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

/// A reply that says a word before it calls, as models do: the planner finds the start of each reply from its text.
private let read = "Reading the notes.\n" + callText("read_file", ["path": "notes.txt"])
private let loopGuard = "This step doesn't fit in the context even after compacting. Raise the context length or start a new chat."
private let summaryWords = ["The user asked for the notes to be read.", " Several were read and nothing was wrong."]

/// The file every read returns (cut to the length a test asks for, at most 6,000 characters).
private let fixture = String(String(repeating: "abcdefghi ", count: 600).prefix(6_000))

@MainActor
@Suite struct CompactionTurnTests {
    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let paramsFile: URL

        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: paramsFile.deletingLastPathComponent())
        }

        var blocks: [ChatBlock] { session.log.blocks }

        var compactions: [CompactionRecord] {
            blocks.compactMap { if case .compaction(_, let record) = $0 { record } else { nil } }
        }

        var notices: [String] {
            blocks.compactMap { if case .notice(_, _, let text) = $0 { text } else { nil } }
        }

        var assistantTexts: [String] {
            blocks.compactMap { if case .assistantText(_, let text, _) = $0 { text } else { nil } }
        }

        var toolCount: Int { blocks.filter { if case .tool = $0 { true } else { false } }.count }

        var params: [GenerateParams] {
            guard let text = try? String(contentsOf: paramsFile, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(GenerateParams.self, from: Data($0.utf8)) }
        }

        var summaryRequests: [GenerateParams] {
            params.filter { $0.messages.first?.content.hasPrefix("You summarise earlier work") == true }
        }

        var mainRequests: [GenerateParams] {
            // The read of the next prompt (`prefillOnly`) is not a step of the run.
            params.filter { $0.messages.first?.content.hasPrefix("You summarise earlier work") != true && $0.prefillOnly != true }
        }
    }

    /// The fake engine at a 4,096-token context. Every `read_file` returns the 4,000-character fixture. Summary requests are
    /// answered from `summary` (and take no entry of `replies`).
    private func rig(replies: [[String]], summary: [String]? = summaryWords, stopReasons: [String] = [], delayMs: Int = 1,
                     contextLength: Int = 4_096, maxSteps: Int? = nil, over: Int = 0, fixtureChars: Int = 3_800,
                     summaryFailFrom: Int? = nil) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-cmp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = folder.appendingPathComponent("params.jsonl")
        var script: [String: Any] = ["replies": replies, "delayMs": delayMs, "recordParamsTo": record.path]
        if let summary { script["summaryTokens"] = summary }
        if !stopReasons.isEmpty { script["replyStopReasons"] = stopReasons }
        if over > 0 { script["contextFullOverTokens"] = over }
        if let summaryFailFrom { script["summaryFailFrom"] = summaryFailFrom }
        let tool = StubTool(name: "read_file", group: .files, readOnly: true, answer: String(fixture.prefix(fixtureChars)))
        let f = try AppFixture(script: script, tools: ToolRegistry(tools: [tool]))
        let session: ChatSession
        do {
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            var model = f.app.modelSettings(for: small)
            model.contextLength = contextLength
            f.app.updateByHand(model, for: small)
            await f.app.select(model: small)
            var settings = await f.permissions.settings
            settings.rules = ["read_file": .always]
            if let maxSteps { settings.maxToolSteps = maxSteps }
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            session = try #require(f.app.current)
            session.permissionLevel = .trusted
        } catch {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return Rig(f: f, session: session, paramsFile: record)
    }

    private func reads(_ count: Int, then rest: [[String]] = [["All done."]]) -> [[String]] {
        // Each read carries its own number, so no two calls are identical (the loop guard would skip and pause a repeated one).
        (1...).prefix(count).map { ["Reading the notes.\n" + callText("read_file", ["path": "notes.txt", "n": $0])] } + rest
    }

    // MARK: - Compacting between steps

    @Test func compactsBeforeStepThatWouldOverflow() async throws {
        let r = try await rig(replies: reads(4))
        defer { await r.finish() }
        await r.f.send("go")
        let record = try #require(r.compactions.first)
        #expect(r.compactions.count == 1)
        #expect(record.trigger == .auto)
        #expect(!record.summarySkipped)
        #expect(record.summary == summaryWords.joined())
        #expect(record.coveredSteps == 3)
        #expect(r.assistantTexts.last == "All done.")

        // Four steps, then the summary request, then the step that carried on.
        #expect(r.summaryRequests.count == 1)
        let summary = try #require(r.summaryRequests.first)
        #expect(summary.tools == nil)
        #expect(summary.thinking == false)
        #expect(summary.taskCard == nil)
        #expect(summary.requestID.hasSuffix("-c1") || summary.requestID.contains("-c"))

        let next = try #require(r.mainRequests.last)
        let sent = next.messages.filter { $0.role != "system" }
        #expect(sent.first?.role == "user" && sent.first?.content == "go")
        #expect(sent.count >= 3)
        #expect(sent[1].content.hasPrefix("[Summary of earlier work in this chat and on this request so far"))
        #expect(sent[1].content.contains(summaryWords.joined()))
        #expect(sent.last?.role == "tool")
    }

    @Test func summaryRequestCarriesAFactThatWasOnlyInTheThinking() async throws {
        // Each reply thinks a code word and says nothing about it; the files themselves hold no code word.
        let replies = (1...4).map { ["<think>I found code word NEBULA-\($0).</think>Reading the notes.\n"
                                      + callText("read_file", ["path": "notes.txt", "n": $0])] } + [["All done."]]
        let r = try await rig(replies: replies)
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.compactions.count == 1)
        let covered = try #require(r.blocks.compactMap { block -> String? in
            if case .thinking(_, let text) = block, text.contains("NEBULA-1") { text } else { nil }
        }.first)
        #expect(covered.contains("NEBULA-1"))
        let summary = try #require(r.summaryRequests.first)
        let user = try #require(summary.messages.last { $0.role == "user" }).content
        #expect(user.contains("Model's notes: I found code word NEBULA-1."))
        #expect(user.contains("Model's notes: I found code word NEBULA-2."))
        // Only the summary input changed: thinking does not ride along in the chat requests after the compaction.
        let next = try #require(r.mainRequests.last)
        #expect(!next.messages.contains { $0.content.contains("NEBULA-1") || ($0.reasoningContent ?? "").contains("NEBULA-1") })
    }

    @Test func longRunCompactsAndFinishes() async throws {
        let update = callText("task_update", ["goal": "Audit the notes",
                                              "plan": [["text": "read the notes", "status": "doing"],
                                                       ["text": "write the report", "status": "todo"]]])
        let r = try await rig(replies: [[update]] + reads(12, then: [["Final answer."]]))
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.compactions.count >= 3)
        #expect(!r.notices.contains(loopGuard))
        #expect(r.assistantTexts.last == "Final answer.")
        #expect(r.toolCount == 13)
        // After each compaction the card still carries the goal and the open items.
        let after = r.mainRequests.filter { $0.messages.contains { $0.content.hasPrefix("[Summary of earlier work") } }
        #expect(after.count >= 3)
        for params in after {
            let card = try #require(params.taskCard)
            #expect(card.contains("Goal: Audit the notes"))
            #expect(card.contains("[>] read the notes"))
            #expect(card.contains("[ ] write the report"))
        }
    }

    @Test func longRunOfToolOnlyRepliesCompactsAndFinishes() async throws {
        // Replies that are only a call, as small models write them: no text before any of them.
        let r = try await rig(replies: (1...12).map { [callText("read_file", ["path": "notes.txt", "n": $0])] } + [["Final answer."]])
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.compactions.count >= 3)
        #expect(!r.notices.contains(loopGuard))
        #expect(r.assistantTexts.last == "Final answer.")
        #expect(r.toolCount == 12)
    }

    @Test func recallOfferedFromTheFirstStepAfterCompaction() async throws {
        let r = try await rig(replies: reads(8))
        defer { await r.finish() }
        await r.f.send("go")
        let main = r.mainRequests
        let first = try #require(main.firstIndex { $0.messages.contains { $0.content.hasPrefix("[Summary of earlier work") } })
        let after = main[first...].map { ($0.tools ?? []).map(\.name) }
        #expect(after.count >= 2)
        #expect(after[0].contains("recall"))
        #expect(Set(after.map { $0 }).count == 1)
        #expect(!main[..<first].contains { ($0.tools ?? []).contains { $0.name == "recall" } })
    }

    @Test func stopCancelsAQueuedManualCompaction() async throws {
        let r = try await rig(replies: reads(3))
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.session.compact(hint: nil) == nil)
        r.session.stop()
        _ = await waitUntil { !r.session.isGenerating }
        #expect(r.compactions.isEmpty)
        await r.f.send("again")
        #expect(!r.compactions.contains { $0.trigger == .manual })
    }

    @Test func specSizeRunAt8KCompactsAndFinishes() async throws {
        let update = callText("task_update", ["goal": "Audit the notes",
                                              "plan": [["text": "read the notes", "status": "doing"],
                                                       ["text": "write the report", "status": "todo"]]])
        let r = try await rig(replies: [[update]] + reads(12, then: [["Final answer."]]), contextLength: 8_192, fixtureChars: 5_600)
        defer { await r.finish() }
        await r.f.send("go")
        // 13 steps of 1,400-token results at 8K: the fake engine's count is smaller than the estimate's margins, so it
        // compacts about every 4 to 5 steps here (every 2 to 3 with real tool definitions); never more than one per step.
        #expect(r.compactions.count >= 2 && r.compactions.count <= 13)
        #expect(!r.notices.contains(loopGuard))
        #expect(r.assistantTexts.last == "Final answer.")
        let after = r.mainRequests.filter { $0.messages.contains { $0.content.hasPrefix("[Summary of earlier work") } }
        #expect(after.count >= 3)
        for params in after {
            let card = try #require(params.taskCard)
            #expect(card.contains("Goal: Audit the notes"))
            #expect(card.contains("[>] read the notes"))
            #expect(card.contains("[ ] write the report"))
        }
    }

    @Test func summaryFailureUsesStandIn() async throws {
        let r = try await rig(replies: reads(4), summary: [])
        defer { await r.finish() }
        await r.f.send("go")
        let record = try #require(r.compactions.first)
        #expect(record.summarySkipped)
        #expect(record.summary == SummaryRequest.standIn)
        #expect(r.assistantTexts.last == "All done.")
    }

    @Test func failedSecondSummaryKeepsTheFirstOne() async throws {
        let r = try await rig(replies: reads(12), summaryFailFrom: 1)
        defer { await r.finish() }
        await r.f.send("go")
        let records = r.compactions
        #expect(records.count >= 2)
        let first = try #require(records.first)
        #expect(!first.summarySkipped)
        #expect(first.summary == summaryWords.joined())
        let second = try #require(records.dropFirst().first)
        #expect(second.summarySkipped)
        #expect(second.summary == summaryWords.joined() + "\n\n" + SummaryRequest.standIn)
        // A third failure keeps the same text and adds no second stand-in.
        if let third = records.dropFirst(2).first { #expect(third.summary == second.summary) }
        // The prompt that follows the failed compaction still carries the first summary's results.
        let afterSecond = r.mainRequests.filter { $0.messages.contains { $0.content.contains(SummaryRequest.standIn) } }
        let carried = try #require(afterSecond.first)
        let message = try #require(carried.messages.first { $0.content.hasPrefix("[Summary of earlier work") })
        #expect(message.content.contains(summaryWords.joined()))
        #expect(r.assistantTexts.last == "All done.")
    }

    @Test func stopDuringCompactionLeavesChat() async throws {
        // A slow summary: 80 tokens at 25 ms each.
        let r = try await rig(replies: reads(4), summary: Array(repeating: "word ", count: 80), delayMs: 25)
        defer { await r.finish() }
        let session = r.session
        session.send("go")
        let started = await waitUntil(timeout: .seconds(20)) { session.isCompacting }
        #expect(started)
        let before = r.blocks
        session.stop()
        _ = await waitUntil { !session.isGenerating }
        #expect(!session.isCompacting)
        #expect(r.compactions.isEmpty)
        let after = r.blocks
        #expect(Array(after.prefix(before.count)) == before)
        #expect(after.count == before.count + 1)
        #expect(r.notices.last == "Stopped.")

        // A new send works.
        await r.f.app.flushSaves()
        session.send("again")
        _ = await waitUntil(timeout: .seconds(20)) { !session.isGenerating }
        #expect(r.assistantTexts.last == "All done.")
        #expect(r.compactions.count == 1)
    }

    @Test func modelSwitchDuringCompactionSaysTheModelChanged() async throws {
        let r = try await rig(replies: reads(4), summary: Array(repeating: "word ", count: 80), delayMs: 25)
        defer { await r.finish() }
        let session = r.session
        session.send("go")
        #expect(await waitUntil(timeout: .seconds(20)) { session.isCompacting })
        await r.f.app.select(model: try r.f.model(AppFixture.medium))
        #expect(!session.isGenerating)
        #expect(r.compactions.isEmpty)
        #expect(r.notices.last == "Stopped: the model changed.")
        #expect(!r.notices.contains("Stopped."))
    }

    // MARK: - contextFull

    @Test func contextFullCompactsAndRetriesOnce() async throws {
        // The engine says full at 2,500 prompt tokens, before the app's own estimate would compact.
        let r = try await rig(replies: reads(4), maxSteps: 5, over: 3_100)
        defer { await r.finish() }
        await r.f.send("go")
        let record = try #require(r.compactions.first)
        #expect(r.compactions.count == 1)
        #expect(record.trigger == .contextFull)
        #expect(!r.notices.contains { $0.hasPrefix("The conversation is longer than this model's context") })
        #expect(r.assistantTexts.last == "All done.")
        // The retry did not count: five steps' limit, and the answer still arrived with no step-limit notice.
        #expect(!r.notices.contains { $0.hasPrefix("Stopped after") })
    }

    @Test func secondContextFullShowsNotice() async throws {
        let r = try await rig(replies: reads(5), stopReasons: ["", "", "", "contextFull", "contextFull"])
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.compactions.count == 1)
        #expect(r.compactions.first?.trigger == .contextFull)
        #expect(r.notices.contains { $0.hasPrefix("The conversation is longer than this model's context") })
        #expect(!r.notices.contains(loopGuard))
        // One generate for the first full reply, one for the retry; nothing after.
        #expect(r.mainRequests.count == 5)
    }

    // MARK: - Loop guard

    @Test func oversizedRequestStopsWithNotice() async throws {
        let r = try await rig(replies: [[read], ["Fine."], ["Never sent."]])
        await r.f.send("first")
        #expect(r.compactions.isEmpty)
        let sentBefore = r.params.count
        await r.f.send(String(repeating: "x", count: 20_000))
        #expect(r.notices.last == loopGuard)
        #expect(r.summaryRequests.count <= 1)
        // No generate after the summary: the run ended.
        #expect(r.params.count <= sentBefore + 1)
        #expect(!r.session.isGenerating)
        await r.finish()

        // A fresh chat with nothing to compact fails the same way, with no summary request at all.
        let fresh = try await rig(replies: [["Never sent."]])
        await fresh.f.send(String(repeating: "x", count: 20_000))
        #expect(fresh.notices.last == loopGuard)
        #expect(fresh.params.isEmpty)
        await fresh.finish()
    }

    @Test func twoCompactionsWithoutStepStops() async throws {
        // The estimate compacts before step five; step five still comes back full, and a second compaction would follow
        // the first with no step completed between them.
        let r = try await rig(replies: reads(5), stopReasons: ["", "", "", "", "contextFull"])
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.compactions.count == 1)
        #expect(r.notices.last == loopGuard)
        #expect(!r.session.isGenerating)
    }

    // MARK: - /compact

    @Test func manualCompactBetweenRuns() async throws {
        let r = try await rig(replies: reads(3))
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.compactions.isEmpty)
        let line = r.session.compact(hint: "the file names")
        #expect(line == nil)
        #expect(r.session.isGenerating)
        _ = await waitUntil { !r.session.isGenerating }
        let record = try #require(r.compactions.first)
        #expect(record.trigger == .manual)
        #expect(record.hint == "the file names")
        #expect(r.summaryRequests.first?.messages.first?.content.contains("Focus on: the file names") == true)
        #expect(r.notices.contains("Nothing to compact yet.") == false)
    }

    @Test func manualCompactDuringRunIsQueued() async throws {
        do {
            let r = try await rig(replies: reads(4), delayMs: 40)
            defer { await r.finish() }
            let session = r.session
            session.send("go")
            _ = await waitUntil { r.toolCount >= 3 || !session.isGenerating }
            #expect(session.isGenerating)
            #expect(session.compact(hint: "queued") == nil)
            _ = await waitUntil(timeout: .seconds(20)) { !session.isGenerating }
            let record = try #require(r.compactions.first)
            #expect(record.trigger == .manual)
            #expect(record.hint == "queued")
            // It ran before the next generate: the step after it carries the summary.
            #expect(r.mainRequests.last?.messages.contains { $0.content.hasPrefix("[Summary of earlier work") } == true)
        }

        // A hint queued while the last reply streams runs right after the run.
        let late = try await rig(replies: reads(3, then: [["A long closing answer"] + Array(repeating: " word", count: 40)]),
                                 delayMs: 30)
        defer { await late.finish() }
        let run = late.session
        run.send("go")
        _ = await waitUntil(timeout: .seconds(20)) { late.assistantTexts.last?.hasPrefix("A long") == true || !run.isGenerating }
        #expect(run.isGenerating)
        #expect(run.compact(hint: nil) == nil)
        _ = await waitUntil(timeout: .seconds(20)) { !run.isGenerating }
        #expect(late.compactions.first?.trigger == .manual)
    }

    @Test func nothingToCompactYet() async throws {
        let r = try await rig(replies: [["Hello there."]])
        defer { await r.finish() }
        #expect(r.session.compact(hint: nil) == "Nothing to compact yet.")
        #expect(!r.session.isGenerating)
        await r.f.send("hi")
        #expect(r.session.compact(hint: nil) == "Nothing to compact yet.")
        #expect(!r.session.isGenerating)
        #expect(r.compactions.isEmpty)
        #expect(r.summaryRequests.isEmpty)
    }

    // MARK: - The hint

    @Test func contextHintShownOnce() async throws {
        let r = try await rig(replies: reads(12, then: [["Final answer."]]))
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.compactions.count >= 3)
        let hint = "This chat keeps filling the context. \(AppFixture.small) has room for a longer one — raise it in model settings."
        #expect(r.notices.filter { $0 == hint }.count == 1)
        // More compactions later do not repeat it.
        await r.f.send("again")
        #expect(r.notices.filter { $0 == hint }.count == 1)
    }

    // MARK: - Main actor

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
    func mainActorFreeWhileCompacting() async throws {
        let r = try await rig(replies: [["ok"]])
        defer { await r.finish() }
        var blocks: [ChatBlock] = [.user(id: "u0", text: "go")]
        for i in 0..<333 {
            let call = ToolCall(id: "k\(i)", name: "read_file", arguments: ["path": .string("f\(i).txt")])
            let record = ToolBlockRecord(call: call, status: .done, result: String(fixture.prefix(1_500)))
            blocks.append(.tool(id: "t\(i)", record: record))
            blocks.append(.assistantText(id: "a\(i)", text: "Read file \(i); nothing odd.", modelName: "m"))
            blocks.append(.thinking(id: "h\(i)", text: "hm"))
        }
        r.session.log = ChatLog(blocks: blocks)
        #expect(r.session.log.blocks.count >= 1_000)
        let ticks = Ticker()
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1))
                ticks.tick()
            }
        }
        #expect(r.session.compact(hint: nil) == nil)
        _ = await waitUntil(timeout: .seconds(30)) { !r.session.isGenerating }
        ticker.cancel()
        print("PERF compaction maxGapMs=\(ticks.maxGapMs)")
        #expect(!r.compactions.isEmpty)
        #expect(ticks.maxGapMs <= 8.3)
    }
}

/// The longest time between two turns of a main-actor loop.
@MainActor
private final class Ticker {
    private var last = ContinuousClock.now
    private(set) var maxGapMs = 0.0

    func tick() {
        let now = ContinuousClock.now
        let gap = last.duration(to: now)
        let ms = Double(gap.components.seconds) * 1_000 + Double(gap.components.attoseconds) / 1e15
        maxGapMs = max(maxGapMs, ms)
        last = now
    }
}
