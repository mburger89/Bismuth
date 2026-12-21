import Foundation

/// The context fill levels (in percent) at which the model is told once how full its window is. Kept per chat, not saved.
public struct ContextMarks: Equatable, Sendable {
    public static let marks = [70, 85, 95]
    public private(set) var fired: Set<Int> = []

    public init() {}

    /// The highest mark at or below `percent` that has not fired; it and every lower mark count as fired. Nil when none.
    public mutating func crossed(percent: Int?) -> Int? {
        guard let percent, let mark = Self.marks.last(where: { $0 <= percent && !fired.contains($0) }) else { return nil }
        fired.formUnion(Self.marks.filter { $0 <= mark })
        return mark
    }

    /// Starts again: every mark can fire anew.
    public mutating func reset() { fired = [] }

    /// The note in front of a tool result when `mark` percent was crossed.
    public static func note(mark: Int) -> String { opening + String(mark) + closing + "\n" }

    private static let opening = "[Bismuth: context "
    private static let closing = "% full; older steps will be compacted at 100%.]"

    /// Characters of the mark note at the start of `result`, with its line break; 0 when it has none.
    public static func noteLength(in result: String) -> Int {
        guard result.hasPrefix(opening), let end = result.range(of: closing) else { return 0 }
        let mark = result[result.index(result.startIndex, offsetBy: opening.count)..<end.lowerBound]
        guard !mark.isEmpty, mark.allSatisfy(\.isASCII), mark.allSatisfy(\.isNumber) else { return 0 }
        let length = result.distance(from: result.startIndex, to: end.upperBound)
        return result[end.upperBound...].first == "\n" ? length + 1 : length
    }

    /// `result` without the mark note Bismuth put in front of it; the text is unchanged when it has none.
    public static func withoutNote(_ result: String) -> String {
        let length = noteLength(in: result)
        return length > 0 ? String(result.dropFirst(length)) : result
    }
}
