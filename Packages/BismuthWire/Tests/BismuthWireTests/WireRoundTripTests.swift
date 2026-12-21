import Foundation
import Testing
@testable import BismuthWire

@Suite struct WireRoundTripTests {
    @Test func storedBlockRoundTrips() throws {
        let call = ToolCall(id: "c1", name: "files_read", arguments: ["path": .string("/tmp/a")])
        let blocks: [ChatBlock] = [
            .tool(id: "t", record: ToolBlockRecord(call: call, status: .done, result: "ok")),
            .notice(id: "n", kind: .info, text: "hello"),
            .user(id: "u", text: "hi", images: [ImageAttachment(name: "a.png", file: "a.png", pixelWidth: 4, pixelHeight: 3, byteCount: 10)]),
        ]
        for block in blocks {
            let data = try JSONEncoder().encode(StoredBlock(block))
            let back = try JSONDecoder().decode(StoredBlock.self, from: data)
            #expect(back.chatBlock == block)
        }
    }

    @Test func serverMessageLineEndsWithNewline() throws {
        let line = try ServerMessage.event(.chatListChanged).encodedLine()
        #expect(line.last == 0x0A)
    }

    @Test func lineFramerSplitsAcrossAppends() throws {
        var framer = LineFramer()
        #expect(try framer.append(Data("ab".utf8)).isEmpty)
        let lines = try framer.append(Data("c\nde".utf8))
        #expect(lines == [Data("abc".utf8)])
        #expect(try framer.append(Data("f\n".utf8)) == [Data("def".utf8)])
    }
}

@Suite struct ToolReplyMarkWireTests {
    private let call = ToolCall(id: "c1", name: "read_file", arguments: [:])

    @Test func theReplyMarkRoundTripsAndStaysOutOfOldRecords() throws {
        let marked = ToolBlockRecord(call: call, status: .done, result: "r", reply: 3)
        #expect(try JSONDecoder().decode(ToolBlockRecord.self, from: JSONEncoder().encode(marked)).reply == 3)
        let unmarked = try JSONEncoder().encode(ToolBlockRecord(call: call, status: .done))
        #expect(!String(decoding: unmarked, as: UTF8.self).contains("reply"))
        let old = Data(#"{"call":{"id":"c1","name":"read_file","arguments":{}},"status":"done"}"#.utf8)
        #expect(try JSONDecoder().decode(ToolBlockRecord.self, from: old).reply == nil)
    }

    @Test func anOlderBuildReadsAMarkedRecordAndIgnoresTheMark() throws {
        // What the record looked like before the mark: same keys, none unknown to it. Decoding ignores extra keys.
        struct Before: Codable { var call: ToolCall; var status: ToolStatus; var result: String? }
        let data = try JSONEncoder().encode(ToolBlockRecord(call: call, status: .done, result: "r", reply: 3))
        let before = try JSONDecoder().decode(Before.self, from: data)
        #expect(before.result == "r")
    }
}
