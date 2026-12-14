import Foundation
import Testing
@testable import BismuthCore

@Suite struct ToolBlockTests {
    private func call(_ id: String = "c1") -> ToolCall {
        ToolCall(id: id, name: "read_file", arguments: ["path": .string("/tmp/x")])
    }

    private func tool(_ id: String, _ status: ToolStatus, result: String? = nil) -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: call("c-\(id)"), status: status, result: result))
    }

    @Test func toolBlockRoundTripsOnDisk() throws {
        let record = ToolBlockRecord(call: call(), status: .done, result: "42", url: "https://example.com",
                                     snapshotFile: "s1.jpg", askReason: "Asking because this reply read web content.")
        let rec = ChatRecord(createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                             blocks: [.user(id: "u1", text: "hi"), .tool(id: "k2", record: record)])
        let data = try ChatDates.encoder().encode(rec)
        #expect(String(decoding: data, as: UTF8.self).contains("\"kind\":\"tool\""))
        let back = try ChatDates.decoder().decode(ChatRecord.self, from: data)
        #expect(back == rec)
        #expect(back.blocks[1].chatBlock == .tool(id: "k2", record: record))
        #expect(back.unknownBlocks.isEmpty)
    }

    @Test func permissionLevelRoundTrips() throws {
        var rec = ChatRecord(blocks: [.user(id: "u1", text: "hi")])
        rec.permissionLevel = .trusted
        let data = try ChatDates.encoder().encode(rec)
        #expect(String(decoding: data, as: UTF8.self).contains("\"permissionLevel\":\"trusted\""))
        let back = try ChatDates.decoder().decode(ChatRecord.self, from: data)
        #expect(back.permissionLevel == .trusted)
        #expect(back.extraFields.isEmpty)
    }

    @Test func olderRecordWithoutPermissionLevelDecodes() throws {
        let json = """
        {"id":"\(UUID().uuidString)","title":"Old","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z",
         "version":1,"blocks":[{"kind":"user","id":"u1","text":"hi"}]}
        """
        let rec = try ChatDates.decoder().decode(ChatRecord.self, from: Data(json.utf8))
        #expect(rec.permissionLevel == nil)
        #expect(rec.blocks.count == 1)
    }

    @Test func wireMessagesCarryToolCallsAndResults() {
        let log = ChatLog(blocks: [
            .user(id: "u1", text: "q"), .assistantText(id: "a2", text: "Let me look", modelName: "m"),
            tool("k3", .done, result: "42"), .assistantText(id: "a4", text: "It is 42", modelName: "m")])
        let m = log.wireMessages(systemPrompt: "")
        #expect(m.map(\.role) == ["user", "assistant", "tool", "assistant"])
        #expect(m[1].content == "Let me look")
        #expect(m[1].toolCalls?.count == 1)
        #expect(m[1].toolCalls?.first?.id == "c-k3")
        #expect(m[2].content == "42")
        #expect(m[2].toolCallID == "c-k3")
        #expect(m[2].name == "read_file")
        #expect(m[3].toolCalls == nil)
    }

    @Test func twoToolBlocksShareOneAssistantMessage() {
        let log = ChatLog(blocks: [
            .user(id: "u1", text: "q"), .assistantText(id: "a2", text: "x", modelName: "m"),
            tool("k3", .done, result: "1"), tool("k4", .done, result: "2")])
        let m = log.wireMessages(systemPrompt: "")
        #expect(m.map(\.role) == ["user", "assistant", "tool", "tool"])
        #expect(m[1].toolCalls?.count == 2)
    }

    @Test func toolBlockWithoutPrecedingTextGetsEmptyAssistant() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "q"), tool("k2", .done, result: "r")])
        let m = log.wireMessages(systemPrompt: "")
        #expect(m.map(\.role) == ["user", "assistant", "tool"])
        #expect(m[1].content == "")
        #expect(m[1].toolCalls?.count == 1)
    }

    @Test func deniedBecomesDeniedMessage() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "q"), tool("k2", .denied)])
        #expect(log.wireMessages(systemPrompt: "")[2].content == "The user denied this tool call.")
    }

    @Test func notRunAndStoppedBecomeNotRun() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "q"), tool("k2", .notRun, result: "Not run (Bismuth was closed)"),
                                   tool("k3", .stopped)])
        let m = log.wireMessages(systemPrompt: "")
        #expect(m[2].content == "Not run." && m[3].content == "Not run.")
    }

    @Test func appendAndUpdateTool() {
        var log = ChatLog()
        log.appendUser("q")
        let id = log.appendToolCall(call())
        log.updateTool(id) { $0.status = .done; $0.result = "ok" }
        guard case .tool(_, let record) = log.blocks.last else { Issue.record("no tool block"); return }
        #expect(record.status == .done && record.result == "ok" && record.call == call())
        log.updateTool("missing") { $0.status = .failed }
        #expect(log.blocks.count == 2)
    }

    @Test func settleInterruptedToolsMarksNotRun() {
        var log = ChatLog(blocks: [
            tool("k1", .awaitingApproval), tool("k2", .running), tool("k3", .waitingForBrowser),
            tool("k4", .done, result: "42")])
        log.settleInterruptedTools()
        for i in 0..<3 {
            guard case .tool(_, let r) = log.blocks[i] else { Issue.record("not a tool"); return }
            #expect(r.status == .notRun && r.result == "Not run (Bismuth was closed)")
        }
        #expect(log.blocks[3] == tool("k4", .done, result: "42"))
    }
}
