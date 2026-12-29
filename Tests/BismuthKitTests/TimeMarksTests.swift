import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

@Suite struct TimeMarksTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let blocks: [ChatBlock] = [.user(id: "u1", text: "a"), .assistantText(id: "a1", text: "b", modelName: "m"),
                                       .user(id: "u2", text: "c")]

    @Test func aTimeStandsAboveTheFirstMessage() {
        let times = ["u1": start, "a1": start.addingTimeInterval(5), "u2": start.addingTimeInterval(60)]
        #expect(TimeMarks.rows(blocks, times: times) == ["u1"])
    }

    @Test func fifteenMinutesMakeANewTime() {
        let times = ["u1": start, "a1": start, "u2": start.addingTimeInterval(15 * 60)]
        #expect(TimeMarks.rows(blocks, times: times) == ["u1", "u2"])
    }

    @Test func oneSecondLessDoesNot() {
        let times = ["u1": start, "a1": start, "u2": start.addingTimeInterval(15 * 60 - 1)]
        #expect(TimeMarks.rows(blocks, times: times) == ["u1"])
    }

    /// The gap is between one message and the next, not since the last time shown.
    @Test func theGapIsFromTheMessageBefore() {
        let times = ["u1": start, "a1": start.addingTimeInterval(10 * 60), "u2": start.addingTimeInterval(20 * 60)]
        #expect(TimeMarks.rows(blocks, times: times) == ["u1"])
    }

    /// A reply is one message: however long its steps take, no time stands inside it.
    @Test func noTimeStandsInsideAReply() {
        let tool = ChatBlock.thinking(id: "t", text: "hm")
        let blocks: [ChatBlock] = [.user(id: "u1", text: "a"), .assistantText(id: "a1", text: "b", modelName: "m"), tool,
                                   .assistantText(id: "a2", text: "c", modelName: "m"), .user(id: "u2", text: "d")]
        let late = start.addingTimeInterval(20 * 60)
        let times = ["u1": start, "a1": start, "a2": late, "u2": late.addingTimeInterval(1)]
        // The pause inside the reply is shown at the next message.
        #expect(TimeMarks.rows(blocks, times: times) == ["u1", "u2"])
        // The first piece of a reply may have one, not a later one after a first piece without a time.
        #expect(TimeMarks.rows(blocks, times: ["u1": start, "a1": late]) == ["u1", "a1"])
        let steps: [ChatBlock] = [.user(id: "u1", text: "a"), tool, .assistantText(id: "a2", text: "c", modelName: "m")]
        #expect(TimeMarks.rows(steps, times: ["u1": start, "a2": late]) == ["u1"])
    }

    /// A time that would stand inside a reply goes to the next message or reply that has one.
    @Test func aSuppressedTimeGoesToTheNextMessage() {
        let thinking = ChatBlock.thinking(id: "t", text: "hm")
        let blocks: [ChatBlock] = [.user(id: "u1", text: "a"), thinking, .assistantText(id: "a1", text: "b", modelName: "m"),
                                   .user(id: "u2", text: "c"), .assistantText(id: "a2", text: "d", modelName: "m")]
        let late = start.addingTimeInterval(30 * 60)
        let times = ["u1": start, "a1": late, "u2": late.addingTimeInterval(60), "a2": late.addingTimeInterval(70)]
        #expect(TimeMarks.rows(blocks, times: times) == ["u1", "u2"])
        // The first time of all, too.
        #expect(TimeMarks.rows(blocks, times: ["a1": start, "u2": start.addingTimeInterval(60)]) == ["u2"])
        // A reply that opens with a time takes it, when the message before has none.
        #expect(TimeMarks.rows(blocks, times: ["a1": start, "a2": start]) == ["a2"])
    }

    @Test func messagesWithoutATimeGetNone() {
        #expect(TimeMarks.rows(blocks, times: [:]).isEmpty)
        #expect(TimeMarks.rows(blocks, times: ["u2": start]) == ["u2"])
    }

    @Test func theDayIsNamedOnTheFirstTimeOfADay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 12))!
        let locale = Locale(identifier: "en_GB")
        func label(_ day: Int, month: Int = 12, year: Int = 2026) -> String {
            let date = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 10, minute: 42))!
            return TimeMarks.label(date, withDay: true, now: now, calendar: calendar, locale: locale)
        }
        let time = TimeMarks.label(calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 10, minute: 42))!,
                                   withDay: false, now: now, calendar: calendar, locale: locale)
        #expect(time.contains("10:42"))
        #expect(label(25) == "Today \(time)")
        #expect(label(24) == "Yesterday \(time)")
        #expect(label(20) == "Sun \(time)")
        #expect(label(15) == "15 Dec \(time)")
        #expect(label(15, year: 2025) == "15 Dec 2025 \(time)")
    }
}
