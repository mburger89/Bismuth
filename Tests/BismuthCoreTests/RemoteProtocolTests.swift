import CryptoKit
import Foundation
import Testing
@testable import BismuthCore

struct RemoteProtocolTests {
    private let chatID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let toolBlock = StoredBlock.tool(id: "t1", record: ToolBlockRecord(
        call: ToolCall(id: "c1", name: "read_file", arguments: [:]), status: .done, result: "ok"))

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try RemoteProtocol.makeEncoder().encode(value)
        #expect(try RemoteProtocol.makeDecoder().decode(T.self, from: data) == value)
    }

    @Test func everyRequestRoundTrips() throws {
        let requests: [RemoteRequest] = [
            .hello(version: 1), .chats, .models, .open(chatID: chatID), .newChat, .delete(chatID: chatID),
            .attach(lastBlocks: 20), .detach, .send(text: "hi/there", imagePaths: ["/a/b.png"]),
            .stop, .rerun, .edit(blockID: "b", text: "t"), .approve(blockID: "b", always: true), .deny(blockID: "b"),
            .editCard(.goal("g")), .editCard(.plan(["a", "b"])), .editCard(.now("n")), .editCard(.next("x")),
            .clearTask, .undoClearTask, .thinking(true), .model("m"),
            .olderBlocks(before: "b", count: 5), .fullBlock(blockID: "b"), .quit,
        ]
        for (index, request) in requests.enumerated() {
            try roundTrip(ClientMessage(id: index, request: request))
        }
    }

    @Test func snapshotWithoutSandboxOffDecodes() throws {
        let snapshot = RemoteSnapshot(chatID: chatID, title: "T", modelName: nil, card: TaskCard(), blocks: [],
                                      hasMoreBefore: false, flags: RemoteFlags(), permissionLevel: nil, loadLine: nil,
                                      sandboxOff: true)
        let data = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(RemoteSnapshot.self, from: data).sandboxOff == true)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["sandboxOff"] = nil
        let old = try JSONSerialization.data(withJSONObject: object)
        #expect(try JSONDecoder().decode(RemoteSnapshot.self, from: old).sandboxOff == nil)
    }

    @Test func everyEventAndReplyRoundTrips() throws {
        let block = RemoteBlock(block: toolBlock, resultClipped: true)
        let flags = RemoteFlags(generating: true, stopping: false, compacting: true, thinking: true)
        let snapshot = RemoteSnapshot(chatID: chatID, title: "T", modelName: "m", card: TaskCard(), blocks: [block],
                                      hasMoreBefore: true, flags: flags, permissionLevel: .askFirst, loadLine: "l")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let chat = RemoteChat(id: chatID, title: "T", updatedAt: date, state: .runningStep(step: 7, limit: 50),
                              isCurrent: true)
        let events: [RemoteEvent] = [
            .blockAppended(block), .textAppended(blockID: "b", text: "x"), .blockChanged(block),
            .blocksTruncated(after: nil), .blocksTruncated(after: "b"), .blockRemoved("b"),
            .cardChanged(TaskCard()), .flagsChanged(flags), .loadChanged(nil), .loadChanged("l"),
            .approvalNeeded(blockID: "b", tool: "t", arguments: "a"),
            .chatSwitched(chatID: chatID, title: "T"), .chatListChanged, .fellBehind,
        ]
        for event in events { try roundTrip(ServerMessage.event(event)) }
        let replies: [RemoteReply] = [
            .ok, .refused("no"), .line("l"), .hello(version: 1, appVersion: "0.1", commands: [RemoteCommandInfo(name: "new", help: "Start a new chat", takesArgument: false)]), .chats([chat]),
            .models(RemoteModels(rows: [RemoteModelRow(id: "i", name: "n", badge: "b", disabledReason: nil,
                                                       isLoaded: true)], loadLine: nil)),
            .snapshot(snapshot), .blocks([block], hasMoreBefore: false), .card(TaskCard()),
        ]
        for (index, reply) in replies.enumerated() { try roundTrip(ServerMessage.reply(id: index, reply)) }
        for state in [RemoteChatState.idle, .generating, .awaitingApproval, .compacting, .saveFailed,
                      .runningStep(step: 1, limit: 0)] {
            try roundTrip(state)
        }
    }

    @Test func encodedLineIsOneLineWithoutEscapedSlashes() throws {
        let data = try ClientMessage(id: 1, request: .send(text: "a/b", imagePaths: [])).encodedLine()
        #expect(data.last == 0x0A)
        #expect(data.dropLast().contains(0x0A) == false)
        #expect(String(decoding: data, as: UTF8.self).contains("a/b"))
        let server = try ServerMessage.event(.chatListChanged).encodedLine()
        #expect(server.last == 0x0A)
    }

    private func toolBlock(result: String) -> StoredBlock {
        .tool(id: "t", record: ToolBlockRecord(call: ToolCall(id: "c", name: "x", arguments: [:]), status: .done,
                                               result: result))
    }

    @Test func clippedToolResultKeepsTwentyLines() {
        let long = (1...50).map { "line \($0)" }.joined(separator: "\n")
        let clipped = RemoteBlock.clipped(toolBlock(result: long))
        #expect(clipped.resultClipped)
        guard case .tool(_, let record) = clipped.block else { Issue.record("not a tool"); return }
        #expect(record.result == (1...20).map { "line \($0)" }.joined(separator: "\n"))

        let short = toolBlock(result: "a\nb\nc")
        #expect(RemoteBlock.clipped(short) == RemoteBlock(block: short, resultClipped: false))

        let exact = toolBlock(result: (1...20).map(String.init).joined(separator: "\n"))
        #expect(RemoteBlock.clipped(exact).resultClipped == false)

        let text = StoredBlock.assistant(id: "a", text: long, modelName: "m")
        #expect(RemoteBlock.clipped(text) == RemoteBlock(block: text, resultClipped: false))
    }

    @Test func socketPathUsesDataDirectory() {
        let dir = URL(fileURLWithPath: "/Users/x/Library/Application Support/Bismuth")
        let url = RemoteSocketPath.url(dataDirectory: dir, temporaryDirectory: URL(fileURLWithPath: "/tmp/t"))
        #expect(url.path == "/Users/x/Library/Application Support/Bismuth/control.sock")
    }

    @Test func longSocketPathFallsBackToTmp() {
        let dir = URL(fileURLWithPath: "/" + String(repeating: "a", count: 119))
        let tmp = URL(fileURLWithPath: "/var/tmp/t")
        let url = RemoteSocketPath.url(dataDirectory: dir, temporaryDirectory: tmp)
        let hex = SHA256.hash(data: Data(dir.path.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12)
        #expect(url.path == "/var/tmp/t/bismuth-\(hex).sock")
        #expect(url == RemoteSocketPath.url(dataDirectory: dir, temporaryDirectory: tmp))
    }

    @Test func framerSplitsPartialLines() throws {
        var framer = LineFramer()
        #expect(try framer.append(Data("{\"a\"".utf8)).isEmpty)
        let lines = try framer.append(Data(":1}\n{\"b\":2}\n".utf8))
        #expect(lines.map { String(decoding: $0, as: UTF8.self) } == ["{\"a\":1}", "{\"b\":2}"])
    }

    @Test func framerThrowsOnOversizedLine() {
        var framer = LineFramer(maxLine: 8)
        #expect(throws: LineFramer.Overflow.self) { try framer.append(Data("123456789".utf8)) }
        var framer2 = LineFramer(maxLine: 8)
        #expect(throws: LineFramer.Overflow.self) { try framer2.append(Data("123456789\n".utf8)) }
    }

    @Test func framerIsLinearOnManyLines() throws {
        let clock = ContinuousClock()
        var many = LineFramer()
        let chunk = Data(String(repeating: "{\"a\":1}\n", count: 100_000).utf8)
        var manyCount = 0
        let manyTime = try clock.measure { manyCount = try many.append(chunk).count }
        #expect(manyCount == 100_000)
        #expect(manyTime < .seconds(2))

        var big = LineFramer()
        let piece = Data(repeating: 0x61, count: 512 * 1024)
        var total = 0
        let bigTime = try clock.measure {
            for index in 0..<64 {
                var part = piece
                if index == 63 { part.removeLast(); part.append(0x0A) }
                total += try big.append(part).count
            }
        }
        #expect(total == 1)
        #expect(bigTime < .seconds(2))
    }
}
