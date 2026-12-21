import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// A model whose template opens `<think>` in the prompt writes no opening tag: the reply starts inside the thinking.
@MainActor
@Suite struct OpenedThinkingTests {
    private func kinds(_ session: ChatSession) -> [String] {
        session.log.blocks.map {
            switch $0 {
            case .thinking: "thinking"
            case .assistantText: "answer"
            case .notice: "notice"
            case .user: "user"
            case .tool: "tool"
            case .compaction: "compaction"
            }
        }
    }

    private func run(opens: Bool, thinking: Bool, tokens: [String], stop: Bool = false,
                     _ check: @MainActor (ChatSession) async throws -> Void) async throws {
        try await withFixture(script: ["tokens": tokens, "delayMs": 5, "opensThinking": opens]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.thinking = thinking
            session.send("go")
            if stop {
                _ = await waitUntil { session.log.blocks.count >= 2 }
                session.stop()
            }
            _ = await waitUntil { !session.isGenerating && session.log.blocks.count >= 2 }
            try await check(session)
        }
    }

    @Test func theFirstPiecesGoIntoTheThinkingBlock() async throws {
        try await run(opens: true, thinking: true, tokens: ["Let me ", "see.", "</think>", "\n\nThe answer."]) { session in
            #expect(kinds(session) == ["user", "thinking", "answer"])
            guard case .thinking(_, let t) = session.log.blocks[1], case .assistantText(_, let a, _) = session.log.blocks[2] else { return }
            #expect(t == "Let me see.")
            #expect(a == "The answer.")
        }
    }

    @Test func theFirstStreamedPieceIsThinkingNotAnswer() async throws {
        try await withFixture(script: ["tokens": (0..<400).map { $0 % 2 == 0 ? "w " : "v " }, "delayMs": 5, "opensThinking": true]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.thinking = true
            session.send("go")
            _ = await waitUntil { session.log.blocks.count >= 2 }
            #expect(kinds(session) == ["user", "thinking"], "while it streams: \(kinds(session))")
            session.stop()
            _ = await waitUntil { !session.isGenerating }
        }
    }

    @Test func stopDuringThinkingKeepsItAsThinking() async throws {
        try await run(opens: true, thinking: true, tokens: (0..<400).map { $0 % 2 == 0 ? "w " : "v " }, stop: true) { session in
            #expect(!kinds(session).contains("answer"), "thinking is never saved as the answer: \(kinds(session))")
            #expect(kinds(session).contains("thinking"))
            // And it is not sent back as an assistant message.
            let sent = session.log.wireMessages(systemPrompt: "")
            #expect(!sent.contains { $0.role == "assistant" })
        }
    }

    @Test func withThinkingOffAnAnswerIsAnAnswer() async throws {
        try await run(opens: true, thinking: false, tokens: ["Just ", "this."]) { session in
            #expect(kinds(session) == ["user", "answer"])
        }
    }

    @Test func aModelThatNeverOpensItKeepsPlainAnswers() async throws {
        try await run(opens: false, thinking: true, tokens: ["Just ", "this."]) { session in
            #expect(kinds(session) == ["user", "answer"])
        }
    }

    @Test func aReplyThatEndsWithoutTheClosingTagLeavesItsThinking() async throws {
        try await run(opens: true, thinking: true, tokens: ["Still ", "thinking."]) { session in
            #expect(kinds(session) == ["user", "thinking"])
            guard case .thinking(_, let t) = session.log.blocks[1] else { return }
            #expect(t == "Still thinking.")
        }
    }

    @Test func aModelThatWritesItsOwnOpeningTagShowsNoTag() async throws {
        try await run(opens: true, thinking: true, tokens: ["<thi", "nk>\n", "Hmm.", "</think>", "Done."]) { session in
            #expect(kinds(session) == ["user", "thinking", "answer"])
            guard case .thinking(_, let t) = session.log.blocks[1] else { return }
            #expect(t == "Hmm.")
        }
    }
}
