import Foundation
import Testing
@testable import BismuthWire

@Suite struct VideoClipWireTests {
    private let clip = VideoClip(seconds: 12, start: 0, end: 12, sourcePath: "/Users/someone/Movies/a.mov",
                                 moments: [VideoMoment(seconds: 0, files: ["f1.jpg", "f2.jpg"], startsScene: true),
                                           VideoMoment(seconds: 6, files: ["f3.jpg"], startsScene: false)])

    @Test func olderAttachmentJSONDecodes() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"a","file":"x.png","pixelWidth":1,"pixelHeight":2,"byteCount":3}"#
        let old = try JSONDecoder().decode(ImageAttachment.self, from: Data(json.utf8))
        #expect(old.clip == nil)
        let tool = #"{"call":{"id":"c","name":"t","arguments":{}},"status":"done"}"#
        #expect(try JSONDecoder().decode(ToolBlockRecord.self, from: Data(tool.utf8)).clip == nil)
    }

    @Test func clipRoundTrips() throws {
        let a = ImageAttachment(name: "v", file: "f1.jpg", pixelWidth: 1920, pixelHeight: 1080, byteCount: 9, clip: clip)
        let back = try JSONDecoder().decode(ImageAttachment.self, from: JSONEncoder().encode(a))
        #expect(back == a)
        #expect(back.allFiles == ["f1.jpg", "f2.jpg", "f3.jpg"])
        let record = ToolBlockRecord(call: ToolCall(id: "c", name: "watch_video", arguments: [:]), status: .done, clip: clip)
        #expect(try JSONDecoder().decode(ToolBlockRecord.self, from: JSONEncoder().encode(record)) == record)
        #expect(record.hasModelClip)
    }

    @Test func noClipEncodesToTheOldBytes() throws {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        let id = UUID()
        let a = ImageAttachment(id: id, name: "a", file: "x.png", pixelWidth: 1, pixelHeight: 2, byteCount: 3)
        let text = String(decoding: try enc.encode(a), as: UTF8.self)
        #expect(!text.contains("clip"))
        #expect(text == #"{"byteCount":3,"file":"x.png","id":"\#(id.uuidString)","name":"a","pixelHeight":2,"pixelWidth":1}"#)
        let tool = String(decoding: try enc.encode(ToolBlockRecord(call: ToolCall(id: "c", name: "t", arguments: [:]), status: .done)),
                          as: UTF8.self)
        #expect(!tool.contains("clip"))
    }

    @Test func theClipSizeIsEncodedOnlyWhenSet() throws {
        let enc = JSONEncoder()
        #expect(!String(decoding: try enc.encode(clip), as: UTF8.self).contains("pixel"))
        var sized = clip
        sized.pixelWidth = 1080
        sized.pixelHeight = 1920
        let back = try JSONDecoder().decode(VideoClip.self, from: enc.encode(sized))
        #expect(back == sized && back.pixelWidth == 1080 && back.pixelHeight == 1920)
        let old = #"{"seconds":1,"start":0,"end":1,"moments":[]}"#
        #expect(try JSONDecoder().decode(VideoClip.self, from: Data(old.utf8)).pixelWidth == nil)
    }

    @Test func theSourcePathNeverLeavesInARemoteBlock() throws {
        let a = ImageAttachment(name: "v", file: "f1.jpg", pixelWidth: 1, pixelHeight: 1, byteCount: 1, clip: clip)
        let user = RemoteBlock(block: .user(id: "u", text: "hi", images: [a]))
        let tool = RemoteBlock(block: .tool(id: "t", record: ToolBlockRecord(call: ToolCall(id: "c", name: "watch_video", arguments: [:]),
                                                                             status: .done, clip: clip)))
        for block in [user, tool] {
            let text = String(decoding: try RemoteProtocol.makeEncoder().encode(block), as: UTF8.self)
            #expect(!text.contains("sourcePath"))
            #expect(!text.contains("/Users/someone"))
            #expect(text.contains("f1.jpg") || text.contains("f3.jpg"))
        }
        #expect(RemoteBlock.clipped(.user(id: "u", text: "hi", images: [a])).block.withoutLocalPaths == user.block)
    }

    @Test func aClipEncodesToTheSameBytesAsBeforeItsFieldsWereBoxed() throws {
        let clip = VideoClip(seconds: 12.5, start: 1, end: 9, sourcePath: "/x/v.mov",
                             moments: [VideoMoment(seconds: 1, files: ["a.png", "b.png"], startsScene: true)], pixelWidth: 640, pixelHeight: 360)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(clip), as: UTF8.self)
        #expect(text == #"{"end":9,"moments":[{"files":["a.png","b.png"],"seconds":1,"startsScene":true}],"pixelHeight":360,"pixelWidth":640,"seconds":12.5,"sourcePath":"/x/v.mov","start":1}"#)
        let bare = VideoClip(seconds: 2, start: 0, end: 2, moments: [])
        #expect(String(decoding: try encoder.encode(bare), as: UTF8.self) == #"{"end":2,"moments":[],"seconds":2,"start":0}"#)
        #expect(try JSONDecoder().decode(VideoClip.self, from: encoder.encode(clip)) == clip)
    }

    @Test func aCopyOfAClipDoesNotChangeWhenTheOriginalDoes() {
        var a = VideoClip(seconds: 2, start: 0, end: 2, sourcePath: "/x/v.mov", moments: [])
        let b = a
        a.sourcePath = nil
        a.end = 1
        #expect(b.sourcePath == "/x/v.mov" && b.end == 2)
        #expect(a.sourcePath == nil && a.end == 1)
        #expect(a != b)
        var c = b
        c.sourcePath = "/x/v.mov"
        #expect(c == b, "an equal copy is equal")
    }
}
