import Foundation

/// A chat written out as text, for an agent that takes it over without the earlier messages: after an edit or a retry, or when
/// the program no longer has the conversation. Only what was said goes in; thinking, notices and tool rows stay out.
public enum ChatTranscript {
    /// The chat so far in front of `message`, or `message` alone when nothing was said before it. `sending` are the pictures
    /// that go along (`pictures(of:limit:)`); every other picture, and every video, is named where it was.
    public static func text(of blocks: [ChatBlock], before message: String, sending: [ImageAttachment] = []) -> String {
        let sent = Set(sending.map(\.id))
        var paragraphs: [String] = []
        for block in blocks {
            switch block {
            case .user(_, let text, let attachments):
                var lines = text.isEmpty ? [] : [text]
                for attachment in attachments {
                    if attachment.clip != nil {
                        lines.append("[video: \(attachment.name)]")
                    } else if !sent.contains(attachment.id) {
                        lines.append("[picture: \(attachment.name)]")
                    }
                }
                let said = lines.joined(separator: "\n")
                paragraphs.append(said.isEmpty ? "User:" : "User: " + said)
            case .assistantText(_, let text, _):
                if !text.isEmpty { paragraphs.append("Assistant: " + text) }
            case .thinking, .notice, .tool, .compaction:
                break
            }
        }
        guard !paragraphs.isEmpty else { return message }
        return (["Earlier in this chat:"] + paragraphs + ["The next message:", message]).joined(separator: "\n\n")
    }

    /// The pictures of the user's messages, newest first, at most `limit`. Videos are never among them.
    public static func pictures(of blocks: [ChatBlock], limit: Int) -> [ImageAttachment] {
        var found: [ImageAttachment] = []
        for block in blocks.reversed() {
            guard case .user(_, _, let attachments) = block else { continue }
            for attachment in attachments.reversed() where attachment.clip == nil {
                if found.count >= limit { return found }
                found.append(attachment)
            }
        }
        return found
    }
}
