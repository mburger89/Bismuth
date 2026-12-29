import BismuthAgents
import BismuthWire
import Foundation

/// A reached limit in the chat: the notice it replaces, and its words as they read now.
public struct LimitNotice: Equatable, Sendable {
    public var noticeID: String
    public var title: String
    /// When it starts again; nil once that has passed.
    public var detail: String?
}

/// The id of the one sleep until a limit starts again: a new day or a changed clock starts it anew.
struct RestartWake: Equatable, Sendable {
    var at: Date?
    var day: Int
}

/// What is shown of an agent's usage limits: the ring, the rows of its details and of Settings, and the chat's line.
/// The words are English; figures and times follow the locale.
enum LimitFigures {
    struct RingFigure: Equatable {
        var percent: Int
        var level: ContextLevel
    }

    struct Row: Equatable {
        var name: String
        /// Nil when the program reported no figure: nothing is drawn for it, never 0 %.
        var percent: Int?
        var used: String?
        var level: ContextLevel
        var startsAgain: String?

        /// The row in one sentence, for VoiceOver.
        var spoken: String {
            let again = startsAgain.map { $0.prefix(1).lowercased() + $0.dropFirst() }
            return [name, used ?? LimitFigures.notReported.lowercased(), again].compactMap(\.self).joined(separator: ", ")
        }
    }

    struct Line: Equatable {
        var title: String
        var detail: String?
    }

    /// The limit closest to full; nil when none has a figure.
    static func ring(_ limits: [AgentLimit], now: Date = Date()) -> RingFigure? {
        AgentLimits.fullest(limits, now: now)?.percent.map { RingFigure(percent: $0, level: ChatStatus.level(percent: $0)) }
    }

    /// The message box's ring in an agent chat; nil when nothing is reported.
    static func ringValues(_ kind: AgentKind, limits: [AgentLimit], reached: AgentLimit?, reported: [String: Date], checked: Date? = nil,
                           day: Int,
                           now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> RingValues? {
        var limits = AgentLimits.current(limits, now: now)
        // A refusal that says its limit is reached holds, even where no figure for it is left.
        if let reached = reached.flatMap({ AgentLimits.current([$0], now: now).first }), reached.percent != nil {
            if let at = limits.firstIndex(where: { $0.name == reached.name }) {
                if limits[at].percent == nil { limits[at].percent = reached.percent }
            } else {
                limits.append(reached)
            }
        }
        let rows = rows(limits, now: now, calendar: calendar, locale: locale)
        guard !rows.isEmpty else { return nil }
        let fullest = AgentLimits.fullest(limits, now: now)
        let title = "\(kind.name) limits"
        let times = rows.filter { $0.percent != nil }.compactMap { reported[$0.name] }
        return RingValues(
            name: fullest?.name ?? title, percent: fullest?.percent,
            level: ChatStatus.level(percent: fullest?.percent ?? 0), title: title,
            rows: rows.enumerated().map { at, row in
                RingRow(id: "limit-\(at)", label: row.name, value: row.used ?? notReported,
                        fraction: row.percent.map { Double($0) / 100 }, note: row.startsAgain, level: row.level,
                        quiet: row.used == nil)
            },
            // Claude's panel says how old its figures are: the last full check, or before one the replies that brought them.
            footer: kind != .claude ? nil
                : checked.map { Self.checked($0, now: now, calendar: calendar, locale: locale) + "." }
                ?? Self.reported(times, now: now, calendar: calendar, locale: locale),
            wake: RestartWake(at: limits.compactMap(\.resetsAt).min(), day: day))
    }

    static let notReported = "Use not reported"

    /// The limits that still hold, the shortest window first.
    static func rows(_ limits: [AgentLimit], now: Date = Date(), calendar: Calendar = .current,
                     locale: Locale = .current) -> [Row] {
        AgentLimits.current(limits, now: now).enumerated()
            .sorted { (rank($0.element.name), $0.offset) < (rank($1.element.name), $1.offset) }
            .map { _, limit in
                Row(name: limit.name, percent: limit.percent, used: limit.percent.map { used($0, locale: locale) },
                    level: ChatStatus.level(percent: limit.percent ?? 0),
                    startsAgain: limit.resetsAt.flatMap { startsAgain($0, now: now, calendar: calendar, locale: locale) })
            }
    }

    /// By the names `AgentLimits` gives windows.
    private static func rank(_ name: String) -> Int {
        if name.hasSuffix("-minute limit") { return 0 }
        if name.hasSuffix("-hour limit") { return 1 }
        if name == "Daily limit" { return 2 }
        if name.hasSuffix("-day limit") { return 3 }
        return name == "Weekly limit" ? 4 : 5
    }

    static func reported(_ times: [Date], now: Date = Date(), calendar: Calendar = .current,
                         locale: Locale = .current) -> String? {
        guard let oldest = times.min(), let newest = times.max() else { return nil }
        let when = moment(oldest, now: now, calendar: calendar, locale: locale)
        return newest.timeIntervalSince(oldest) > 300 ? "Oldest figure reported \(when)." : "Last reported \(when)."
    }

    static func used(_ percent: Int, locale: Locale) -> String {
        "\((Double(percent) / 100).formatted(.percent.locale(locale))) used"
    }

    /// "Starts again at 14:30", "tomorrow at 09:00", "Monday 09:00", then "on 1 Jan at 11:20"; nil once it has passed.
    static func startsAgain(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String? {
        guard date > now else { return nil }
        let when = when(date, now: now, calendar: calendar, locale: locale)
        return switch days(from: now, to: date, calendar) {
        case 0: "Starts again at \(when)"
        case 1..<7: "Starts again \(when)"
        default: "Starts again on \(when)"
        }
    }

    /// The words the chat and its row in the list share: "14:30", "tomorrow at 09:00", "Monday 09:00", "1 Jan at 11:20".
    static func when(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        let time = time(date, calendar: calendar, locale: locale)
        switch days(from: now, to: date, calendar) {
        case 0: return time
        case 1: return "tomorrow at \(time)"
        // The day's name in the sentence's language.
        case 2..<7: return "\(date.formatted(english(calendar).weekday(.wide))) \(time)"
        default: return "\(day(date, calendar: calendar, locale: locale)) at \(time)"
        }
    }

    /// "25 Dec" or "Dec 25", as the Mac writes it.
    private static func day(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).day().month(.abbreviated))
    }

    /// Without a time, or once it has passed, only the title is said.
    static func line(_ reached: AgentLimit, now: Date = Date(), calendar: Calendar = .current,
                     locale: Locale = .current) -> Line {
        Line(title: "\(reached.name) reached",
             detail: reached.resetsAt.flatMap { startsAgain($0, now: now, calendar: calendar, locale: locale) })
    }

    static func checked(_ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        "Last checked \(moment(date, now: now, calendar: calendar, locale: locale))"
    }

    /// "11:20", with the day before it when that is not today.
    private static func moment(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        let time = time(date, calendar: calendar, locale: locale)
        if days(from: now, to: date, calendar) == 0 { return time }
        return "\(day(date, calendar: calendar, locale: locale)) at \(time)"
    }

    static func time(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute())
    }

    private static func english(_ calendar: Calendar) -> Date.FormatStyle {
        Date.FormatStyle(locale: Locale(identifier: "en_GB"), calendar: calendar, timeZone: calendar.timeZone)
    }

    private static func days(from: Date, to: Date, _ calendar: Calendar) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: from), to: calendar.startOfDay(for: to)).day ?? 0
    }
}
