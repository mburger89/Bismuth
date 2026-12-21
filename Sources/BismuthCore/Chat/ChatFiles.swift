import Foundation

/// Which files a run of removed blocks leaves unused (a retry or an edit drops everything after a message).
public enum ChatFiles {
    /// File names by the folder that holds them: attachments (pictures, video frames) and page snapshots.
    public struct Names: Equatable, Sendable {
        public var attachments: Set<String> = []
        public var snapshots: Set<String> = []
        public var isEmpty: Bool { attachments.isEmpty && snapshots.isEmpty }
    }

    /// Every file `blocks` refer to: a user message's pictures and video frames, a tool result's frames and saved picture.
    public static func names(in blocks: [ChatBlock]) -> Names {
        var names = Names()
        for block in blocks {
            switch block {
            case .user(_, _, let images):
                for image in images { names.attachments.formUnion(image.allFiles) }
            case .tool(_, let record):
                if let clip = record.clip { names.attachments.formUnion(clip.frameFiles) }
                if let file = record.snapshotFile { names.snapshots.insert((file as NSString).lastPathComponent) }
            default: break
            }
        }
        return names
    }

    /// The files of `removed` that nothing else uses: not a block that stays, and not one of `inUse` (the pictures of queued
    /// messages and of the composer, which can be sent later).
    public static func released(removed: [ChatBlock], remaining: [ChatBlock], inUse: [ImageAttachment]) -> Names {
        var gone = names(in: removed)
        let kept = names(in: remaining)
        gone.attachments.subtract(kept.attachments)
        gone.snapshots.subtract(kept.snapshots)
        for image in inUse { gone.attachments.subtract(image.allFiles) }
        return gone
    }
}
