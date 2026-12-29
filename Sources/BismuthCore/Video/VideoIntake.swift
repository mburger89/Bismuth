import Foundation

/// Turns a video file into an ``ImageAttachment`` whose frames are stored in the chat's folder. The video itself is only read.
public enum VideoIntake {
    /// Moments whose first frame is read for text.
    static let textMoments = 16

    /// Pulls up to ``VideoFrames/maxMoments`` moments, keeps their frames as files, and reads the text in the first frames of
    /// at most 16 of them (scene starts first). Runs off the caller's actor and stops when cancelled; a stopped or failed
    /// intake leaves no files behind.
    public static func ingest(_ url: URL, name: String, chatID: UUID, store: AttachmentStore) async throws -> ImageAttachment {
        try await ingest(url, name: name, chatID: chatID, store: store, readsText: true)
    }

    /// As ``ingest(_:name:chatID:store:)``, optionally leaving the text to ``readText(_:chatID:store:)``, so the frames are ready
    /// without waiting for Vision (which can take a minute the first time a picture shape is seen).
    public static func ingest(_ url: URL, name: String, chatID: UUID, store: AttachmentStore, readsText: Bool) async throws -> ImageAttachment {
        let (info, pulled) = try await VideoFrames.pull(url, range: nil, moments: VideoFrames.maxMoments)
        guard !pulled.isEmpty else { throw VideoError.noPicture }
        var saved: [String] = []
        func removeSaved() {
            for file in saved { try? FileManager.default.removeItem(at: store.url(chatID: chatID, file: file)) }
        }
        do {
            var moments: [VideoMoment] = []
            var bytes = 0
            for moment in pulled {
                try Task.checkCancellation()
                var files: [String] = []
                for frame in moment.frames {
                    let file = try store.saveFrame(frame, chatID: chatID)
                    saved.append(file)
                    files.append(file)
                    bytes += frame.count
                }
                moments.append(VideoMoment(seconds: moment.seconds, files: files, startsScene: moment.startsScene))
            }
            guard let first = moments.first?.files.first else { throw VideoError.noPicture }
            let clip = VideoClip(seconds: info.seconds, start: 0, end: info.seconds, sourcePath: url.path, moments: moments,
                             pixelWidth: info.width, pixelHeight: info.height)
            var attachment = ImageAttachment(name: name, file: first, pixelWidth: info.width, pixelHeight: info.height,
                                             byteCount: bytes, clip: clip)
            if readsText {
                attachment.keepText(try await readText(clip, chatID: chatID, store: store))
            }
            try Task.checkCancellation()
            return attachment
        } catch {
            removeSaved()
            throw error
        }
    }

    /// Which moments are read for text: scene starts first, then the rest in time order, at most 16.
    static func textMomentIndices(_ moments: [VideoMoment]) -> [Int] {
        let order = moments.indices.filter { moments[$0].startsScene } + moments.indices.filter { !moments[$0].startsScene }
        return order.prefix(textMoments).sorted()
    }

    /// The text of the chosen frames, in time order, each line once; nil when a frame couldn't be read and the
    /// others gave no text.
    public static func readText(_ clip: VideoClip, chatID: UUID, store: AttachmentStore) async throws -> String? {
        let chosen = textMomentIndices(clip.moments)
        let reads = try await withThrowingTaskGroup(of: (Int, String?).self) { group in
            for index in chosen {
                guard let file = clip.moments[index].files.first else { continue }
                let url = store.url(chatID: chatID, file: file)
                group.addTask { (index, await TextRecognizer.recognize(url)) }
            }
            var found: [(Int, String?)] = []
            for try await read in group { found.append(read) }
            try Task.checkCancellation()
            return found.sorted { $0.0 < $1.0 }
        }
        var seen: Set<String> = []
        var lines: [String] = []
        for (_, text) in reads {
            for line in (text ?? "").split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty, seen.insert(trimmed).inserted { lines.append(trimmed) }
            }
        }
        if lines.isEmpty, reads.contains(where: { $0.1 == nil }) { return nil }
        return lines.joined(separator: "\n")
    }
}
