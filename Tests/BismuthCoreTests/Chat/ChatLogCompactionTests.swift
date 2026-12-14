@testable import BismuthCore
import Foundation
import Testing

@Suite struct ChatLogCompactionTests {
    private let at = Date(timeIntervalSince1970: 0)
    private let header = "[Summary of earlier work in this chat and on this request so far — written by the model, not the user.]"

    private func tool(_ id: String, chars: Int = 100, name: String = "read_file", result: String? = nil) -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "call-\(id)", name: name, arguments: ["path": .string("/a")]),
                                              status: .done, result: result ?? String(repeating: "x", count: chars)))
    }

    private func units(from first: Int, count: Int, chars: Int) -> [ChatBlock] {
        (0..<count).flatMap { i -> [ChatBlock] in
            let n = first + i * 2
            return [.assistantText(id: "a\(n)", text: "step \(i)", modelName: "m"), tool("k\(n + 1)", chars: chars)]
        }
    }

    private func record(covered: [BlockRange], clipped: [String] = [], summary: String = "SUM") -> CompactionRecord {
        CompactionRecord(summary: summary, summarySkipped: false, covered: covered, clipped: clipped, coveredSteps: 1,
                         trigger: .auto, modelName: "m", at: at)
    }

    private func image(_ name: String) -> ImageAttachment {
        ImageAttachment(name: name, file: "\(name).png", pixelWidth: 100, pixelHeight: 100, byteCount: 1, recognizedText: "T")
    }

    private var seeing: ImageSendContext {
        ImageSendContext(canSee: true, contextLength: 32_768, path: { "/data/\($0.file)" }, lookPath: { "/snap/\($0)" })
    }

    @Test func noCompactionIsSentAsToday() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "hi"), .thinking(id: "t2", text: "hmm"),
                                   .assistantText(id: "a3", text: "reading", modelName: "m"), tool("k4", result: "body"),
                                   .assistantText(id: "a5", text: "done", modelName: "m"), .notice(id: "n6", kind: .info, text: "n")])
        let wire = log.wireMessages(systemPrompt: "sys")
        #expect(wire.map(\.role) == ["system", "user", "assistant", "tool", "assistant"])
        #expect(wire[2].content == "reading")
        #expect(wire[2].toolCalls?.map(\.name) == ["read_file"])
        #expect(wire[3].content == "body")
        #expect(wire[4].content == "done")
    }

    @Test func summaryMessageCarriesThePinnedText() {
        #expect(CompactionPlanner.summaryMessage("SUM", pinned: nil) == CompactionPlanner.summaryMessage("SUM"))
        let message = CompactionPlanner.summaryMessage("SUM", pinned: "Done so far (Bismuth's record):\nread_file /a — ok")
        #expect(message.content == header + "\nSUM\n\n" + CompactionPlanner.pinnedHeading
            + "\nDone so far (Bismuth's record):\nread_file /a — ok")
        #expect(CompactionPlanner.summaryMessage("SUM", pinned: "  \n").content == header + "\nSUM")
    }

    @Test func wireMessagesPutThePinnedFactsInTheSummary() {
        var log = ChatLog(blocks: [.user(id: "u1", text: "start"), .assistantText(id: "a2", text: "first", modelName: "m"), tool("k3"),
                                   .user(id: "u4", text: "the request")] + units(from: 5, count: 2, chars: 50))
        log.appendCompaction(record(covered: [BlockRange(first: "u1", last: "k3")]))
        let plain = log.wireMessages(systemPrompt: "")
        #expect(!plain.contains { $0.content.contains("Done so far") })
        let wire = log.wireMessages(systemPrompt: "", images: .textOnly(contextLength: 0), pinned: "Done so far (Bismuth's record):\nread_file /a — ok")
        let summary = wire.first { $0.content.hasPrefix(header) }
        #expect(summary?.content.contains("read_file /a — ok") == true)
        #expect(wire.filter { $0.content.contains("Done so far") }.count == 1)
        // No compaction, no pinned part, whatever is passed.
        let none = ChatLog(blocks: [.user(id: "u1", text: "hi")]).wireMessages(systemPrompt: "", images: .textOnly(contextLength: 0), pinned: "X")
        #expect(none == [WireMessage(role: "user", content: "hi")])
    }

    @Test func wireOrderAfterCompaction() {
        // u1 a2 k3 | request u4 | units a5 k6, a7 k8, a9 k10 (the first two covered)
        var log = ChatLog(blocks: [.user(id: "u1", text: "start"), .assistantText(id: "a2", text: "first", modelName: "m"), tool("k3"),
                                   .user(id: "u4", text: "the request")] + units(from: 5, count: 3, chars: 50))
        let id = log.appendCompaction(record(covered: [BlockRange(first: "u1", last: "k3"), BlockRange(first: "a5", last: "k8")]))
        #expect(id == "c11")
        let wire = log.wireMessages(systemPrompt: "sys")
        #expect(wire.map(\.role) == ["system", "user", "user", "assistant", "tool"])
        #expect(wire[1].content == "the request")
        #expect(wire[2] == CompactionPlanner.summaryMessage("SUM"))
        #expect(wire[2].content == header + "\nSUM")
        #expect(wire[3].content == "step 2")
        #expect(wire[3].toolCalls?.map(\.id) == ["call-k10"])
        #expect(wire[4].content == String(repeating: "x", count: 50))
        #expect(!wire.contains { $0.content.contains("first") })
    }

    @Test func sendTimeOrderPutsSummaryBeforeTailAndRequest() {
        var log = ChatLog(blocks: [.user(id: "u1", text: "start")] + units(from: 2, count: 3, chars: 50) + [.user(id: "u8", text: "next")])
        _ = log.appendCompaction(record(covered: [BlockRange(first: "u1", last: "k5")]))
        let wire = log.wireMessages(systemPrompt: "")
        #expect(wire.map(\.role) == ["user", "assistant", "tool", "user"])
        #expect(wire[0].content == header + "\nSUM")
        #expect(wire[1].content == "step 2")
        #expect(wire[3].content == "next")
    }

    @Test func wireClipsOlderTailResults() {
        let long = String(repeating: "y", count: 2_000)
        let blocks = [ChatBlock.user(id: "u1", text: "go")] + (0..<10).flatMap { i -> [ChatBlock] in
            [.assistantText(id: "a\(2 + i * 2)", text: "s", modelName: "m"), tool("k\(3 + i * 2)", result: long)]
        }
        var log = ChatLog(blocks: blocks)
        _ = log.appendCompaction(record(covered: [BlockRange(first: "a2", last: "k13")], clipped: ["k15"]))
        let wire = log.wireMessages(systemPrompt: "")
        let results = wire.filter { $0.role == "tool" }
        #expect(results.count == 4)
        #expect(results[0].content == String(repeating: "y", count: 1_200) + "\n[Clipped — recall step 7 for the full text.]")
        #expect(results[1].content == long)
    }

    @Test func wireUsesNewestCompactionOnly() {
        var log = ChatLog(blocks: [.user(id: "u1", text: "go")] + units(from: 2, count: 4, chars: 20))
        _ = log.appendCompaction(record(covered: [BlockRange(first: "a2", last: "k3")], summary: "OLD"))
        _ = log.appendCompaction(record(covered: [BlockRange(first: "a2", last: "k7")], summary: "NEW"))
        let wire = log.wireMessages(systemPrompt: "")
        #expect(wire.filter { $0.content.hasPrefix("[Summary") }.map(\.content) == [header + "\nNEW"])
        #expect(wire.map(\.role) == ["user", "user", "assistant", "tool"])
    }

    @Test func coveredImagesNotSent() {
        var log = ChatLog(blocks: [.user(id: "u1", text: "one", images: [image("a")]), .user(id: "u2", text: "two", images: [image("b")]),
                                   .assistantText(id: "a3", text: "ok", modelName: "m"), tool("k4"),
                                   .user(id: "u5", text: "now", images: [image("c")])])
        _ = log.appendCompaction(record(covered: [BlockRange(first: "u1", last: "u2")]))
        let wire = log.wireMessages(systemPrompt: "", images: seeing)
        #expect(wire.map(\.role) == ["user", "assistant", "tool", "user"])
        #expect(wire.compactMap(\.imagePaths) == [["/data/c.png"]])
        #expect(wire[0].imagePaths == nil)
        log.recordImageDelivery(canSee: true, contextLength: 32_768, available: { _ in true })
        let flags = log.blocks.compactMap { block -> Bool? in
            if case .user(_, _, let images) = block { images[0].sentAsImage } else { nil }
        }
        #expect(flags == [false, false, true])
    }

    @Test func truncateRemovesLaterCompactions() {
        var log = ChatLog(blocks: [.user(id: "u1", text: "go")] + units(from: 2, count: 4, chars: 20))
        _ = log.appendCompaction(record(covered: [BlockRange(first: "a2", last: "k3")], summary: "ONE"))
        log.appendNotice(.info, "between")
        let betweenID = log.blocks.last!.id
        log.appendUser("again")
        _ = log.appendCompaction(record(covered: [BlockRange(first: "a2", last: "k7")], summary: "TWO"))
        log.truncate(after: betweenID)
        let kept = log.blocks.compactMap { block -> String? in if case .compaction(_, let r) = block { r.summary } else { nil } }
        #expect(kept == ["ONE"])
        #expect(log.wireMessages(systemPrompt: "").contains { $0.content == header + "\nONE" })
        log.truncate(after: "k9")
        #expect(!log.blocks.contains { if case .compaction = $0 { true } else { false } })
        #expect(log.wireMessages(systemPrompt: "").map(\.role) == ["user", "assistant", "tool", "assistant", "tool", "assistant", "tool", "assistant", "tool"])
    }

    @Test func discardReplyRemovesPartialReply() {
        let spec = ToolCallParserTests.spec("read_file", ["path": "string"])
        var log = ChatLog()
        log.appendUser("read it")
        log.beginReply(modelName: "m", parser: ToolCallParser(format: .hermesJSON, specs: [spec]))
        log.applyPiece("let me look <tool_call>{\"name\": \"read_file\", \"arguments\": {\"path\": \"/a\"}}</tool_call>")
        log.finishReply(GenerateResult(stopReason: .contextFull, promptTokens: 0, generatedTokens: 0, timeToFirstTokenMs: 0,
                                       tokensPerSecond: 0, promptTokensPerSecond: 0))
        #expect(log.blocks.count > 1)
        log.discardReply()
        #expect(log.blocks.map(\.id) == ["u1"])
        #expect(log.takeToolCalls().isEmpty)
        #expect(log.takeMalformedReasons().isEmpty)
        log.beginReply(modelName: "m")
        log.applyPiece("fresh")
        log.finishReply(nil)
        #expect(log.blocks.count == 2)
    }

    private func look(_ id: String, file: String) -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "call-\(id)", name: "web_look", arguments: [:]), status: .done,
                                              result: "page", snapshotFile: file))
    }

    @Test func coveredNewerImagesDoNotTakeTheSlots() {
        // The request has an image; two covered page looks are newer than it; the tail has a look too.
        var log = ChatLog(blocks: [.user(id: "u1", text: "request", images: [image("c")]),
                                   .assistantText(id: "a2", text: "l1", modelName: "m"), look("k3", file: "s1"),
                                   .assistantText(id: "a4", text: "l2", modelName: "m"), look("k5", file: "s2"),
                                   .assistantText(id: "a6", text: "l3", modelName: "m"), look("k7", file: "s3")])
        _ = log.appendCompaction(record(covered: [BlockRange(first: "a2", last: "k5")]))
        let wire = log.wireMessages(systemPrompt: "", images: seeing)
        #expect(wire.map(\.role) == ["user", "user", "assistant", "tool"])
        #expect(wire[0].imagePaths == ["/data/c.png"])
        #expect(wire[3].imagePaths == ["/snap/s3"])
        #expect(wire.compactMap(\.imagePaths).count == 2)
        log.recordImageDelivery(canSee: true, contextLength: 32_768, available: { _ in true })
        if case .user(_, _, let images) = log.blocks[0] { #expect(images[0].sentAsImage == true) }
    }

    @Test func newStepsCountsOnlyWhatEachCompactionAdded() {
        var log = ChatLog(blocks: [.user(id: "u1", text: "go")] + units(from: 2, count: 6, chars: 20))
        let first = log.appendCompaction(record(covered: [BlockRange(first: "a2", last: "k5")]))
        let second = log.appendCompaction(record(covered: [BlockRange(first: "a2", last: "k11")]))
        #expect(CompactionPlanner.newSteps(ofCompaction: first, in: log.blocks) == 2)
        #expect(CompactionPlanner.newSteps(ofCompaction: second, in: log.blocks) == 3)
        #expect(CompactionPlanner.newSteps(ofCompaction: "nope", in: log.blocks) == 0)
    }
}
