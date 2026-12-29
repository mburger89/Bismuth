import Foundation

/// One usage limit of a subscription, as the installed program reported it.
public struct AgentLimit: Equatable, Sendable {
    public var name: String
    public var percent: Int?
    public var resetsAt: Date?
    /// An update sent a figure that can't be read: the one known before no longer holds. A merge drops this mark.
    var percentUnreadable = false
    /// `percent` is the 100 a rejection stands for, not a figure the program reported.
    var percentFromRejection = false
    /// An update says replies are allowed in this window, so a rejection of it is over.
    public internal(set) var endsRejection = false

    /// Equal when they show the same; the marks above only steer a merge.
    public static func == (a: AgentLimit, b: AgentLimit) -> Bool {
        a.name == b.name && a.percent == b.percent && a.resetsAt == b.resetsAt
    }

    public init(name: String, percent: Int? = nil, resetsAt: Date? = nil) {
        self.name = name
        self.percent = percent
        self.resetsAt = resetsAt
    }
}

/// What a conversation has just learnt about the limits. With `full`, these are all there are; otherwise the others stay.
public struct AgentLimitsReport: Equatable, Sendable {
    public var limits: [AgentLimit]
    public var full: Bool
    /// Names of a partial report that no window goes by any more.
    public var removed: [String]

    public init(_ limits: [AgentLimit], full: Bool, removed: [String] = []) {
        self.limits = limits
        self.full = full
        self.removed = removed
    }
}

public enum AgentLimits {
    /// A used percentage as shown: only a really full window says 100.
    static func shown(_ percent: Double) -> Int { percent >= 100 ? 100 : min(99, Int(percent.rounded())) }

    /// The name of a window of this length; one within 5 minutes of whole hours counts as those.
    static func name(minutes: Int?) -> String? {
        guard var minutes, minutes > 0, minutes < 1 << 30 else { return nil }
        let over = minutes % 60
        if over <= 5, minutes >= 60 { minutes -= over } else if over >= 55 { minutes += 60 - over }
        if minutes == 10080 { return "Weekly limit" }
        if minutes == 1440 { return "Daily limit" }
        if minutes % 1440 == 0 { return "\(minutes / 1440)-day limit" }
        if minutes % 60 == 0 { return "\(minutes / 60)-hour limit" }
        return "\(minutes)-minute limit"
    }

    /// The figure and reset time of a window after an update, for both merges. The old figure goes when the reset time
    /// changed or has passed, and a passed time is never carried over.
    static func carried(_ old: (percent: Int?, resetsAt: Date?), percent: Int?, unreadable: Bool, resetsAt: Date?,
                        now: Date) -> (percent: Int?, resetsAt: Date?) {
        let passed = old.resetsAt.map { $0 <= now } ?? false
        let changed = resetsAt != nil && old.resetsAt != nil && resetsAt != old.resetsAt
        let kept = passed || changed ? nil : old.percent
        return (unreadable ? nil : percent ?? kept, resetsAt ?? (passed ? nil : old.resetsAt))
    }

    /// Whether storing `b` for `a` changes anything, what only steers a merge included.
    public static func same(_ a: [AgentLimit], _ b: [AgentLimit]) -> Bool {
        a == b && zip(a, b).allSatisfy { $0.percentFromRejection == $1.percentFromRejection }
    }

    /// `full` with what a partial update says, by name. A limit left with nothing to say is not listed.
    public static func merge(_ full: [AgentLimit], update: [AgentLimit], now: Date = Date()) -> [AgentLimit] {
        var all = full
        for new in update {
            let at = all.firstIndex { $0.name == new.name }
            let old = at.map { all[$0] }
            let over = new.endsRejection && old?.percentFromRejection == true
            let next = carried((over ? nil : old?.percent, old?.resetsAt), percent: new.percent,
                               unreadable: new.percentUnreadable, resetsAt: new.resetsAt, now: now)
            var limit = AgentLimit(name: new.name, percent: next.percent, resetsAt: next.resetsAt)
            limit.percentFromRejection = next.percent != nil
                && (new.percent != nil ? new.percentFromRejection : old?.percentFromRejection == true)
            let empty = next.percent == nil && next.resetsAt == nil
            if let at {
                if empty { all.remove(at: at) } else { all[at] = limit }
            } else if !empty {
                all.append(limit)
            }
        }
        return all
    }

    /// Without the limits whose reset time has passed: what was said about them no longer holds.
    public static func current(_ limits: [AgentLimit], now: Date = Date()) -> [AgentLimit] {
        limits.filter { $0.resetsAt.map { $0 > now } ?? true }
    }

    /// The current limit closest to full, of those with a figure.
    public static func fullest(_ limits: [AgentLimit], now: Date = Date()) -> AgentLimit? {
        current(limits, now: now).filter { $0.percent != nil }.max { ($0.percent ?? 0) < ($1.percent ?? 0) }
    }

    /// The limit that stops replies: a full one that says when it starts again, the latest if several are full.
    public static func reached(_ limits: [AgentLimit], now: Date = Date()) -> AgentLimit? {
        current(limits, now: now)
            .compactMap { limit in limit.resetsAt.map { (limit: limit, resetsAt: $0) } }
            .filter { ($0.limit.percent ?? 0) >= 100 }
            .max { $0.resetsAt < $1.resetsAt }?.limit
    }

    /// "Starts again on 25 Dec at 14:30": for words that are saved with a chat and read on any later day, so the date
    /// is always named and nothing like "today" or "tomorrow". The screen's own wording is the app's.
    public static func savedStartsAgain(_ date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        return "Starts again on \(date.formatted(style.day().month(.abbreviated))) at \(date.formatted(style.hour().minute()))"
    }
}
