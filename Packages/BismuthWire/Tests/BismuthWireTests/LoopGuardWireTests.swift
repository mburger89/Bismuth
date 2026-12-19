import Foundation
import Testing
@testable import BismuthWire

@Suite struct LoopGuardWireTests {
    /// The flags as an older server wrote them: no pause field.
    private struct OldFlags: Codable, Equatable {
        var generating: Bool
        var stopping: Bool
        var compacting: Bool
        var thinking: Bool
    }

    private let baseJSON = #"{"generating":true,"stopping":false,"compacting":false,"thinking":false}"#

    @Test func flagsWithPauseRoundTrip() throws {
        let flags = RemoteFlags(generating: true, pausedNoticeID: "n7")
        let data = try RemoteProtocol.makeEncoder().encode(flags)
        #expect(try RemoteProtocol.makeDecoder().decode(RemoteFlags.self, from: data) == flags)
    }

    @Test func defaultFlagsCarryNoPauseKey() throws {
        let data = try RemoteProtocol.makeEncoder().encode(RemoteFlags())
        #expect(!String(decoding: data, as: UTF8.self).contains("pausedNoticeID"))
    }

    @Test func continueReplyRoundTrip() throws {
        let line = try RemoteProtocol.line(ClientMessage(id: 3, request: .continueReply))
        let back = try RemoteProtocol.makeDecoder().decode(ClientMessage.self, from: line)
        #expect(back.request == .continueReply)
        #expect(back.id == 3)
    }

    @Test func flagsWithoutPauseDecodeAsNil() throws {
        let flags = try RemoteProtocol.makeDecoder().decode(RemoteFlags.self, from: Data(baseJSON.utf8))
        #expect(flags.pausedNoticeID == nil)
        #expect(flags.generating)
    }

    @Test func olderShapeIgnoresThePauseKey() throws {
        let json = String(baseJSON.dropLast()) + #","pausedNoticeID":"n7"}"#
        let old = try RemoteProtocol.makeDecoder().decode(OldFlags.self, from: Data(json.utf8))
        #expect(old == OldFlags(generating: true, stopping: false, compacting: false, thinking: false))
    }
}
