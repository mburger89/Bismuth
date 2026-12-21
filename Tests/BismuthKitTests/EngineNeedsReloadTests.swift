import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private let oomText = "Your Mac ran out of graphics memory. Close other apps that use a lot of it, or lower the context length in model settings, then send again."

private func callText(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

@MainActor
@Suite struct EngineNeedsReloadTests {
    @Test func replyFailureShowsTheMessageUnprefixedAndTheNextSendReloads() async throws {
        try await withFixture(script: ["tokens": ["a", "b", "c"], "delayMs": 1, "needsReloadAtCall": 0]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            let pid = await f.engine.processID
            await f.send("first")
            let blocks = session.log.blocks
            guard blocks.count == 3, case .assistantText(_, "abc", _) = blocks[1],
                  case .notice(_, .error, let text) = blocks[2] else {
                Issue.record("unexpected blocks \(blocks)")
                return
            }
            #expect(text == oomText)
            #expect(f.app.loadedModelID == nil)
            // Not a crash: the same helper is still running, and nothing was counted against the restart limit.
            #expect(await f.engine.state == .ready)
            #expect(await f.engine.processID == pid)
            await f.send("second")
            let assistants = session.log.blocks.compactMap { block -> String? in
                if case .assistantText(_, let t, _) = block { t } else { nil }
            }
            #expect(assistants == ["abc", "abc"])
            #expect(f.app.loadedModelID != nil)
            #expect(await f.engine.processID == pid)
        }
    }

    @Test func aRequestBeforeTheReloadGetsTheSameCode() async throws {
        try await withFixture(script: ["tokens": ["a"], "delayMs": 1, "needsReloadAtCall": 0]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            await f.send("first")
            // The app has forgotten the load, but a client that still sends gets the code, not a raw error.
            let params = GenerateParams(requestID: "late", messages: [WireMessage(role: "user", content: "hi")],
                                        sampling: Sampling(temperature: 0, topP: 1, topK: 0, minP: 0), thinking: false)
            do {
                for try await _ in await f.engine.generate(params) {}
                Issue.record("expected a failure")
            } catch {
                guard case .rpc(let rpc)? = error as? EngineError else { Issue.record("\(error)"); return }
                #expect(rpc.code == EngineErrorCode.engineNeedsReload)
                #expect(rpc.message == oomText)
            }
        }
    }

    private func withReads(_ count: Int, _ body: (AppFixture, ChatSession) async throws -> Void) async throws {
        let reads = (1...count).map { ["Reading.\n" + callText("read_file", ["path": "notes.txt", "n": $0])] }
        let script: [String: Any] = ["replies": reads + [["All done."]], "delayMs": 1, "needsReloadOnSummary": true,
                                     "summaryTokens": ["A summary."]]
        let tool = StubTool(name: "read_file", group: .files, readOnly: true,
                            answer: String(String(repeating: "abcdefghi ", count: 600).prefix(3_800)))
        let f = try AppFixture(script: script, tools: ToolRegistry(tools: [tool]))
        do {
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            var model = f.app.modelSettings(for: small)
            model.contextLength = 4_096
            f.app.updateByHand(model, for: small)
            await f.app.select(model: small)
            var settings = await f.permissions.settings
            settings.rules = ["read_file": .always]
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            let session = try #require(f.app.current)
            session.permissionLevel = .trusted
            try await body(f, session)
        } catch {
            await f.tearDown()
            throw error
        }
        await f.tearDown()
    }

    private func records(_ session: ChatSession) -> [CompactionRecord] {
        session.log.blocks.compactMap { block -> CompactionRecord? in
            if case .compaction(_, let r) = block { r } else { nil }
        }
    }

    @Test func aSummaryThatFailsThisWayLeavesTheChatUsable() async throws {
        try await withReads(3) { f, session in
            let pid = await f.engine.processID
            await f.send("go")
            #expect(session.compact(hint: nil) == nil, "something to compact")
            _ = await waitUntil(timeout: .seconds(20)) { !session.isGenerating }
            #expect(records(session).first?.summarySkipped == true)
            // The compaction loaded the model again before returning.
            #expect(f.app.loadedModelID != nil)
            #expect(await f.engine.state == .ready)
            #expect(await f.engine.processID == pid)
            await f.send("again")
            if case .assistantText = session.log.blocks.last {} else { Issue.record("expected a reply, got \(String(describing: session.log.blocks.last))") }
        }
    }

    @Test func aSummaryFailingMidTurnReloadsAndTheStepThatFollowsAnswers() async throws {
        try await withReads(4) { f, session in
            await f.send("go")
            #expect(records(session).first?.summarySkipped == true)
            let notices = session.log.blocks.compactMap { block -> String? in
                if case .notice(_, .error, let t) = block { t } else { nil }
            }
            #expect(notices.isEmpty, "the step after the failed summary does not fail once: \(notices)")
            if case .assistantText(_, let text, _) = session.log.blocks.last { #expect(text == "All done.") }
            else { Issue.record("expected the closing reply, got \(String(describing: session.log.blocks.last))") }
        }
    }
}
