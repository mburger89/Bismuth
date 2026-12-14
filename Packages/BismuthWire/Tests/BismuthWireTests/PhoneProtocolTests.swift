import Foundation
import Testing
@testable import BismuthWire

@Suite struct PhoneProtocolTests {
    private func decode(_ json: String) throws -> ServerMessage {
        try RemoteProtocol.makeDecoder().decode(ServerMessage.self, from: Data(json.utf8))
    }

    @Test func unknownEventDecodesAsUnknown() throws {
        #expect(try decode(#"{"event":{"someFutureEvent":{"x":1}}}"#) == .event(.unknown))
    }

    @Test func unknownReplyKeepsItsID() throws {
        #expect(try decode(#"{"reply":{"id":7,"_1":{"later":{}}}}"#) == .reply(id: 7, .unknown))
    }

    @Test func knownMessagesKeepTheirEncodedShape() throws {
        let encoder = RemoteProtocol.makeEncoder()
        encoder.outputFormatting.insert(.sortedKeys)
        let reply = try encoder.encode(ServerMessage.reply(id: 3, .refused("no")))
        #expect(String(decoding: reply, as: UTF8.self) == #"{"reply":{"_1":{"refused":{"_0":"no"}},"id":3}}"#)
        let event = try encoder.encode(ServerMessage.event(.chatListChanged))
        #expect(String(decoding: event, as: UTF8.self) == #"{"event":{"chatListChanged":{}}}"#)
        let back = try decode(String(decoding: reply, as: UTF8.self))
        #expect(back == .reply(id: 3, .refused("no")))
    }

    @Test func chatStateShapesAreUnchangedAndUnknownIsIdle() throws {
        let encoder = RemoteProtocol.makeEncoder()
        let step = try RemoteProtocol.makeDecoder().decode(RemoteChatState.self, from: Data(#"{"runningStep":{"step":2,"limit":5}}"#.utf8))
        #expect(step == .runningStep(step: 2, limit: 5))
        #expect(String(decoding: try encoder.encode(RemoteChatState.saveFailed), as: UTF8.self) == #"{"saveFailed":{}}"#)
        for state in [RemoteChatState.idle, .generating, .runningStep(step: 2, limit: 5), .awaitingApproval, .compacting, .saveFailed] {
            let data = try encoder.encode(state)
            #expect(try RemoteProtocol.makeDecoder().decode(RemoteChatState.self, from: data) == state)
        }
        let unknown = try RemoteProtocol.makeDecoder().decode(RemoteChatState.self, from: Data(#"{"paused":{}}"#.utf8))
        #expect(unknown == .idle)
    }

    @Test func negotiatePicksHighestCommon() {
        #expect(RemoteProtocol.negotiate(phone: 2...3, mac: 2...2) == .success(2))
    }

    @Test func negotiateGapSaysWhoUpdates() {
        #expect(RemoteProtocol.negotiate(phone: 1...1, mac: 2...2) == .failure(.updatePhone))
        #expect(RemoteProtocol.negotiate(phone: 3...3, mac: 2...2) == .failure(.updateMac))
    }

    private let invite = PairingInvite(host: "mac.local", addresses: ["192.168.1.2", "fe80::1"], port: 4242,
                                       macName: "Max's Mac", code: "123456", minVersion: 2, maxVersion: 2)

    @Test func pairingInviteLinkRoundTrips() {
        let link = invite.link()
        #expect(link.hasPrefix("bismuth-pair://"))
        #expect(!link.contains("="))
        #expect(PairingInvite(link: link) == invite)
        #expect(PairingInvite(link: link + "==") == invite)
    }

    @Test func pairingInviteRejectsOtherSchemes() {
        #expect(PairingInvite(link: "https://x") == nil)
        #expect(PairingInvite(link: "bismuth-pair://!!!") == nil)
        #expect(PairingInvite(link: "bismuth-pair://" + Data("nope".utf8).base64EncodedString()) == nil)
    }

    @Test func newRequestsRoundTrip() throws {
        let id = UUID()
        let device = PhoneDeviceInfo(name: "iPhone", topic: "app.bismuth", pushToken: "tok", pushEnvironment: .development)
        let requests: [RemoteRequest] = [
            .pair(code: "1", device: device, minVersion: 2, maxVersion: 2),
            .helloPhone(deviceID: id, key: "k", minVersion: 2, maxVersion: 2),
            .registerPush(token: "t", environment: .production, topic: "x"),
            .foreground(true),
            .sendImages(text: "hi", images: [ImageUpload(data: Data([1, 2, 3]), typeHint: "image/png")]),
            .stopChat(chatID: id),
            .switchModel(name: "m", stopRunning: true),
            .forgetThisPhone,
        ]
        for request in requests {
            let message = ClientMessage(id: 1, request: request)
            let back = try RemoteProtocol.makeDecoder().decode(ClientMessage.self, from: RemoteProtocol.makeEncoder().encode(message))
            #expect(back == message)
        }
    }

    @Test func newRepliesRoundTrip() throws {
        let replies: [RemoteReply] = [
            .paired(deviceID: UUID(), key: "k", macName: "Mac"),
            .helloPhone(version: 2, appVersion: "1", macName: "Mac", commands: [RemoteCommandInfo(name: "a", help: "b", takesArgument: false)]),
            .versionMismatch(updatePhone: true),
            .wouldStop(count: 2),
        ]
        for reply in replies {
            let message = ServerMessage.reply(id: 9, reply)
            let back = try RemoteProtocol.makeDecoder().decode(ServerMessage.self, from: RemoteProtocol.makeEncoder().encode(message))
            #expect(back == message)
        }
    }
}
