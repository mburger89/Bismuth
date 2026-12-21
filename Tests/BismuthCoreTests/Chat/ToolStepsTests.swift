@testable import BismuthCore
import Foundation
import Testing

/// Calls from one reply of the model share an assistant message; calls from different replies get one each.
@Suite struct ToolStepsTests {
    private static let spec = ToolCallParserTests.spec("read_file", ["path": "string"])

    private static func callText(_ path: String) -> String {
        "<tool_call>\n<function=read_file>\n<parameter=path>\n\(path)\n</parameter>\n</function>\n</tool_call>"
    }

    /// One reply of the model, as the app drives it: begin, stream, finish. Every call gets the result `"body of <path>"`.
    private func reply(_ log: inout ChatLog, _ text: String) {
        log.beginReply(modelName: "m", parser: ToolCallParser(format: .qwenXML, specs: [Self.spec]))
        log.applyPiece(text)
        log.finishReply(nil)
        for (id, call) in log.takeToolCalls() {
            log.updateTool(id) { $0.status = .done; $0.result = "body of \(call.arguments["path"]?.stringValue ?? "?")" }
        }
    }

    private func roles(_ log: ChatLog) -> [String] { log.wireMessages(systemPrompt: "").map(\.role) }

    @Test func twoCallsInSeparateRepliesAreSeparateMessages() {
        var log = ChatLog()
        log.appendUser("read both")
        reply(&log, Self.callText("/a"))
        reply(&log, Self.callText("/b"))
        reply(&log, "Both read.")
        let m = log.wireMessages(systemPrompt: "")
        #expect(m.map(\.role) == ["user", "assistant", "tool", "assistant", "tool", "assistant"])
        guard m.count == 6 else { return }
        #expect(m[1].toolCalls?.count == 1)
        #expect(m[3].toolCalls?.count == 1)
        #expect(m[1].toolCalls?.first?.id == m[2].toolCallID)
        #expect(m[3].toolCalls?.first?.id == m[4].toolCallID)
    }

    @Test func twoCallsInOneReplyShareOneMessage() {
        var log = ChatLog()
        log.appendUser("read both")
        reply(&log, Self.callText("/a") + Self.callText("/b"))
        let m = log.wireMessages(systemPrompt: "")
        #expect(m.map(\.role) == ["user", "assistant", "tool", "tool"])
        guard m.count == 4 else { return }
        #expect(m[1].toolCalls?.count == 2)
    }

    @Test func aMixOfBothKeepsRepliesApart() {
        var log = ChatLog()
        log.appendUser("read three")
        reply(&log, Self.callText("/a") + Self.callText("/b"))
        reply(&log, Self.callText("/c"))
        let m = log.wireMessages(systemPrompt: "")
        #expect(m.map(\.role) == ["user", "assistant", "tool", "tool", "assistant", "tool"])
        guard m.count == 6 else { return }
        #expect(m[1].toolCalls?.count == 2)
        #expect(m[4].toolCalls?.count == 1)
    }

    @Test func textBeforeAndBetweenCallsStillSplitsAsBefore() {
        var log = ChatLog()
        log.appendUser("q")
        reply(&log, "Looking.\n" + Self.callText("/a") + "\nAnd more.\n" + Self.callText("/b"))
        reply(&log, "Now " + Self.callText("/c"))
        let m = log.wireMessages(systemPrompt: "")
        #expect(m.map(\.role) == ["user", "assistant", "tool", "assistant", "tool", "assistant", "tool"])
        guard m.count == 7 else { return }
        #expect(m[1].content.hasPrefix("Looking."))
        #expect(m[5].content.hasPrefix("Now"))
    }

    @Test func chatsFromBeforeTheMarkSendAsTheyDid() {
        func old(_ id: String, _ path: String) -> ChatBlock {
            .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "c-\(id)", name: "read_file", arguments: ["path": .string(path)]),
                                                  status: .done, result: "r"))
        }
        let log = ChatLog(blocks: [.user(id: "u1", text: "q"), old("k2", "/a"), old("k3", "/b")])
        let m = log.wireMessages(systemPrompt: "")
        #expect(m.map(\.role) == ["user", "assistant", "tool", "tool"])
        guard m.count == 4 else { return }
        #expect(m[1].toolCalls?.count == 2)
    }

    @Test func aMarkedCallAfterAnUnmarkedOneStaysTogether() {
        var log = ChatLog(blocks: [
            .user(id: "u1", text: "q"),
            .tool(id: "k2", record: ToolBlockRecord(call: ToolCall(id: "c2", name: "read_file", arguments: [:]), status: .done, result: "r"))])
        reply(&log, Self.callText("/b"))
        #expect(roles(log) == ["user", "assistant", "tool", "tool"])
    }

    @Test func theMarkSurvivesSaveAndLoad() throws {
        var log = ChatLog()
        log.appendUser("read both")
        reply(&log, Self.callText("/a"))
        reply(&log, Self.callText("/b"))
        let before = log.wireMessages(systemPrompt: "")
        let rec = ChatRecord(blocks: log.blocks.map(StoredBlock.init))
        let data = try ChatDates.encoder().encode(rec)
        let back = try ChatDates.decoder().decode(ChatRecord.self, from: data)
        var reloaded = ChatLog(blocks: back.blocks.map { $0.chatBlock })
        #expect(reloaded.wireMessages(systemPrompt: "") == before)
        // New replies after a load number on from the saved ones.
        reply(&reloaded, Self.callText("/c"))
        #expect(roles(reloaded) == ["user", "assistant", "tool", "assistant", "tool", "assistant", "tool"])
    }

    @Test func aChatSavedWithoutTheMarkLoadsWithNone() throws {
        let json = #"{"call":{"id":"c1","name":"read_file","arguments":{}},"status":"done","result":"r"}"#
        let record = try JSONDecoder().decode(ToolBlockRecord.self, from: Data(json.utf8))
        #expect(record.reply == nil)
        let data = try JSONEncoder().encode(record)
        #expect(!String(decoding: data, as: UTF8.self).contains("reply"))
    }

    @Test func eachStepStartsWithTheMessagesOfTheStepBefore() {
        var log = ChatLog()
        log.appendUser("read five")
        var previous = log.wireMessages(systemPrompt: "sys")
        let steps = [Self.callText("/a"), Self.callText("/b") + Self.callText("/c"), "Hm.\n" + Self.callText("/d"),
                     Self.callText("/e"), "Done."]
        for text in steps {
            reply(&log, text)
            let now = log.wireMessages(systemPrompt: "sys")
            // The step's own assistant message may still grow while its reply streams, but a finished step is only extended.
            #expect(Array(now.prefix(previous.count)) == previous)
            #expect(now.count > previous.count)
            previous = now
        }
    }

    @Test func aRefusedCallStaysItsOwnStepToo() {
        var log = ChatLog()
        log.appendUser("q")
        reply(&log, Self.callText("/a"))
        log.beginReply(modelName: "m", parser: ToolCallParser(format: .qwenXML, specs: [Self.spec]))
        log.applyPiece(Self.callText("/b"))
        log.finishReply(nil)
        for (id, _) in log.takeToolCalls() { log.updateTool(id) { $0.status = .denied; $0.result = nil } }
        let m = log.wireMessages(systemPrompt: "")
        #expect(m.map(\.role) == ["user", "assistant", "tool", "assistant", "tool"])
        guard m.count == 5 else { return }
        #expect(m[4].content == "The user denied this tool call.")
    }
}
