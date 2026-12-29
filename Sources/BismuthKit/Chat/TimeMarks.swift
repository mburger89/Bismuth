import BismuthCore
import Foundation

/// Where a time stands in the transcript: above a message (sent, or a whole reply) that is the first with a time, or
/// comes at least 15 minutes after the one before. Never inside a reply, however long it took: a time due there is shown
/// at the next message.
enum TimeMarks {
    static let gap: TimeInterval = 15 * 60

    /// The ids of the blocks with a time above. Blocks without a time are left out, never guessed.
    static func rows(_ blocks: [ChatBlock], times: [String: Date]) -> Set<String> {
        var out: Set<String> = []
        var previous: Date?
        var inReply = false
        var owed = false
        for block in blocks {
            var opens = true
            switch block {
            case .user: inReply = false
            case .compaction: opens = false
            default:
                opens = !inReply
                inReply = true
            }
            guard let date = times[block.id] else { continue }
            if previous.map({ date.timeIntervalSince($0) >= gap }) ?? true { owed = true }
            if opens, owed {
                out.insert(block.id)
                owed = false
            }
            previous = date
        }
        return out
    }

    /// "10:42", or with the day before it: "Today 10:42", "Yesterday 10:42", "Sun 10:42", "15 Dec 10:42".
    static func label(_ date: Date, withDay: Bool, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let time = date.formatted(style.hour().minute())
        guard withDay else { return time }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        let day: String
        switch days {
        case 0: day = "Today"
        case 1: day = "Yesterday"
        case 2..<7: day = date.formatted(style.weekday(.abbreviated))
        default:
            let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
            day = date.formatted(sameYear ? style.day().month(.abbreviated) : style.day().month(.abbreviated).year())
        }
        return "\(day) \(time)"
    }
}
