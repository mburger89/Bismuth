@testable import BismuthCore
import Foundation
import Testing

/// `mayHaveVideo` lets a send skip its pass for videos: it must be true whenever a block carries one.
@Suite struct ChatLogVideoFlagTests {
    private static let clip = VideoClip(seconds: 4, start: 0, end: 4, moments: [VideoMoment(seconds: 0, files: ["f.png"], startsScene: true)])
    private static func video() -> ImageAttachment {
        ImageAttachment(name: "v.mp4", file: "f.png", pixelWidth: 10, pixelHeight: 10, byteCount: 1, clip: clip)
    }
    private static func picture() -> ImageAttachment {
        ImageAttachment(name: "p.png", file: "p.png", pixelWidth: 10, pixelHeight: 10, byteCount: 1)
    }
    private static let call = ToolCall(id: "c1", name: "watch_video", arguments: [:])

    @Test func aChatWithNoVideoSaysSo() {
        var log = ChatLog()
        #expect(!log.mayHaveVideo)
        log.appendUser("hi")
        log.appendUser("a picture", images: [Self.picture()])
        let id = log.appendToolCall(ToolCall(id: "c0", name: "read_file", arguments: [:]))
        log.updateTool(id) { $0.status = .done; $0.result = "x" }
        #expect(!log.mayHaveVideo)
    }

    @Test func aVideoInAMessageSetsIt() {
        var log = ChatLog()
        log.appendUser("look", images: [Self.video()])
        #expect(log.mayHaveVideo)
    }

    @Test func aWatchStepSetsItWhenItsFramesLand() {
        var log = ChatLog()
        let id = log.appendToolCall(Self.call)
        #expect(!log.mayHaveVideo)
        log.updateTool(id) { $0.status = .done; $0.clip = Self.clip }
        #expect(log.mayHaveVideo)
    }

    @Test func aLoadedChatWithVideosSetsIt() {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "x", images: [Self.video()])]
        #expect(ChatLog(blocks: blocks).mayHaveVideo)
        #expect(!ChatLog(blocks: [.user(id: "u1", text: "x", images: [])]).mayHaveVideo)
    }
}
