import Foundation
import Testing
@testable import BismuthWire

@Suite struct QueueWireTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try RemoteProtocol.makeDecoder().decode(T.self, from: RemoteProtocol.makeEncoder().encode(value))
    }

    private func decode(_ json: String) throws -> ServerMessage {
        try RemoteProtocol.makeDecoder().decode(ServerMessage.self, from: Data(json.utf8))
    }

    @Test func queueItemRoundTrips() throws {
        let item = RemoteQueueItem(id: "q1", text: "hi", imageCount: 2, state: .taken, takenBy: "iPhone")
        #expect(try roundTrip(item) == item)
        let plain = RemoteQueueItem(id: "q2", text: "yo", imageCount: 0, state: .queued)
        #expect(try roundTrip(plain) == plain)
        #expect(plain.takenBy == nil)
    }

    @Test func newRequestsRoundTrip() throws {
        for request in [RemoteRequest.steerQueued(itemID: "a"), .deleteQueued(itemID: "b"), .takeQueued(itemID: "c"), .confirmTaken(itemID: "d")] {
            #expect(try roundTrip(ClientMessage(id: 1, request: request)).request == request)
        }
    }

    @Test func queuedAndTakenRepliesRoundTrip() throws {
        for reply in [RemoteReply.queued(itemID: "a"), .takenMessage(itemID: "b", text: "t", imageCount: 1)] {
            let line = try RemoteProtocol.line(ServerMessage.reply(id: 4, reply))
            #expect(try RemoteProtocol.makeDecoder().decode(ServerMessage.self, from: line) == .reply(id: 4, reply))
        }
    }

    @Test func queueChangedEventRoundTrips() throws {
        let event = RemoteEvent.queueChanged([RemoteQueueItem(id: "a", text: "x", imageCount: 0, state: .steering)])
        let line = try RemoteProtocol.line(ServerMessage.event(event))
        #expect(try RemoteProtocol.makeDecoder().decode(ServerMessage.self, from: line) == .event(event))
    }

    @Test func snapshotWithoutQueueDecodesAsNil() throws {
        let snapshot = RemoteSnapshot(chatID: UUID(), title: "t", modelName: nil, card: TaskCard(), blocks: [],
                                      hasMoreBefore: false, flags: RemoteFlags(), permissionLevel: nil, loadLine: nil)
        #expect(snapshot.queue == nil)
        let data = try RemoteProtocol.makeEncoder().encode(snapshot)
        #expect(!String(decoding: data, as: UTF8.self).contains("queue"))
        #expect(try RemoteProtocol.makeDecoder().decode(RemoteSnapshot.self, from: data).queue == nil)
        var withQueue = snapshot
        withQueue.queue = [RemoteQueueItem(id: "a", text: "x", imageCount: 0, state: .queued)]
        #expect(try roundTrip(withQueue) == withQueue)
    }

    @Test func remoteBlockWithoutSteeredDecodesAsNil() throws {
        let block = RemoteBlock(block: .user(id: "u", text: "hi", images: []))
        let data = try RemoteProtocol.makeEncoder().encode(block)
        #expect(try RemoteProtocol.makeDecoder().decode(RemoteBlock.self, from: data).steered == nil)
        let steered = RemoteBlock(block: block.block, steered: true)
        #expect(try roundTrip(steered).steered == true)
    }

    @Test func flagsWithoutProgressDecodeAsNil() throws {
        let json = #"{"generating":false,"stopping":false,"compacting":true,"thinking":false}"#
        #expect(try RemoteProtocol.makeDecoder().decode(RemoteFlags.self, from: Data(json.utf8)).compactionProgress == nil)
        let flags = RemoteFlags(compacting: true, compactionProgress: 0.5)
        #expect(try roundTrip(flags) == flags)
    }

    @Test func recordWithoutSteeredIDsDecodes() throws {
        let record = ChatRecord(title: "t", blocks: [.user(id: "u", text: "hi", images: [])])
        let data = try RemoteProtocol.makeEncoder().encode(record)
        #expect(!String(decoding: data, as: UTF8.self).contains("steeredUserIDs"))
        var back = try RemoteProtocol.makeDecoder().decode(ChatRecord.self, from: data)
        #expect(back.steeredUserIDs == nil)
        back.steeredUserIDs = ["u"]
        let again = try RemoteProtocol.makeDecoder().decode(ChatRecord.self, from: RemoteProtocol.makeEncoder().encode(back))
        #expect(again.steeredUserIDs == ["u"])
        #expect(again.extraFields.isEmpty)
    }

    @Test func versionsAre3And2to3() {
        #expect(RemoteProtocol.version == 3)
        #expect(RemoteProtocol.phoneVersions == 2...3)
    }

    @Test func negotiateV2PhoneWithV3MacPicks2() {
        #expect(RemoteProtocol.negotiate(phone: 2...2, mac: 2...3) == .success(2))
    }
}
