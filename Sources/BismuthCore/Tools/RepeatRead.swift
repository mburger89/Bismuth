import Foundation

/// The note Bismuth puts in front of a `read_file` result when the same read of an unchanged file was already made in this
/// chat, and what that is decided on. Small models re-read files "to confirm"; the note tells them they already have it.
public enum RepeatRead {
    private static let opening = "[Bismuth: you already read this file at step "
    private static let closing = ", and it hasn't changed.]"

    /// The note, without a line break after it.
    public static func note(step: Int) -> String { opening + "\(step)" + closing }

    /// Which part of which file a `read_file` call reads: the resolved path, the first line and the number of lines.
    public struct Key: Hashable, Sendable {
        public var path: String
        public var offset: Int
        public var limit: Int?
    }

    /// The file's size and last change.
    public struct Stamp: Equatable, Sendable {
        public var size: Int
        public var modified: Date
    }

    /// For a `read_file` call, the part it read and the file's stamp now. Nil for any other call, or a path that can't be
    /// resolved or looked at. Touches the disk, so it runs off the main actor.
    public static func probe(_ call: ToolCall, context: ToolContext) -> (key: Key, stamp: Stamp)? {
        guard call.name == "read_file", case .string(let path)? = call.arguments["path"],
              case .success(let url) = PathScope.check(path, scopes: context.scopes, home: context.home,
                                                       workDirectory: context.workDirectory,
                                                       dataDirectory: context.dataDirectory),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        let offset = max(1, whole(call.arguments["offset"]) ?? 1)
        let limit = whole(call.arguments["limit"]).map { max(1, $0) }
        return (Key(path: url.path, offset: offset, limit: limit), Stamp(size: size, modified: modified))
    }

    /// Whether a `read_file` result from `offset` holds the whole file: it starts at the first line, no line in it was cut
    /// at the result budget, and it ends without the tool's "more lines" note.
    public static func isWholeFile(result: String, offset: Int) -> Bool {
        guard offset == 1, !result.contains("[line cut at ") else { return false }
        guard result.hasSuffix(".]"), let note = result.range(of: "[… ", options: .backwards) else { return true }
        return !result[note.lowerBound...].contains("Call read_file with offset")
    }

    /// Characters of the note at the start of `result`, with the line break after it; 0 when it has none.
    public static func noteLength(in result: String) -> Int {
        guard result.hasPrefix(opening), let end = result.range(of: closing) else { return 0 }
        let step = result[result.index(result.startIndex, offsetBy: opening.count)..<end.lowerBound]
        guard !step.isEmpty, step.allSatisfy(\.isASCII), step.allSatisfy(\.isNumber) else { return 0 }
        let length = result.distance(from: result.startIndex, to: end.upperBound)
        return result[end.upperBound...].first == "\n" ? length + 1 : length
    }

    /// A whole number the way `read_file` takes one: a number, or a string holding one.
    private static func whole(_ value: JSONValue?) -> Int? {
        switch value {
        case .number(let number)?: return number.isFinite && abs(number) <= 1e12 ? Int(exactly: number.rounded()) : nil
        case .string(let text)?:
            guard let number = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)), number.isFinite, abs(number) <= 1e12
            else { return nil }
            return Int(exactly: number.rounded())
        default: return nil
        }
    }
}
