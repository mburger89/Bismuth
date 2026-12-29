import BismuthCore
import Foundation
import Testing
@testable import BismuthAgents

struct AgentLimitsTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private var later: Date { now + 3600 }

    private func limit(_ name: String, _ percent: Int?, _ resetsAt: Date? = nil) -> AgentLimit {
        AgentLimit(name: name, percent: percent, resetsAt: resetsAt)
    }

    @Test func namesComeFromTheWindowLength() {
        #expect(AgentLimits.name(minutes: 300) == "5-hour limit")
        #expect(AgentLimits.name(minutes: 10080) == "Weekly limit")
        #expect(AgentLimits.name(minutes: 1440) == "Daily limit")
        #expect(AgentLimits.name(minutes: 4320) == "3-day limit")
        #expect(AgentLimits.name(minutes: 60) == "1-hour limit")
        #expect(AgentLimits.name(minutes: 90) == "90-minute limit")
        #expect(AgentLimits.name(minutes: 299) == "5-hour limit")
        #expect(AgentLimits.name(minutes: 305) == "5-hour limit")
        #expect(AgentLimits.name(minutes: 10079) == "Weekly limit")
        #expect(AgentLimits.name(minutes: 1439) == "Daily limit")
        #expect(AgentLimits.name(minutes: 294) == "294-minute limit")
        #expect(AgentLimits.name(minutes: 5) == "5-minute limit")
        #expect(AgentLimits.name(minutes: 0) == nil)
        #expect(AgentLimits.name(minutes: nil) == nil)
    }

    @Test func anUpdateKeepsWhatItDoesNotSay() {
        let full = [limit("5-hour limit", 20, later), limit("Weekly limit", 40, later)]
        #expect(AgentLimits.merge(full, update: [limit("5-hour limit", 30)], now: now)
            == [limit("5-hour limit", 30, later), limit("Weekly limit", 40, later)])
        #expect(AgentLimits.merge(full, update: [limit("Weekly limit", nil, later)], now: now) == full)
        // A new window starts without the old one's figure.
        #expect(AgentLimits.merge(full, update: [limit("5-hour limit", nil, later + 1)], now: now)
            == [limit("5-hour limit", nil, later + 1), limit("Weekly limit", 40, later)])
        #expect(AgentLimits.merge([], update: [limit("Weekly limit", 1)], now: now) == [limit("Weekly limit", 1)])
        #expect(AgentLimits.merge(full, update: [], now: now) == full)
    }

    /// Case A: only a new reset time. Case B: the old one has passed and a figure comes without one.
    @Test func aChangedOrPassedResetDropsTheOldFigure() {
        #expect(AgentLimits.merge([limit("a", 90, later)], update: [limit("a", nil, later + 60)], now: now)
            == [limit("a", nil, later + 60)])
        #expect(AgentLimits.merge([limit("a", 90, now - 1)], update: [limit("a", 3)], now: now) == [limit("a", 3)])
        // Neither the figure nor the passed time is carried into an update that says nothing.
        #expect(AgentLimits.merge([limit("a", 90, now - 1)], update: [limit("a", nil)], now: now) == [])
    }

    /// Claude's events one after another, as the app merges them.
    private func merged(_ infos: String...) -> [AgentLimit] {
        infos.reduce(into: []) { all, info in
            guard case .rateLimit(_, _, let limit?) = event(#"{"rateLimitType":"five_hour",\#(info)}"#) else { return }
            all = AgentLimits.merge(all, update: [limit], now: now)
        }
    }

    @Test func anOldClaudeFigureDoesNotStay() {
        let resets = Date(timeIntervalSince1970: 2_000_000)
        let warning = #""status":"allowed_warning","resetsAt":2000000,"utilization":0.9"#
        #expect(merged(warning) == [limit("5-hour limit", 90, resets)])
        #expect(merged(warning, #""status":"rejected","resetsAt":2000000"#) == [limit("5-hour limit", 100, resets)])
        #expect(merged(warning, #""status":"rejected""#) == [limit("5-hour limit", 100, resets)])
        #expect(merged(warning, #""status":"allowed_warning","resetsAt":2000000,"utilization":1.0"#)
            == [limit("5-hour limit", 100, resets)])
        for unreadable in ["90", "1.5", "-1", #""0.9""#] {
            #expect(merged(warning, #""status":"allowed","resetsAt":2000000,"utilization":\#(unreadable)"#)
                == [limit("5-hour limit", nil, resets)], "\(unreadable)")
        }
        // Not sent, the figure of the same window stays.
        #expect(merged(warning, #""status":"allowed_warning","resetsAt":2000000"#) == [limit("5-hour limit", 90, resets)])
        // Unreadable with nothing to keep leaves nothing.
        #expect(merged(#""status":"allowed","utilization":7"#) == [])
    }

    /// The 100 % of a rejected event was never a reported figure: it goes once the window is allowed again.
    @Test func anAllowedEventEndsARejection() {
        let resets = Date(timeIntervalSince1970: 2_000_000)
        let rejected = #""status":"rejected","resetsAt":2000000"#
        for status in ["allowed", "allowed_warning"] {
            let allowed = #""status":"\#(status)""#
            #expect(merged(rejected, allowed + #","resetsAt":2000000"#) == [limit("5-hour limit", nil, resets)], "\(status)")
            #expect(merged(rejected, allowed) == [limit("5-hour limit", nil, resets)], "\(status)")
            #expect(merged(#""status":"rejected""#, allowed) == [], "\(status)")
            // A figure the program reported stays.
            #expect(merged(#""status":"allowed","resetsAt":2000000,"utilization":1"#, allowed)
                == [limit("5-hour limit", 100, resets)], "\(status)")
            #expect(merged(rejected, #""status":"allowed","utilization":0.95"#, allowed)
                == [limit("5-hour limit", 95, resets)], "\(status)")
        }
    }

    @Test func codexWindowsDropOldFiguresTheSameWay() throws {
        func merged(_ first: String, _ update: String) throws -> [AgentLimit] {
            var full = try #require(snapshot(#"{"primary":\#(first)}"#))
            _ = full.merge(try #require(snapshot(#"{"primary":\#(update)}"#)), now: now)
            return full.limits
        }
        let resets = Date(timeIntervalSince1970: 2_000_000)
        #expect(try merged(#"{"usedPercent":90,"windowDurationMins":300,"resetsAt":2000000}"#, #"{"resetsAt":2000060}"#)
            == [limit("5-hour limit", nil, resets + 60)])
        #expect(try merged(#"{"usedPercent":90,"windowDurationMins":300,"resetsAt":999999}"#, #"{"usedPercent":3}"#)
            == [limit("5-hour limit", 3)])
        #expect(try merged(#"{"usedPercent":90,"windowDurationMins":300,"resetsAt":2000000}"#, #"{"usedPercent":-1}"#)
            == [limit("5-hour limit", nil, resets)])
    }

    /// The figure and reset time belonged to the old length.
    @Test func aCodexWindowOfAnotherLengthCarriesNothing() throws {
        func merged(_ update: String) throws -> [AgentLimit] {
            var full = try #require(snapshot(#"{"primary":{"usedPercent":90,"windowDurationMins":300,"resetsAt":2000000}}"#))
            _ = full.merge(try #require(snapshot(#"{"primary":\#(update)}"#)), now: now)
            return full.limits
        }
        #expect(try merged(#"{"windowDurationMins":10080}"#) == [])
        #expect(try merged(#"{"windowDurationMins":10080,"usedPercent":5}"#) == [limit("Weekly limit", 5)])
        // The same length, a minute off.
        #expect(try merged(#"{"windowDurationMins":299}"#)
            == [limit("5-hour limit", 90, Date(timeIntervalSince1970: 2_000_000))])
    }

    @Test func onlyAFullWindowShowsAHundred() {
        for (used, percent) in [("99.4", 99), ("99.5", 99), ("99.99", 99), ("100", 100), ("130", 100)] {
            #expect(snapshot(#"{"primary":{"usedPercent":\#(used),"windowDurationMins":300}}"#)?.limits
                == [limit("5-hour limit", percent)], "\(used)")
        }
        for (used, percent) in [("0.994", 99), ("0.995", 99), ("0.99999", 99), ("1", 100)] {
            #expect(event(#"{"status":"allowed","rateLimitType":"five_hour","utilization":\#(used)}"#)
                == .rateLimit(rejected: false, type: "five_hour", limit: limit("5-hour limit", percent)), "\(used)")
        }
    }

    @Test func theSameFiguresAreNotAlwaysTheSameLimits() {
        let full = limit("5-hour limit", 100, later)
        var rejected = full
        rejected.percentFromRejection = true
        #expect(AgentLimits.same([full], [full]))
        // Shown alike, but only the rejection's 100 is dropped by a later "allowed": it has to be stored.
        #expect(full == rejected && !AgentLimits.same([full], [rejected]))
        #expect(!AgentLimits.same([full], []))
    }

    @Test func aPassedResetDropsTheFigure() {
        let all = [limit("a", 99, now - 1), limit("b", 10, later), limit("c", 5), limit("d", 99, now)]
        #expect(AgentLimits.current(all, now: now) == [limit("b", 10, later), limit("c", 5)])
        #expect(AgentLimits.fullest(all, now: now) == limit("b", 10, later))
    }

    @Test func theFullestHasAFigure() {
        #expect(AgentLimits.fullest([], now: now) == nil)
        #expect(AgentLimits.fullest([limit("a", nil, later)], now: now) == nil)
        #expect(AgentLimits.fullest([limit("a", 10), limit("b", nil), limit("c", 80)], now: now) == limit("c", 80))
    }

    @Test func theReachedOneIsTheFullWindowThatLastsLongest() {
        #expect(AgentLimits.reached([limit("a", 99, later)], now: now) == nil)
        #expect(AgentLimits.reached([limit("a", 100)], now: now) == nil)
        #expect(AgentLimits.reached([limit("a", 100, later), limit("b", 100, later + 60)], now: now)
            == limit("b", 100, later + 60))
    }

    @Test func whenItStartsAgain() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let locale = Locale(identifier: "en_GB")
        let morning = Date(timeIntervalSince1970: 1_798_200_000) // 25 Dec 2026, 12:00 UTC
        #expect(AgentLimits.savedStartsAgain(morning + 9000, calendar: calendar, locale: locale)
            == "Starts again on 25 Dec at 14:30")
        let week = AgentLimits.savedStartsAgain(morning + 6 * 86400 + 9000, calendar: calendar, locale: locale)
        #expect(week.hasPrefix("Starts again on 31 Dec"))
        // The date and the time are written as the Mac writes them.
        #expect(AgentLimits.savedStartsAgain(morning + 6 * 86400 + 9000, calendar: calendar,
                                             locale: Locale(identifier: "de_DE")) == "Starts again on 31. Dez. at 14:30")
        #expect(week.hasSuffix("14:30"))
    }

    @Test func theLimitLine() {
        let resets = Date() + 3600
        let known = AgentFailure.limit("theirs", reached: limit("5-hour limit", 100, resets))
        #expect(known.line(.codex) == "5-hour limit reached. \(AgentLimits.savedStartsAgain(resets)).")
        #expect(AgentFailure.limit("theirs").line(.codex) == "theirs")
        #expect(AgentFailure.limit("theirs", reached: limit("5-hour limit", 100)).line(.claude) == "theirs")
        #expect(AgentFailure.limit("theirs", reached: limit("5-hour limit", 100, Date() - 1)).line(.claude) == "theirs")
    }

    // MARK: - Codex's lines

    private func snapshot(_ json: String) -> CodexLimitSnapshot? { CodexWire.limits(JSONValue.parse(Data(json.utf8))) }

    @Test func readsCodexWindows() throws {
        let read = try #require(snapshot(#"{"limitId":"codex","primary":{"usedPercent":12.4,"windowDurationMins":300,"resetsAt":2000},"#
            + #""secondary":{"usedPercent":130,"windowDurationMins":10080,"resetsAt":null}}"#))
        #expect(read.limits == [limit("5-hour limit", 12, Date(timeIntervalSince1970: 2000)), limit("Weekly limit", 100)])
        #expect(snapshot(#"{"primary":null,"secondary":null}"#)?.limits == [])
        #expect(snapshot("null") == nil)
        // No length, no name; no figure is not 0 %.
        #expect(snapshot(#"{"primary":{"usedPercent":5}}"#)?.limits == [])
        #expect(snapshot(#"{"primary":{"windowDurationMins":300}}"#)?.limits == [])
        #expect(snapshot(#"{"primary":{"usedPercent":-1,"windowDurationMins":300}}"#)?.limits == [])
    }

    @Test func aSparseCodexUpdate() throws {
        var full = try #require(snapshot(#"{"primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":2000},"#
            + #""secondary":{"usedPercent":40,"windowDurationMins":10080,"resetsAt":3000}}"#))
        let update = try #require(snapshot(#"{"primary":{"usedPercent":20,"windowDurationMins":null,"resetsAt":null},"secondary":null}"#))
        #expect(full.merge(update, now: Date(timeIntervalSince1970: 1000)).changed
            == [limit("5-hour limit", 20)])
        #expect(full.limits.map(\.percent) == [20, 40])
    }

    // MARK: - Claude's lines

    private func event(_ info: String) -> ClaudeLine {
        ClaudeWire.decode(Data(#"{"type":"rate_limit_event","rate_limit_info":\#(info)}"#.utf8))
    }

    @Test func readsClaudesEvent() {
        let resets = Date(timeIntervalSince1970: 2000)
        #expect(event(#"{"status":"allowed_warning","rateLimitType":"five_hour","resetsAt":2000,"utilization":0.85}"#)
            == .rateLimit(rejected: false, type: "five_hour", limit: limit("5-hour limit", 85, resets)))
        // Turned down, the window is full, whatever else the event says.
        #expect(event(#"{"status":"rejected","rateLimitType":"seven_day","resetsAt":2000}"#)
            == .rateLimit(rejected: true, type: "seven_day", limit: limit("Weekly limit", 100, resets)))
        // A fraction from 0 through 1.
        for (value, percent) in [("0", 0), ("1", 100)] {
            #expect(event(#"{"status":"allowed","rateLimitType":"five_hour","resetsAt":2000,"utilization":\#(value)}"#)
                == .rateLimit(rejected: false, type: "five_hour", limit: limit("5-hour limit", percent, resets)), "\(value)")
        }
        // Which limit isn't said, or there is nothing to say about it.
        #expect(event(#"{"status":"allowed","resetsAt":2000}"#) == .rateLimit(rejected: false))
        #expect(event(#"{"status":"allowed","rateLimitType":"overage","resetsAt":2000}"#) == .rateLimit(rejected: false, type: "overage"))
        #expect(event(#"{"status":"odd","rateLimitType":"five_hour"}"#) == .rateLimit(rejected: nil, type: "five_hour"))
        // Allowed with nothing else still says that a rejection is over.
        #expect(event(#"{"status":"allowed","rateLimitType":"five_hour"}"#)
            == .rateLimit(rejected: false, type: "five_hour", limit: limit("5-hour limit", nil)))
    }
}
