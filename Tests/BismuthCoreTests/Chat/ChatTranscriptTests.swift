import Foundation
import Testing
@testable import BismuthCore

@Suite struct ChatTranscriptTests {
    private func image(_ name: String, video: Bool = false) -> ImageAttachment {
        ImageAttachment(name: name, file: name, pixelWidth: 1, pixelHeight: 1, byteCount: 1,
                        clip: video ? VideoClip(seconds: 1, start: 0, end: 1, moments: []) : nil)
    }

    @Test func transcriptExact() {
        let call = ToolCall(id: "c", name: "WebSearch", arguments: [:])
        let blocks: [ChatBlock] = [
            .user(id: "u1", text: "First question\n\nsecond paragraph"),
            .thinking(id: "t2", text: "thought"),
            .assistantText(id: "a3", text: "Looking.", modelName: "m"),
            .tool(id: "k4", record: ToolBlockRecord(call: call, status: .done, result: "result")),
            .assistantText(id: "a5", text: "  Answer\n\n\n- one", modelName: "m"),
            .notice(id: "n6", kind: .info, text: "Stopped."),
            .compaction(id: "c7", record: CompactionRecord(summary: "s", summarySkipped: false, covered: [], clipped: [],
                                                           coveredSteps: 0, trigger: .manual, modelName: "m", at: Date())),
            .user(id: "u8", text: "Thanks"),
        ]
        #expect(ChatTranscript.text(of: blocks, before: "What now?\n\nTell me") == """
            Earlier in this chat:

            User: First question

            second paragraph

            Assistant: Looking.

            Assistant:   Answer


            - one

            User: Thanks

            The next message:

            What now?

            Tell me
            """)
    }

    @Test func nothingEarlierLeavesTheMessageAlone() {
        #expect(ChatTranscript.text(of: [], before: "Hi") == "Hi")
        #expect(ChatTranscript.text(of: [.notice(id: "n1", kind: .error, text: "x")], before: "Hi") == "Hi")
    }

    @Test func transcriptPictures() {
        let a = image("a.png"), b = image("b.png"), c = image("c.png"), d = image("d.png")
        let clip = image("walk.mov", video: true)
        let blocks: [ChatBlock] = [
            .user(id: "u1", text: "one", images: [a, b]),
            .assistantText(id: "a2", text: "ok", modelName: "m"),
            .user(id: "u3", text: "", images: [c, clip, d]),
        ]
        #expect(ChatTranscript.pictures(of: blocks, limit: 3) == [d, c, b])
        #expect(ChatTranscript.pictures(of: blocks, limit: 9) == [d, c, b, a])
        #expect(ChatTranscript.pictures(of: blocks, limit: 0).isEmpty)
        let sent = ChatTranscript.pictures(of: blocks, limit: 3)
        #expect(ChatTranscript.text(of: blocks, before: "go", sending: sent) == """
            Earlier in this chat:

            User: one
            [picture: a.png]

            Assistant: ok

            User: [video: walk.mov]

            The next message:

            go
            """)
    }

    @Test func exactlyThePicturesLeftOutAreNamed() {
        let images = (0..<5).map { image("p\($0).png") }
        let blocks: [ChatBlock] = [.user(id: "u1", text: "x", images: Array(images[0..<2])),
                                   .user(id: "u2", text: "y", images: Array(images[2...]))]
        for limit in 0...6 {
            let sent = ChatTranscript.pictures(of: blocks, limit: limit)
            let text = ChatTranscript.text(of: blocks, before: "go", sending: sent)
            for picture in images {
                #expect(text.contains("[picture: \(picture.name)]") != sent.contains(picture))
            }
        }
        // Without a list of what goes along, every picture is named.
        #expect(ChatTranscript.text(of: blocks, before: "go").components(separatedBy: "[picture: ").count == images.count + 1)
    }
}
