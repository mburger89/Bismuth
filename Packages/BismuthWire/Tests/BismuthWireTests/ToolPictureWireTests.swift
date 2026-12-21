import Foundation
import Testing
@testable import BismuthWire

@Suite struct ToolPictureWireTests {
    private func record(name: String = "read_file", status: ToolStatus = .done, snapshot: String? = "a.jpg",
                        origin: ToolOrigin? = nil, hidden: Bool? = nil, modelImage: Bool? = nil) -> ToolBlockRecord {
        ToolBlockRecord(call: ToolCall(id: "c1", name: name, arguments: [:]), status: status, snapshotFile: snapshot,
                        origin: origin, pictureHidden: hidden, modelImage: modelImage)
    }

    private let mcp = ToolOrigin(server: "s", tool: "t", outsideContent: false, unsandboxed: false)

    @Test func recordPictureFieldsRoundTrip() throws {
        let original = record(hidden: true, modelImage: true)
        let data = try RemoteProtocol.makeEncoder().encode(original)
        let back = try RemoteProtocol.makeDecoder().decode(ToolBlockRecord.self, from: data)
        #expect(back == original)
        #expect(back.pictureHidden == true)
        #expect(back.modelImage == true)
    }

    @Test func nilPictureFieldsAreNotWritten() throws {
        let data = try RemoteProtocol.makeEncoder().encode(record())
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("pictureHidden"))
        #expect(!text.contains("modelImage"))
    }

    @Test func olderToolRecordDecodes() throws {
        let json = #"{"call":{"id":"c","name":"mcp__s__t","arguments":{}},"status":"done","snapshotFile":"a.jpg","origin":{"server":"s","tool":"t","outsideContent":false,"unsandboxed":false}}"#
        let old = try RemoteProtocol.makeDecoder().decode(ToolBlockRecord.self, from: Data(json.utf8))
        #expect(old.pictureHidden == nil)
        #expect(old.modelImage == nil)
        #expect(old.hasModelImage)
        let look = #"{"call":{"id":"c","name":"web_look","arguments":{}},"status":"done","snapshotFile":"a.jpg"}"#
        let page = try RemoteProtocol.makeDecoder().decode(ToolBlockRecord.self, from: Data(look.utf8))
        #expect(page.hasModelImage)
    }

    @Test func readFileWithModelImageHasModelImage() {
        #expect(record(modelImage: true).hasModelImage)
    }

    @Test func readFileWithoutModelImageHasNone() {
        #expect(!record().hasModelImage)
        #expect(!record(modelImage: true).with(status: .failed).hasModelImage)
        #expect(!record(snapshot: nil, modelImage: true).hasModelImage)
        #expect(record(origin: mcp).hasModelImage)
    }

    @Test func chatRecordHidesToolPicturesRoundTrips() throws {
        var chat = ChatRecord(title: "t", blocks: [.user(id: "u", text: "hi", images: [])])
        let plain = try RemoteProtocol.makeEncoder().encode(chat)
        #expect(!String(decoding: plain, as: UTF8.self).contains("hidesToolPictures"))
        #expect(try RemoteProtocol.makeDecoder().decode(ChatRecord.self, from: plain).hidesToolPictures == nil)
        chat.hidesToolPictures = true
        let data = try RemoteProtocol.makeEncoder().encode(chat)
        let back = try RemoteProtocol.makeDecoder().decode(ChatRecord.self, from: data)
        #expect(back.hidesToolPictures == true)
        #expect(back.extraFields["hidesToolPictures"] == nil)
    }

    @Test func pictureRequestsRoundTrip() throws {
        for request: RemoteRequest in [.toolPicture(blockID: "b1"), .setPictureHidden(blockID: "b1", hidden: true)] {
            let line = try RemoteProtocol.line(ClientMessage(id: 5, request: request))
            let back = try RemoteProtocol.makeDecoder().decode(ClientMessage.self, from: line)
            #expect(back.request == request)
        }
    }

    @Test func pictureReplyRoundTrips() throws {
        let reply = RemoteReply.picture(blockID: "b1", jpeg: Data([0xFF, 0xD8, 0x01]))
        let line = try RemoteProtocol.line(ServerMessage.reply(id: 2, reply))
        let back = try RemoteProtocol.makeDecoder().decode(ServerMessage.self, from: line)
        guard case .reply(2, let got) = back else { Issue.record("not a reply"); return }
        #expect(got == reply)
        #expect(RemoteReply.knownCases.contains("picture"))
    }

    @Test func negotiateV3PhoneWithV4MacPicks3() {
        #expect(RemoteProtocol.negotiate(phone: 2...3, mac: 2...4) == .success(3))
    }
}

private extension ToolBlockRecord {
    func with(status: ToolStatus) -> ToolBlockRecord { var copy = self; copy.status = status; return copy }
}
