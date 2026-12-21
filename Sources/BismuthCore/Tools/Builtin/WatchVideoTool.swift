import Foundation

/// Shows the model part of a video as frames with their times. Read-only, in the files group, with the same folder rules as
/// `read_file`; a video the user attached to this chat can also be named by its name.
public struct WatchVideoTool: BismuthTool {
    public static let name = "watch_video"
    /// Most moments one call gives back.
    public static let maxMoments = 16

    public init() {}

    public var spec: ToolSpec {
        ToolSpec(
            name: Self.name,
            description: "Look at part of a video. Returns frames with their times.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string"), "description": .string("File path, or the name of a video in this chat")]),
                    // A string, so a clock time like 2:17 can be written as it is said; the description gives the unit and one example.
                    "start": .object(["type": .string("string"), "description": .string("Start, in seconds (2:17 is 137)")]),
                    "end": .object(["type": .string("string"), "description": .string("End, in seconds (2:17 is 137)")]),
                ]),
                "required": .array([.string("path")]),
            ]),
            isReadOnly: true, group: .files, needsVision: true)
    }

    /// A time argument that could not be read.
    public struct ArgumentProblem: Error, Equatable {
        public let message: String
    }

    /// What a refused time says: the field and what a time looks like.
    static func timeProblem(field: String) -> String {
        "The argument \"\(field)\" must be a time in seconds, like 90, or like 1:30."
    }

    /// Seconds from a number, a numeric string, `m:ss` or `h:mm:ss`. Absent, null and empty give nil.
    public static func seconds(_ value: JSONValue?, name: String) throws -> Double? {
        let bad = ArgumentProblem(message: timeProblem(field: name))
        switch value {
        case nil, .null?: return nil
        case .number(let n)?:
            guard n.isFinite, n >= 0 else { throw bad }
            return n
        case .string(let raw)?:
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return nil }
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard (1...3).contains(parts.count) else { throw bad }
            var total = 0.0
            for (index, part) in parts.enumerated() {
                // Only the last part may have a fraction; no signs or exponents.
                let allowed = index == parts.count - 1 ? "0123456789." : "0123456789"
                guard !part.isEmpty, part.allSatisfy({ allowed.contains($0) }), let n = Double(part), n.isFinite else { throw bad }
                total = total * 60 + n
            }
            return total
        default: throw bad
        }
    }

    /// The attached video a call's `path` names: the argument must have no folder part and match a name exactly. The newest of
    /// the same name wins. Anything that looks like a path is never a name.
    public static func attachedVideo(for call: ToolCall, in videos: [AttachedVideo]) -> AttachedVideo? {
        guard call.name == Self.name, case .string(let raw)? = call.arguments["path"] else { return nil }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix("~") else { return nil }
        if let exact = videos.last(where: { $0.name == name }) { return exact }
        // Only the kind of space (and the Unicode form) may differ, and only one name may match.
        let folded = ReadCheck.spaceFolded(name)
        let near = videos.filter { ReadCheck.spaceFolded($0.name) == folded }
        guard let newest = near.last, Set(near.map(\.name)).count == 1 else { return nil }
        return newest
    }

    public func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        guard case .string(let given)? = call.arguments["path"],
              !given.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ToolOutput(text: "Missing argument: path.", isError: true)
        }
        let start: Double?, end: Double?
        do {
            start = try Self.seconds(call.arguments["start"], name: "start")
            end = try Self.seconds(call.arguments["end"], name: "end")
        } catch let problem as ArgumentProblem {
            return ToolOutput(text: problem.message, isError: true)
        }
        let task = Task.detached { try await Self.watch(call, path: given, start: start, end: end, context: context) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private static func watch(_ call: ToolCall, path: String, start: Double?, end: Double?,
                              context: ToolContext) async throws -> ToolOutput {
        guard let videos = context.videos else { return ToolOutput(text: "Videos can't be opened here.", isError: true) }
        let url: URL
        let name: String
        if let entry = attachedVideo(for: call, in: videos.attached) {
            // The user gave this file to the chat: its own stored path, checked to still be the same video.
            let gone = ToolOutput(text: "The original file of \"\(entry.name)\" is gone.", isError: true)
            guard let stored = entry.sourcePath, FileManager.default.fileExists(atPath: stored) else { return gone }
            let file = URL(fileURLWithPath: stored)
            guard let now = try? await VideoFrames.info(file), abs(now.seconds - entry.seconds) < 0.01,
                  now.width == entry.width, now.height == entry.height else { return gone }
            url = file
            name = entry.name
        } else {
            let verdict = ReadCheck.verdict(path, subject: .file, context: context)
            if let text = verdict.failure { return ToolOutput(text: text, isError: true) }
            guard let u = verdict.url else { return ToolOutput(text: "Cannot read \(path).", isError: true) }
            url = u
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
                return ToolOutput(text: "No such file: \(path)", isError: true)
            }
            if isDir.boolValue { return ToolOutput(text: "\(path) is a folder. Use list_directory.", isError: true) }
            // A named pipe or device could make the reader wait for ever.
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                return ToolOutput(text: "\(path) is not a regular file.", isError: true)
            }
            name = url.lastPathComponent
        }
        do {
            let info = try await VideoFrames.info(url)
            let from = start ?? 0
            let to = min(end ?? info.seconds, info.seconds)
            if let start, let end, end < start { throw VideoError.badRange }
            guard from < max(info.seconds, 0.001) else { throw VideoError.badRange }
            let pulled = try await VideoFrames.pull(url, range: from...max(from, to), moments: maxMoments)
            return try keep(pulled.moments, info: info, start: from, end: max(from, to), name: name, chatID: context.chatID, store: videos.store)
        } catch let error as VideoError {
            return ToolOutput(text: error.userMessage, isError: true)
        }
    }

    /// Saves the frames in the chat's folder; any failure or a Stop removes what was saved.
    private static func keep(_ moments: [PulledMoment], info: VideoInfo, start: Double, end: Double, name: String,
                             chatID: UUID, store: AttachmentStore) throws -> ToolOutput {
        var saved: [String] = []
        do {
            var kept: [VideoMoment] = []
            for moment in moments {
                try Task.checkCancellation()
                var files: [String] = []
                for frame in moment.frames {
                    let file = try store.saveFrame(frame, chatID: chatID)
                    saved.append(file)
                    files.append(file)
                }
                kept.append(VideoMoment(seconds: moment.seconds, files: files, startsScene: moment.startsScene))
            }
            try Task.checkCancellation()
            let clip = VideoClip(seconds: info.seconds, start: start, end: end, sourcePath: nil, moments: kept,
                                 pixelWidth: info.width, pixelHeight: info.height)
            let text = "Frames from \(ClipPolicy.timeText(start)) to \(ClipPolicy.timeText(end)) of \"\(name)\", \(ClipPolicy.timeText(info.seconds))."
            return ToolOutput(text: text, clipForModel: clip)
        } catch {
            for file in saved { try? FileManager.default.removeItem(at: store.url(chatID: chatID, file: file)) }
            if error is CancellationError { throw error }
            return ToolOutput(text: VideoError.unreadable.userMessage, isError: true)
        }
    }
}
