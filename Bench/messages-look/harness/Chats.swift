// The generated data of one run: invented text, drawn pictures, a model file that only has a header.
import BismuthCore
import BismuthWire
import CoreGraphics
import Foundation
import ImageIO

struct Sizes {
    var longBlocks = 2000
    var sentMessages = 500
    /// Pictures in each sent message of the picture chat. It ends on 8 and 5, which are on screen while typing.
    var pictureCounts = Array(repeating: [2, 2, 2, 2, 2, 8, 5], count: 20).flatMap { $0 }
    var replyWords = 200
    var scrollSteps = 120
    var keys = 80

    static let quick = Sizes(longBlocks: 20, sentMessages: 10, pictureCounts: [2, 2, 2, 8, 5], replyWords: 30,
                             scrollSteps: 20, keys: 20)
}

enum ChatIDs {
    private static func numbered(_ last: UInt8) -> UUID { UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, last)) }
    static let long = numbered(1)
    static let sent = numbered(2)
    static let pictures = numbered(3)
}

private let words = ["river", "lantern", "seven", "quiet", "harbor", "paper", "window", "gentle", "orbit", "maple",
                     "signal", "copper", "meadow", "thread", "basket", "winter", "pencil", "cloud", "ladder", "amber"]

func sentence(_ seed: Int, _ count: Int) -> String {
    (0..<count).map { words[(seed &* 7 &+ $0 &* 13) % words.count] }.joined(separator: " ") + "."
}

private func reply(_ i: Int) -> String {
    var text = sentence(i, 18) + " " + sentence(i + 3, 14)
    if i % 5 == 1 { text += "\n\n- " + sentence(i, 5) + "\n- " + sentence(i + 1, 6) + "\n- " + sentence(i + 2, 4) }
    if i % 7 == 2 { text += "\n\n```swift\nlet total = values.reduce(0, +)\nprint(total)\n```\n\n" + sentence(i + 5, 9) }
    return text
}

/// The words of a scripted reply, one token each.
func tokens(_ count: Int) -> [String] {
    (0..<count).map { words[($0 &* 3) % words.count] + ($0 % 40 == 39 ? ".\n\n" : " ") }
}

private func longBlocks(_ count: Int) -> [ChatBlock] {
    var blocks: [ChatBlock] = []
    var i = 0
    while blocks.count < count {
        let call = ToolCall(id: "call\(i)", name: "read_file", arguments: ["path": .string("notes/page-\(i).txt")])
        blocks += [
            .user(id: "u\(i)", text: sentence(i, 6 + i % 11)),
            .thinking(id: "t\(i)", text: sentence(i + 1, 20)),
            .tool(id: "c\(i)", record: ToolBlockRecord(call: call, status: .done, result: sentence(i + 2, 30))),
            .assistantText(id: "a\(i)", text: reply(i), modelName: "Small"),
        ]
        i += 1
    }
    return Array(blocks.prefix(count))
}

private func write(_ id: UUID, title: String, blocks: [ChatBlock], age: Int, to directory: URL) throws {
    let start = Date(timeIntervalSince1970: 1_790_000_000 - Double(age) * 86_400)
    let record = ChatRecord(id: id, title: title, createdAt: start, updatedAt: start.addingTimeInterval(3600),
                            blocks: blocks.map(StoredBlock.init))
    var object = try JSONSerialization.jsonObject(with: ChatDates.encoder().encode(record)) as? [String: Any] ?? [:]
    // Message times and thinking durations, for a side that shows them. An old side would only carry them along.
    let format = ISO8601DateFormatter()
    format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var times: [String: String] = [:]
    var seconds: [String: Double] = [:]
    for (index, block) in blocks.enumerated() {
        switch block {
        case .user, .assistantText: times[block.id] = format.string(from: start.addingTimeInterval(Double(index) * 90))
        case .thinking: seconds[block.id] = Double(2 + index % 9)
        default: break
        }
    }
    if sideHasMessageTimes {
        object["times"] = times
        object["thinkingSeconds"] = seconds
    }
    let data = try JSONSerialization.data(withJSONObject: object)
    try data.write(to: directory.appendingPathComponent("\(id.uuidString).json"))
}

private func png(_ seed: Int) throws -> Data {
    let width = 640, height = 480
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw HarnessError("no drawing context")
    }
    for i in 0..<48 {
        let n = seed &* 31 &+ i
        context.setFillColor(red: Double(n % 7) / 7, green: Double(n % 5) / 5, blue: Double(n % 11) / 11, alpha: 1)
        context.fill(CGRect(x: (i % 8) * 80, y: (i / 8) * 80, width: 80, height: 80))
    }
    let data = NSMutableData()
    guard let image = context.makeImage(),
          let out = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
        throw HarnessError("no picture")
    }
    CGImageDestinationAddImage(out, image, nil)
    guard CGImageDestinationFinalize(out) else { throw HarnessError("no picture") }
    return data as Data
}

/// Writes a minimal GGUF file (header and keys only); the scripted engine never reads it.
private func writeModel(to url: URL) throws {
    var data = Data("GGUF".utf8)
    func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    func string(_ text: String) {
        put(UInt64(text.utf8.count))
        data.append(contentsOf: text.utf8)
    }
    let numbers: [(String, UInt32)] = [
        ("general.file_type", 15), ("qwen3moe.block_count", 48), ("qwen3moe.context_length", 262_144),
        ("qwen3moe.embedding_length", 2048), ("qwen3moe.attention.head_count", 32),
        ("qwen3moe.attention.head_count_kv", 4), ("qwen3moe.attention.key_length", 128),
    ]
    let strings = [("general.architecture", "qwen3moe"), ("general.name", "Small"),
                   ("tokenizer.chat_template", "{% for m in messages %}{{ m.content }}{% endfor %}")]
    put(UInt32(3))
    put(UInt64(0))
    put(UInt64(numbers.count + strings.count))
    for (key, value) in strings {
        string(key)
        put(UInt32(8))
        string(value)
    }
    for (key, value) in numbers {
        string(key)
        put(UInt32(4))
        put(value)
    }
    try data.write(to: url)
}

func generate(_ sizes: Sizes, in data: URL) throws {
    let files = FileManager.default
    let chats = data.appendingPathComponent("chats", isDirectory: true)
    let models = data.appendingPathComponent("models", isDirectory: true)
    for directory in [chats, models] { try files.createDirectory(at: directory, withIntermediateDirectories: true) }
    try writeModel(to: models.appendingPathComponent("small.gguf"))
    try write(ChatIDs.long, title: "Long chat", blocks: longBlocks(sizes.longBlocks), age: 1, to: chats)

    let sent: [ChatBlock] = (0..<sizes.sentMessages).flatMap { i -> [ChatBlock] in
        [.user(id: "u\(i)", text: sentence(i, 4 + i % 17)),
         .assistantText(id: "a\(i)", text: sentence(i + 1, 12), modelName: "Small")]
    }
    try write(ChatIDs.sent, title: "Many messages", blocks: sent, age: 2, to: chats)

    let attachments = BismuthPaths.attachmentsDirectory(chatID: ChatIDs.pictures, environment: ["BISMUTH_DATA_DIR": data.path])
    try files.createDirectory(at: attachments, withIntermediateDirectories: true)
    var pictured: [ChatBlock] = []
    var drawn = 0
    for (i, count) in sizes.pictureCounts.enumerated() {
        let images = try (0..<count).map { j -> ImageAttachment in
            drawn += 1
            let bytes = try png(drawn)
            let name = "picture-\(i)-\(j).png"
            try bytes.write(to: attachments.appendingPathComponent(name))
            return ImageAttachment(name: name, file: name, pixelWidth: 640, pixelHeight: 480, byteCount: bytes.count)
        }
        pictured += [.user(id: "u\(i)", text: sentence(i, 5), images: images),
                     .assistantText(id: "a\(i)", text: sentence(i + 1, 10), modelName: "Small")]
    }
    try write(ChatIDs.pictures, title: "Many pictures", blocks: pictured, age: 3, to: chats)
}

/// The scripted engine's replies, by generate call: the long chat's reply, the task card call, the reply under the card.
func engineScript(_ sizes: Sizes) throws -> String {
    let plan = (1...8).map { step in
        ["text": "Step \(step): " + sentence(step, 5), "status": step < 4 ? "done" : step == 4 ? "doing" : "todo"]
    }
    let call: [String: Any] = ["name": "task_update", "arguments": ["goal": "Sort the harbor notes", "plan": plan]]
    let callText = "<tool_call>\n" + String(decoding: try JSONSerialization.data(withJSONObject: call), as: UTF8.self)
        + "\n</tool_call>"
    let script: [String: Any] = ["replies": [tokens(sizes.replyWords), [callText], tokens(sizes.replyWords)], "delayMs": 25]
    return String(decoding: try JSONSerialization.data(withJSONObject: script), as: UTF8.self)
}

struct HarnessError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
