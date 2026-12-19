import Foundation

/// Spots a model looping within one reply: the same tool call with the same result coming back, or a short cycle of calls.
/// The second time it notes the repeat, the third time the call is skipped, the fourth time the reply pauses. Pure state;
/// the session decides what to do with the answers.
public struct LoopGuard: Sendable, Equatable {
    public init() {}

    private static let opening = "[Bismuth: this exact call already ran at step "
    private static let closing = " with the same result.]"

    /// A call's identity: its tool name and its arguments as canonical JSON. The call id plays no part.
    public struct Key: Hashable, Sendable {
        public let name: String
        public let arguments: String
    }

    public static func key(_ call: ToolCall) -> Key {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(call.arguments)) ?? Data()
        return Key(name: call.name, arguments: String(decoding: data, as: UTF8.self))
    }

    /// What to do with a call before it runs.
    public enum Decision: Equatable, Sendable {
        case run
        case skip(steps: [Int])
        case skipAndPause(steps: [Int])
    }

    /// What a counted call leads to once it is done.
    public enum Outcome: Equatable, Sendable {
        case none
        case note(step: Int)
        case pause
    }

    /// The cycle lengths watched, in calls.
    public static let cycleLengths = 2...4

    /// A call and the result it returned (or stands for).
    private struct Signature: Equatable {
        var key: Key
        var result: String
        var step: Int
    }

    /// The steps whose runs of one key returned its latest result.
    private struct Streak: Equatable {
        var result: String
        var status: ToolStatus = .done
        var steps: [Int]
    }

    private var streaks: [Key: Streak] = [:]
    private var history: [Signature] = []
    /// Per cycle length: how many calls in a row equal the one that many places back.
    private var counters = [Int](repeating: 0, count: LoopGuard.cycleLengths.count)

    /// Whether a call should run, be skipped, or be skipped with a pause, from the runs so far.
    public func decide(_ key: Key) -> Decision {
        guard let streak = streaks[key], streak.steps.count >= 2 else { return .run }
        let first = Array(streak.steps.prefix(2))
        return streak.steps.count == 2 ? .skip(steps: first) : .skipAndPause(steps: first)
    }

    /// A counted call that ran with `result` at `step`.
    /// `image` identifies any picture the result carries (a digest of its bytes); two results are the same only when
    /// their text and their picture are.
    public mutating func ran(_ key: Key, result: String, image: String? = nil, status: ToolStatus = .done, step: Int) -> Outcome {
        var comparable = Self.comparable(result)
        if let image { comparable += "\u{0}image:" + image }
        var noted: Outcome = .none
        if var streak = streaks[key], streak.result == comparable {
            streak.steps.append(step)
            streak.status = status
            if streak.steps.count == 2 { noted = .note(step: streak.steps[0]) }
            streaks[key] = streak
        } else {
            streaks[key] = Streak(result: comparable, status: status, steps: [step])
        }
        let cycle = append(Signature(key: key, result: comparable, step: step))
        return Self.merge(noted, cycle)
    }

    /// The status a skipped call is settled with: that of the runs it stands for.
    public func skipStatus(_ key: Key) -> ToolStatus { streaks[key]?.status ?? .done }

    /// A call that is not read-only finished: the world may have changed, so every other call's streak starts over.
    /// The cycle history is kept.
    public mutating func changed(except key: Key) {
        streaks = streaks.filter { $0.key == key }
    }

    /// Whether `result` is exactly a skipped call's note.
    public static func isSkipNote(_ result: String) -> Bool {
        let head = "[Bismuth: skipped \u{2014} this exact call already ran 2 times with the same result (steps "
        let tail = "). Its result is above.]"
        guard result.hasPrefix(head), result.hasSuffix(tail), result.count > head.count + tail.count else { return false }
        let steps = result.dropFirst(head.count).dropLast(tail.count)
        return steps.allSatisfy { $0.isASCII && ($0.isNumber || $0 == "," || $0 == " ") }
    }

    /// A call that was skipped after `decide` said so. It stands for the result of its streak.
    public mutating func skipped(_ key: Key, step: Int) -> Outcome {
        guard var streak = streaks[key] else { return .none }
        let pauses = streak.steps.count >= 3
        streak.steps.append(step)
        streaks[key] = streak
        let cycle = append(Signature(key: key, result: streak.result, step: step))
        return pauses ? .pause : cycle
    }

    private static func merge(_ noted: Outcome, _ cycle: Outcome) -> Outcome {
        if cycle == .pause { return .pause }
        return noted != .none ? noted : cycle
    }

    /// Adds a signature to the history and answers what the cycle rule says about it.
    private mutating func append(_ signature: Signature) -> Outcome {
        var outcome: Outcome = .none
        var decided = false
        for (index, length) in Self.cycleLengths.enumerated() {
            if history.count >= length, history[history.count - length].key == signature.key,
               history[history.count - length].result == signature.result {
                counters[index] += 1
            } else {
                counters[index] = 0
            }
            guard !decided else { continue }
            // A run of one identical call is the same-call rule's case.
            let tail = history.suffix(length - 1)
            if tail.count == length - 1, tail.allSatisfy({ $0.key == signature.key && $0.result == signature.result }) { continue }
            let count = counters[index]
            if count >= 2 * length, count % length == 0 {
                outcome = .pause; decided = true
            } else if count == length {
                outcome = .note(step: history[history.count - length].step); decided = true
            }
        }
        history.append(signature)
        // Only the last `cycleLengths.upperBound` signatures are ever read back.
        if history.count > Self.cycleLengths.upperBound { history.removeFirst(history.count - Self.cycleLengths.upperBound) }
        return outcome
    }

    /// The repeated-step note, without a line break after it.
    public static func note(step: Int) -> String { opening + "\(step)" + closing }

    /// The whole result of a skipped call.
    public static func skipNote(steps: [Int]) -> String {
        "[Bismuth: skipped \u{2014} this exact call already ran 2 times with the same result (steps "
            + steps.map(String.init).joined(separator: ", ") + "). Its result is above.]"
    }

    /// Characters of the guard note at the start of `result`, with the line break after it; 0 when it has none.
    public static func noteLength(in result: String) -> Int {
        guard result.hasPrefix(opening), let end = result.range(of: closing) else { return 0 }
        let step = result[result.index(result.startIndex, offsetBy: opening.count)..<end.lowerBound]
        guard !step.isEmpty, step.allSatisfy(\.isASCII), step.allSatisfy(\.isNumber) else { return 0 }
        let length = result.distance(from: result.startIndex, to: end.upperBound)
        return result[end.upperBound...].first == "\n" ? length + 1 : length
    }

    /// `result` without a leading repeat-read note or guard note.
    public static func comparable(_ result: String) -> String {
        var text = result
        let readLength = RepeatRead.noteLength(in: text)
        if readLength > 0 { text = String(text.dropFirst(readLength)) }
        let guardLength = noteLength(in: text)
        return guardLength > 0 ? String(text.dropFirst(guardLength)) : text
    }
}
