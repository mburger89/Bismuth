import Foundation
import Testing
@testable import BismuthCore

@Suite struct ChatFilesTests {
    static func video(_ files: [String]) -> ImageAttachment {
        let clip = VideoClip(seconds: 2, start: 0, end: 2, sourcePath: "/x/v.mov",
                             moments: [VideoMoment(seconds: 0, files: files, startsScene: true)])
        return ImageAttachment(name: "v", file: files[0], pixelWidth: 10, pixelHeight: 10, byteCount: 1, clip: clip)
    }

    static func picture(_ file: String) -> ImageAttachment {
        ImageAttachment(name: file, file: file, pixelWidth: 10, pixelHeight: 10, byteCount: 1)
    }

    static func tool(_ id: String, snapshot: String? = nil, frames: [String]? = nil) -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: id, name: "watch_video", arguments: [:]), status: .done,
                                              snapshotFile: snapshot, clip: frames.map { video($0).clip! }))
    }

    @Test func removedBlocksReleaseTheirFramesPicturesAndAttachments() {
        let removed: [ChatBlock] = [.user(id: "u2", text: "", images: [Self.video(["f1", "f2"]), Self.picture("p1")]),
                                    Self.tool("t1", snapshot: "s1.jpg", frames: ["t1a", "t1b"])]
        let kept: [ChatBlock] = [.user(id: "u1", text: "", images: [Self.picture("p0")])]
        let released = ChatFiles.released(removed: removed, remaining: kept, inUse: [])
        #expect(released.attachments == ["f1", "f2", "p1", "t1a", "t1b"])
        #expect(released.snapshots == ["s1.jpg"])
    }

    @Test func aFileAStayingBlockStillUsesIsKept() {
        let removed: [ChatBlock] = [.user(id: "u2", text: "", images: [Self.picture("shared"), Self.picture("gone")]),
                                    Self.tool("t1", snapshot: "look.jpg")]
        let kept: [ChatBlock] = [.user(id: "u1", text: "", images: [Self.picture("shared")]), Self.tool("t0", snapshot: "look.jpg")]
        let released = ChatFiles.released(removed: removed, remaining: kept, inUse: [])
        #expect(released.attachments == ["gone"])
        #expect(released.snapshots.isEmpty)
    }

    @Test func aQueuedMessageOrTheComposerKeepsItsFiles() {
        let queued = Self.video(["q1", "q2"])
        let removed: [ChatBlock] = [.user(id: "u2", text: "", images: [queued, Self.picture("p")])]
        let released = ChatFiles.released(removed: removed, remaining: [], inUse: [queued])
        #expect(released.attachments == ["p"])
    }

    @Test func nothingRemovedReleasesNothing() {
        #expect(ChatFiles.released(removed: [], remaining: [.user(id: "u", text: "", images: [Self.picture("p")])], inUse: []).isEmpty)
    }
}
