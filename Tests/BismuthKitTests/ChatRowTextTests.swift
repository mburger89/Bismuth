import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import Testing

@MainActor
@Suite struct ChatRowTextTests {
    private func line(_ state: ChatRowState, _ activity: ChatActivity? = nil, preview: String = "last words",
                      match: SearchMatch? = nil, saveFailed: Bool = false, limit: String? = nil) -> ChatRowText.Line {
        ChatRowText.line(state: state, activity: activity, preview: preview, match: match, saveFailed: saveFailed,
                         limitReached: limit)
    }

    @Test func eachStateHasItsLine() {
        #expect(line(.idle) == .init(kind: .preview, text: "last words"))
        #expect(line(.awaitingApproval, ChatActivity(asks: "Needs your OK to run ls"))
            == .init(kind: .asks, text: "Needs your OK to run ls"))
        #expect(line(.awaitingApproval).text == "Needs your OK")
        #expect(line(.running, ChatActivity(step: "Save both halves", progress: "2 of 4", doing: "Writing\u{2026}"))
            == .init(kind: .working, text: "Save both halves"))
        #expect(line(.running, ChatActivity(doing: "Reading pages")).text == "Reading pages")
        #expect(line(.running).text == "Working\u{2026}")
        #expect(line(.waiting(for: "Receipts")).text == "Starts after Receipts")
        #expect(line(.waiting(for: nil)).text == "Waiting for its turn")
        #expect(line(.idle, saveFailed: true) == .init(kind: .failed, text: "Couldn\u{2019}t be saved"))
        #expect(line(.running, saveFailed: true).kind == .failed)
        #expect(line(.idle, limit: "Claude limit reached") == .init(kind: .limit, text: "Claude limit reached"))
        #expect(line(.running, limit: "l").kind == .working)
    }

    /// A title-only hit has no match, so the row keeps its preview.
    @Test func aSearchShowsTheWordsAroundTheMatchElseThePreview() {
        #expect(line(.idle, match: nil).kind == .preview)
        let near = line(.idle, match: SearchMatch(text: "The second lease runs", range: 11..<16))
        #expect(near == .init(kind: .match, text: "The second lease runs", bold: 11..<16))
        let text = "a long way into the message there is the lease, at last"
        let start = text.distance(from: text.startIndex, to: text.range(of: "lease")!.lowerBound)
        let far = line(.idle, match: SearchMatch(text: text, range: start..<(start + 5)))
        #expect(far.text.hasPrefix("\u{2026}"))
        #expect(far.bold!.lowerBound <= 19, "a narrow row still shows the match")
        #expect(String(Array(far.text)[far.bold!]) == "lease")
    }

    @Test func theTimeSaysTodayThisWeekThisYearOrAnotherYear() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let locale = Locale(identifier: "en_GB")
        func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 10, _ min: Int = 46) -> Date {
            calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
        }
        let now = date(2026, 12, 25, 11, 0)
        func time(_ d: Date, now other: Date? = nil) -> String {
            ChatRowText.time(d, now: other ?? now, calendar: calendar, locale: locale)
        }
        #expect(time(date(2026, 12, 25)) == "10:46")
        #expect(time(date(2026, 12, 24, 23, 59)) == "Thu", "yesterday, however few hours ago")
        #expect(time(date(2026, 12, 19)) == "Sat")
        #expect(time(date(2026, 12, 18)) == "18 Dec", "a week ago would read as today's weekday")
        #expect(time(date(2026, 1, 2)) == "2 Jan")
        #expect(time(date(2025, 12, 15)) == "15 Dec 2025")
        #expect(time(date(2026, 12, 25), now: date(2026, 12, 26, 0, 0)) == "Fri", "after midnight")
    }

    /// A search shows what was found, whatever the chat is doing; only what needs the user comes first.
    @Test func aMatchShowsOnARunningOrWaitingChatToo() {
        let match = SearchMatch(text: "The second lease runs", range: 11..<16)
        for state in [ChatRowState.running, .waiting(for: nil)] {
            #expect(line(state, ChatActivity(doing: "Reading pages"), match: match).kind == .match)
        }
        #expect(line(.awaitingApproval, match: match).kind == .asks)
        #expect(line(.running, match: match, saveFailed: true).kind == .failed)
    }

    @Test func theLimitLineSaysWhenItStartsAgain() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_798_200_000)   // 2026-12-25 12:00 UTC
        func words(_ date: Date?) -> String {
            ChatRowText.limitReached(.claude, until: date, now: now, calendar: calendar, locale: Locale(identifier: "en_GB"))
        }
        #expect(words(now.addingTimeInterval(9000)) == "Claude limit reached until 14:30")
        #expect(words(now.addingTimeInterval(86400)) == "Claude limit reached until tomorrow at 12:00")
        // The date as the Mac writes it.
        #expect(ChatRowText.limitReached(.claude, until: now.addingTimeInterval(10 * 86400), now: now, calendar: calendar,
                                         locale: Locale(identifier: "de_DE")) == "Claude limit reached until 4. Jan. at 12:00")
        #expect(words(nil) == "Claude limit reached")
    }

    @Test func whatAPendingCallAsks() {
        func asks(_ name: String, _ arguments: [String: JSONValue]) -> String {
            ChatSession.asks(ToolBlockRecord(call: ToolCall(id: "c", name: name, arguments: arguments), status: .awaitingApproval))
        }
        #expect(asks("run_shell", ["command": .string("ffmpeg -i a.mov b.mov\nls")]) == "Needs your OK to run ffmpeg -i a.mov b.mov")
        #expect(asks("read_file", ["path": .string("/a/b/notes.txt")]) == "Needs your OK to read notes.txt")
        #expect(asks("web_open", ["url": .string("https://example.com/x")]) == "Needs your OK to open example.com")
        #expect(asks("stub_tool", [:]) == "Needs your OK to use stub_tool")
        // A spelling across a cut is left out whole.
        let filler = String(repeating: "a", count: 57)
        #expect(asks("run_shell", ["command": .string(filler + "\u{202E}tail")]) == "Needs your OK to run \(filler)")
        let short = String(repeating: "b", count: 24)
        #expect(asks(short + "\u{202E}tail", [:]) == "Needs your OK to use \(short)\u{2026}")
    }
}

/// Every mark of a row takes its colour from `ChatRow.ink`.
@MainActor
@Suite struct ChatRowInkTests {
    @Test func everyMarkOfTheSelectedRowTakesTheAccentsInk() {
        for mark in ChatRow.Mark.allCases {
            #expect(ChatRow.ink(mark, selected: true) == .onAccent, "\(mark)")
        }
    }

    @Test func anUnselectedRowKeepsEachMarksOwnInk() {
        let inks: [ChatRow.Mark: Color?] = [.title: nil, .stop: nil, .time: .mutedInk, .line: .mutedInk, .progress: .mutedInk,
                                            .cloud: .mutedInk, .asks: .warnInk, .hand: .warnInk, .working: .stepCyan,
                                            .failed: .errorInk, .warning: .errorInk]
        for mark in ChatRow.Mark.allCases {
            #expect(ChatRow.ink(mark, selected: false) == inks[mark] ?? nil, "\(mark)")
        }
        #expect(inks.count == ChatRow.Mark.allCases.count, "a new mark needs a line here")
    }
}
