@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private func callText(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

private let mark70 = ContextMarks.note(mark: 70)

@MainActor
@Suite struct ContextAwarenessTurnTests {
    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let paramsFile: URL

        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: paramsFile.deletingLastPathComponent())
        }

        var results: [String] {
            session.log.blocks.compactMap { if case .tool(_, let r) = $0 { r.result } else { nil } }
        }

        var params: [GenerateParams] {
            guard let text = try? String(contentsOf: paramsFile, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(GenerateParams.self, from: Data($0.utf8)) }
        }

        /// The requests that were not summary requests.
        var mainRequests: [GenerateParams] {
            params.filter { $0.messages.first?.content.hasPrefix("You summarise earlier work") != true }
        }
    }

    private func rig(replies: [[String]], prompts: [Int], answer: String = "ok", toolName: String = "stub_tool", contextLength: Int = 10_000,
                     withTools: Bool = true) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-ctx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = folder.appendingPathComponent("params.jsonl")
        let script: [String: Any] = ["replies": replies, "delayMs": 1, "recordParamsTo": record.path,
                                     "reportPromptTokens": prompts, "summaryTokens": ["Earlier", " work."]]
        let tools: [any BismuthTool] = withTools ? [StubTool(name: toolName, group: .files, readOnly: true, answer: answer)] : []
        let f = try AppFixture(script: script, tools: ToolRegistry(tools: tools))
        let session: ChatSession
        do {
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            var model = f.app.modelSettings(for: small)
            model.contextLength = contextLength
            f.app.updateByHand(model, for: small)
            await f.app.select(model: small)
            var settings = await f.permissions.settings
            settings.rules = [toolName: .always]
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

    private func calls(_ count: Int, tool: String = "stub_tool", then rest: [[String]] = [["Done."]]) -> [[String]] {
        (1...).prefix(count).map { ["Working.\n" + callText(tool, ["n": $0])] } + rest
    }

    @Test func cardCarriesTheContextLine() async throws {
        let r = try await rig(replies: calls(2), prompts: [4_250, 4_300, 4_400])
        await r.f.send("go")
        let sent = r.mainRequests
        #expect(sent[0].taskCard == nil)
        let card = try #require(sent[1].taskCard)
        #expect(card.contains("Context: 4,250 of 8,750 tokens used (48%).\n[End of task card]"))
        #expect(try #require(sent[2].taskCard).contains("Context: 4,300 of 8,750 tokens used (49%)."))
        await r.finish()
    }

    @Test func firstResultAfterMarkGetsNote() async throws {
        let r = try await rig(replies: calls(3), prompts: [6_000, 7_200, 7_300, 7_300])
        await r.f.send("go")
        #expect(r.results.count == 3)
        #expect(r.results[0] == "ok")
        #expect(r.results[1] == mark70 + "ok")
        #expect(r.results[2] == "ok")
        // The model reads it in the next request's tool message.
        let toolMessages = r.mainRequests[2].messages.filter { $0.role == "tool" }
        #expect(toolMessages.contains { $0.content.contains(mark70) })
        await r.finish()
    }

    @Test func noCardGetsNoLine() async throws {
        let r = try await rig(replies: [["Hello."], ["Again."]], prompts: [4_250, 4_300], withTools: false)
        await r.f.send("hi")
        await r.f.send("more")
        let sent = r.mainRequests
        #expect(sent.count == 2)
        #expect(sent.allSatisfy { $0.taskCard == nil })
        #expect(r.session.contextUsed == 4_300)
        await r.finish()
    }

    @Test func theNinetyFiveMarkFiresBeforeCompaction() async throws {
        // 10,000 context: Bismuth compacts above 8,750 prompt tokens (the reply reserve is 1,250). 8,400 is 96% of that.
        let r = try await rig(replies: calls(2), prompts: [6_000, 8_400, 8_400])
        await r.f.send("go")
        #expect(r.results[1] == ContextMarks.note(mark: 95) + "ok")
        #expect(r.session.log.blocks.allSatisfy { if case .compaction = $0 { false } else { true } })
        await r.finish()
    }

    @Test func aNewCrossingFiresTheNoteAgainAfterACompaction() async throws {
        let answer = String(repeating: "x", count: 3_000)
        let round = calls(1, then: [["Done."]])
        let r = try await rig(replies: round + round + round + round, prompts: [7_200, 7_300], answer: answer)
        for text in ["one", "two", "three"] { await r.f.send(text) }
        #expect(r.results.filter { $0.hasPrefix(mark70) }.count == 1)
        #expect(r.session.compact(hint: nil) == nil)
        _ = await waitUntil(timeout: .seconds(20)) { r.session.contextUsed == nil && !r.session.isGenerating }
        #expect(r.session.log.blocks.contains { if case .compaction = $0 { true } else { false } })
        #expect(r.session.contextMarks == ContextMarks())
        await r.f.send("again")
        #expect(r.results.filter { $0.hasPrefix(mark70) }.count == 2)
        await r.finish()
    }

    @Test func marksResetAfterCompaction() async throws {
        let long = String(repeating: "A long answer about the notes. ", count: 40)
        let r = try await rig(replies: [[long], [long], [long]], prompts: [4_250], withTools: false)
        for text in ["one", "two", "three"] {
            r.session.send(text)
            _ = await waitUntil(timeout: .seconds(20)) { !r.session.isGenerating }
        }
        #expect(r.session.contextUsed == 4_250)
        // As if a tool result had carried the 70% and 85% notes.
        #expect(r.session.contextMarks.crossed(percent: 90) == 85)
        #expect(r.session.compact(hint: nil) == nil)
        #expect(await waitUntil(timeout: .seconds(20)) { r.session.contextPercent == nil })
        _ = await waitUntil(timeout: .seconds(20)) { !r.session.isGenerating }
        #expect(r.session.contextMarks == ContextMarks())
        #expect(r.session.contextUsed == nil)
        #expect(r.session.contextMarks.crossed(percent: 71) == 70)
        await r.finish()
    }

    @Test func reloadClearsTheContextLine() async throws {
        let r = try await rig(replies: calls(1), prompts: [7_200, 7_300])
        await r.f.send("go")
        #expect(r.session.contextUsed == 7_300)
        #expect(r.session.contextMarks.fired == [70])
        #expect(r.session.liveCardText(contextLength: 10_000)?.contains("Context:") == true)
        await r.f.app.select(model: try r.f.model(AppFixture.medium))
        #expect(r.session.contextUsed == nil)
        #expect(r.session.contextMarks == ContextMarks())
        #expect(r.session.liveCardText(contextLength: 10_000)?.contains("Context:") == false)
        await r.finish()
    }

    @Test func factLengthIgnoresTheNote() async throws {
        let answer = String(repeating: "x", count: 500)
        let r = try await rig(replies: calls(2, tool: "read_file"), prompts: [6_000, 7_200, 7_300], answer: answer,
                          toolName: "read_file")
        await r.f.send("go")
        #expect(r.results[1] == mark70 + answer)
        let facts = TaskFacts.facts(from: r.session.log.blocks, covering: nil)
        #expect(facts.count == 2)
        #expect(facts.map(\.chars) == [500, 500])
        await r.finish()
    }

    @Test func repeatAcrossTheMarkStillNotedAndSkipped() async throws {
        let same = ["Again.\n" + callText("stub_tool", ["same": true])]
        let r = try await rig(replies: [same, same, same, ["Done."]], prompts: [6_000, 7_200, 7_300, 7_300],
                               answer: "same result")
        await r.f.send("go")
        #expect(r.results.count == 3)
        #expect(r.results[0] == "same result")
        // The mark note is in front of the guard's note; the guard compared the results without it.
        #expect(r.results[1] == mark70 + LoopGuard.note(step: 1) + "\nsame result")
        #expect(LoopGuard.isSkipNote(r.results[2]))
        await r.finish()
    }

    @Test func skipCarryingTheMarkNoteIsNoFact() async throws {
        let same = ["Again.\n" + callText("stub_tool", ["same": true])]
        let r = try await rig(replies: [same, same, same, ["Done."]], prompts: [5_000, 5_500, 7_300, 7_300],
                               answer: "same result")
        await r.f.send("go")
        #expect(r.results.count == 3)
        #expect(r.results[2] == mark70 + LoopGuard.skipNote(steps: [1, 2]))
        #expect(TaskFacts.facts(from: r.session.log.blocks, covering: nil).count == 2)
        await r.finish()
    }
}
