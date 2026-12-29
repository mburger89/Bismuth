import BismuthAgents
@testable import BismuthKit
import BismuthWire
import Foundation
import Testing

/// What the ring, its details, the Settings rows and the chat's line say about limits.
@Suite struct LimitFiguresTests {
    private let english = Locale(identifier: "en_GB")
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
    /// Friday 25 Dec 2026, 11:20 UTC.
    private var now: Date { at(25, 11, 20) }

    private func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func limit(_ name: String, _ percent: Int?, _ resets: Date? = nil) -> AgentLimit {
        AgentLimit(name: name, percent: percent, resetsAt: resets)
    }

    private func again(_ date: Date, locale: Locale? = nil) -> String? {
        LimitFigures.startsAgain(date, now: now, calendar: calendar, locale: locale ?? english)
    }

    @Test func theRingShowsTheFullestLimit() {
        let limits = [limit("5-hour limit", 42), limit("Weekly limit", 74), limit("Daily limit", nil)]
        #expect(LimitFigures.ring(limits, now: now) == LimitFigures.RingFigure(percent: 74, level: .amber))
        for (percent, level) in [(69, ContextLevel.normal), (70, .amber), (84, .amber), (85, .red), (100, .red)] {
            #expect(LimitFigures.ring([limit("5-hour limit", percent)], now: now)?.level == level, "\(percent)")
        }
        // Nothing reported, no figure, or a passed time: no ring, never 0 %.
        #expect(LimitFigures.ring([], now: now) == nil)
        #expect(LimitFigures.ring([limit("5-hour limit", nil, at(25, 14))], now: now) == nil)
        #expect(LimitFigures.ring([limit("5-hour limit", 90, at(25, 11))], now: now) == nil)
    }

    @Test func theRowsSayNameFigureAndRestartShortWindowsFirst() {
        let limits = [limit("Weekly Opus limit", 7), limit("Weekly limit", 18, at(28, 9)),
                      limit("5-hour limit", 42, at(25, 14, 30)), limit("Daily limit", 90, at(25, 9)),
                      limit("3-day limit", nil, at(26, 9))]
        let rows = LimitFigures.rows(limits, now: now, calendar: calendar, locale: english)
        // The daily one has passed: nothing about it holds.
        #expect(rows.map(\.name) == ["5-hour limit", "3-day limit", "Weekly limit", "Weekly Opus limit"])
        #expect(rows.map(\.used) == ["42% used", nil, "18% used", "7% used"])
        #expect(rows.map(\.startsAgain) == ["Starts again at 14:30", "Starts again tomorrow at 09:00",
                                            "Starts again Monday 09:00", nil])
        #expect(rows[0].percent == 42 && rows[0].level == .normal && rows[1].percent == nil)
        #expect(rows[0].spoken == "5-hour limit, 42% used, starts again at 14:30")
        #expect(rows[1].spoken == "3-day limit, use not reported, starts again tomorrow at 09:00")
    }

    @Test func percentagesAndTimesFollowTheLocaleAndClock() {
        #expect(LimitFigures.used(42, locale: Locale(identifier: "de_DE")) == "42\u{a0}% used")
        #expect(again(at(25, 14, 30), locale: Locale(identifier: "en_US"))?.hasSuffix("2:30\u{202f}PM") == true)
        #expect(again(at(25, 14, 30), locale: Locale(identifier: "en_US@hours=h23")) == "Starts again at 14:30")
        // The words stay English in another locale.
        #expect(again(at(28, 9), locale: Locale(identifier: "fr_FR")) == "Starts again Monday 09:00")
    }

    @Test func todayTomorrowThisWeekAndLater() {
        #expect(again(at(25, 23, 59)) == "Starts again at 23:59")
        #expect(again(at(26, 0, 5)) == "Starts again tomorrow at 00:05")
        #expect(again(at(27, 16)) == "Starts again Sunday 16:00")
        #expect(again(at(31, 16)) == "Starts again Thursday 16:00")
        // A week on the weekday would read as today's: the date.
        #expect(again(calendar.date(byAdding: .day, value: 7, to: now)!) == "Starts again on 1 Jan at 11:20")
        #expect(again(now) == nil)
        #expect(again(at(24, 11)) == nil)
    }

    @Test func theChatsLineNamesTheLimitAndWhenItStartsAgain() {
        func line(_ reached: AgentLimit) -> LimitFigures.Line? {
            LimitFigures.line(reached, now: now, calendar: calendar, locale: english)
        }
        #expect(line(limit("5-hour limit", 100, at(25, 14, 30)))
                == LimitFigures.Line(title: "5-hour limit reached", detail: "Starts again at 14:30"))
        #expect(line(limit("Weekly limit", 100, at(26, 9)))?.detail == "Starts again tomorrow at 09:00")
        #expect(line(limit("Weekly limit", 100, at(31, 9)))?.detail == "Starts again Thursday 09:00")
        #expect(line(limit("5-hour limit", 100))
                == LimitFigures.Line(title: "5-hour limit reached", detail: nil))
        // Passed: what happened is still said, and no time.
        #expect(line(limit("5-hour limit", 100, at(25, 11))) == LimitFigures.Line(title: "5-hour limit reached", detail: nil))
    }

    @Test func lastReportedSaysSoWhenTheFiguresAreFromDifferentTimes() {
        func words(_ times: [Date]) -> String? {
            LimitFigures.reported(times, now: now, calendar: calendar, locale: english)
        }
        #expect(words([]) == nil)
        #expect(words([at(25, 11), at(25, 11, 3)]) == "Last reported 11:00.")
        #expect(words([at(25, 11), at(25, 9, 10)]) == "Oldest figure reported 09:10.")
        #expect(words([at(24, 9)]) == "Last reported 24 Dec at 09:00.")
    }

    @Test func lastChecked() {
        #expect(LimitFigures.checked(at(25, 11), now: now, calendar: calendar, locale: english) == "Last checked 11:00")
        #expect(LimitFigures.checked(at(24, 9), now: now, calendar: calendar, locale: english)
                == "Last checked 24 Dec at 09:00")
    }
}
