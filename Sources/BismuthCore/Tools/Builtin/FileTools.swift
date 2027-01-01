import Foundation

/// Reads a text file, a window of lines at a time, inside the folders the user allows.
public struct ReadFileTool: BismuthTool {
    public init() {}

    public var spec: ToolSpec {
        ToolSpec(
            name: "read_file",
            description: "Read a text file or an image. Long text files are cut; the result says which offset to continue from.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string"), "description": .string("File path")]),
                    "offset": .object(["type": .string("integer"), "description": .string("First line to read, 1-based")]),
                    "limit": .object(["type": .string("integer"), "description": .string("Number of lines to read")]),
                ]),
                "required": .array([.string("path")]),
            ]),
            isReadOnly: true, group: .files)
    }

    public func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        guard case .string(let path)? = call.arguments["path"] else {
            return ToolOutput(text: "Missing argument: path.", isError: true)
        }
        let offset: Int
        let limit: Int?
        do {
            offset = try intArgument(call.arguments["offset"], name: "offset").map { max(1, $0) } ?? 1
            limit = try intArgument(call.arguments["limit"], name: "limit").map { max(1, $0) }
        } catch let error as ArgumentError {
            return ToolOutput(text: error.message, isError: true)
        }
        return await Task.detached {
            await Self.read(path: path, offset: offset, limit: limit, context: context)
        }.value
    }

    /// The image read, or nil when the file is not an image this read can hand over (then it reads as any file).
    private static func readImage(_ url: URL, path: String, images: ToolImages, budgetChars: Int) async -> ToolOutput? {
        guard ImageIntake.imageExtensions.contains(url.pathExtension.lowercased()),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, (values.fileSize ?? .max) <= ImageIntake.maxFileBytes,
              let data = try? Data(contentsOf: url),
              let ready = ImageIntake.modelReady(data, typeHint: nil),
              let saved = try? images.save(ready.data, ready.ext) else { return nil }
        if images.canSee { return ToolOutput(text: "", imageForModel: saved) }
        let recognized = await TextRecognizer.recognize(saved)
        return ToolOutput(text: ImagePolicy.textOnlyContent(name: (path as NSString).lastPathComponent,
                                                            recognized: recognized, budgetChars: budgetChars),
                          imageShown: saved)
    }

    private static func read(path: String, offset: Int, limit: Int?, context: ToolContext) async -> ToolOutput {
        let url: URL
        let verdict = ReadCheck.verdict(path, subject: .file, context: context)
        if let text = verdict.failure { return ToolOutput(text: text, isError: true) }
        guard let u = verdict.url else { return ToolOutput(text: "Cannot read \(path).", isError: true) }
        url = u
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return ToolOutput(text: "No such file: \(path)", isError: true)
        }
        if isDir.boolValue {
            return ToolOutput(text: "\(path) is a folder. Use list_directory.", isError: true)
        }
        // Opening a named pipe waits for a writer that may never come.
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return ToolOutput(text: "\(path) is not a regular file.", isError: true)
        }
        if VideoFrames.extensions.contains(url.pathExtension.lowercased()),
           let values = try? url.resourceValues(forKeys: [.isRegularFileKey]), values.isRegularFile == true,
           let info = try? await VideoFrames.info(url) {
            var text = "Video, \(ClipPolicy.timeText(info.seconds)), \(info.width)x\(info.height)."
            if context.images?.canSee == true { text += " Use watch_video to see it." }
            return ToolOutput(text: text)
        }
        if let images = context.images,
           let out = await readImage(url, path: path, images: images, budgetChars: max(1, context.resultBudgetTokens * 4)) {
            return out
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return ToolOutput(text: "Cannot read \(path).", isError: true)
        }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 8192)) ?? Data()
        if head.contains(0) {
            let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? head.count
            return ToolOutput(text: "Binary file, \(size) bytes. Not shown.")
        }
        try? handle.seek(toOffset: 0)

        var scan = LineScan(offset: offset, limit: limit, maxChars: max(1, context.resultBudgetTokens * 4))
        while let chunk = (try? handle.read(upToCount: 65_536)) ?? nil, !chunk.isEmpty {
            scan.feed(chunk)
            if scan.gaveUpCounting { break }
        }
        return scan.finish(path: path)
    }
}

/// Reads lines in chunks, keeping only the requested window, so a huge file never sits in memory.
private struct LineScan {
    /// How far past the stopping point to keep counting lines, so the note can say exactly how many remain.
    static let countingCap = 8 * 1_024 * 1_024

    let offset: Int
    let limit: Int?
    let maxChars: Int
    var out = ""
    var used = 0
    var lineNo = 0
    var current = Data()
    var currentCut = false
    var stopped = false
    var trailingPartial = false
    var countedBytes = 0
    var gaveUpCounting = false
    var sawAny = false

    init(offset: Int, limit: Int?, maxChars: Int) {
        self.offset = offset
        self.limit = limit
        self.maxChars = maxChars
    }

    mutating func feed(_ chunk: Data) {
        sawAny = true
        var i = chunk.startIndex
        let end = chunk.endIndex
        while i < end {
            if stopped {
                var n = 0
                for byte in chunk[i..<end] where byte == 10 { n += 1 }
                lineNo += n
                trailingPartial = chunk.last != 10
                countedBytes += end - i
                if countedBytes > Self.countingCap { gaveUpCounting = true }
                return
            }
            if let nl = chunk[i..<end].firstIndex(of: 10) {
                append(chunk[i..<nl])
                finishLine()
                i = nl + 1
            } else {
                append(chunk[i..<end])
                i = end
            }
        }
    }

    private mutating func append(_ slice: Data) {
        // Skipped lines are not kept.
        guard lineNo + 1 >= offset else { return }
        let room = maxChars * 4 - current.count
        if slice.count > room {
            current += slice.prefix(max(0, room))
            currentCut = true
        } else {
            current += slice
        }
    }

    private mutating func finishLine() {
        lineNo += 1
        defer { current = Data(); currentCut = false }
        guard lineNo >= offset else { return }
        var text = String(decoding: current, as: UTF8.self)
        var cut = currentCut
        if text.count > maxChars { text = String(text.prefix(maxChars)); cut = true }
        if cut { text += "[line cut at \(maxChars) characters]" }
        let piece = text + "\n"
        if used > 0 && out.count + piece.count > maxChars { stopped = true; return }
        out += piece
        used += 1
        if let limit, used >= limit { stopped = true }
    }

    mutating func finish(path: String) -> ToolOutput {
        if !stopped && !current.isEmpty {
            // The last line has no trailing newline.
            finishLine()
            if !stopped, out.hasSuffix("\n") { out.removeLast() }
        } else if stopped, !gaveUpCounting, trailingPartial {
            lineNo += 1
        }
        if used == 0 {
            return ToolOutput(text: "The file has \(lineNo) lines; offset \(offset) is past the end.", isError: true)
        }
        if stopped {
            let next = offset + used
            if gaveUpCounting {
                out += "[… more lines. Call read_file with offset \(next).]"
            } else {
                let remaining = lineNo - (next - 1)
                if remaining > 0 { out += "[… \(remaining) more lines. Call read_file with offset \(next).]" }
            }
        }
        return ToolOutput(text: out)
    }
}

/// Lists a folder's entries: sorted, folders marked with a trailing slash, at most 500.
public struct ListDirectoryTool: BismuthTool {
    public init() {}

    public var spec: ToolSpec {
        ToolSpec(
            name: "list_directory",
            description: "List the entries of a folder. Folders end with a slash.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string"), "description": .string("Folder path")]),
                ]),
                "required": .array([.string("path")]),
            ]),
            isReadOnly: true, group: .files)
    }

    public func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        guard case .string(let path)? = call.arguments["path"] else {
            return ToolOutput(text: "Missing argument: path.", isError: true)
        }
        return await Task.detached { Self.list(path: path, context: context) }.value
    }

    private static func list(path: String, context: ToolContext) -> ToolOutput {
        let url: URL
        let verdict = ReadCheck.verdict(path, subject: .folder, context: context)
        if let text = verdict.failure { return ToolOutput(text: text, isError: true) }
        guard let u = verdict.url else { return ToolOutput(text: "Cannot list \(path).", isError: true) }
        url = u
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return ToolOutput(text: "No such folder: \(path)", isError: true)
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            return ToolOutput(text: "Cannot list \(path).", isError: true)
        }
        let sorted = names.sorted()
        let shown = sorted.prefix(500).map { name -> String in
            var d: ObjCBool = false
            FileManager.default.fileExists(atPath: url.appendingPathComponent(name).path, isDirectory: &d)
            return d.boolValue ? name + "/" : name
        }
        var text = shown.joined(separator: "\n")
        if sorted.count > 500 { text += "\n[… \(sorted.count - 500) more entries.]" }
        return ToolOutput(text: text)
    }
}

struct ArgumentError: Error { let message: String }

/// A JSON number or numeric string as an integer. Absent or null gives nil. Non-integral,
/// non-finite or out-of-range values (a model can send 1e20) throw, never trap.
func intArgument(_ value: JSONValue?, name: String) throws -> Int? {
    let bad = ArgumentError(message: "The argument \"\(name)\" must be a whole number between -1000000000000 and 1000000000000.")
    let number: Double
    switch value {
    case nil, .null?: return nil
    case .number(let d)?: number = d
    case .string(let s)?:
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let d = Double(t) else { throw bad }
        number = d
    default: return nil
    }
    guard number.isFinite, number == number.rounded(), abs(number) <= 1e12, let i = Int(exactly: number) else { throw bad }
    return i
}
