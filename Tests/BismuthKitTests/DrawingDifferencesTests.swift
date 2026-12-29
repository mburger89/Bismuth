import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

@MainActor @Observable
private final class DrawnHost: ChatHost {
    var log = ChatLog()
    var isGenerating = false
    let ui = ChatUIState()
    var cardState = TaskCardState()

    func setPictureHidden(_ blockID: String, hidden: Bool) { log.setPictureHidden(blockID, hidden) }
    func send(_ text: String) {}
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
}

/// Where the app differed from its drawings.
@MainActor
@Suite struct DrawingDifferencesTests {
    private func window(_ host: DrawnHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(700))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    private func present(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    private func step(_ host: DrawnHost, _ name: String, _ arguments: [String: JSONValue],
                      _ change: (inout ToolBlockRecord) -> Void = { _ in }) -> String {
        let id = host.log.appendToolCall(ToolCall(id: "c1", name: name, arguments: arguments))
        host.log.updateTool(id) { $0.status = .done; change(&$0) }
        return id
    }

    // MARK: - An opened command

    @Test func anOpenedCommandIsPlainText() async throws {
        let host = DrawnHost()
        let id = step(host, "run_shell", ["command": .string("swift build")]) { $0.result = "ok" }
        host.ui.overrides[id] = false
        let window = try window(host)
        try await window.runUntil { present(window, "tool-arguments-\(id)") }
        #expect(try window.element(identifier: "tool-arguments-\(id)").value == "swift build")
        #expect(!present(window, "tool-more-arguments-\(id)"))
    }

    @Test func anOpenedCommandKeepsItsOtherArguments() async throws {
        let host = DrawnHost()
        let id = step(host, "run_shell", ["command": .string("ls"), "timeout": .number(5)])
        host.ui.overrides[id] = false
        let window = try window(host)
        try await window.runUntil { present(window, "tool-more-arguments-\(id)") }
        #expect(try window.element(identifier: "tool-more-arguments-\(id)").value?.contains("timeout") == true)
    }

    @Test func otherToolsKeepTheirArguments() async throws {
        let host = DrawnHost()
        let id = step(host, "read_file", ["path": .string("/a.txt")])
        host.ui.overrides[id] = false
        let window = try window(host)
        try await window.runUntil { present(window, "tool-arguments-\(id)") }
        #expect(try window.element(identifier: "tool-arguments-\(id)").value?.contains("\"path\"") == true)
    }

    @Test func anOpenedCommandWithRightToLeftTextSaysSo() async throws {
        let host = DrawnHost()
        let id = step(host, "run_shell", ["command": .string("echo \u{05D0}\u{05D1}")])
        host.ui.overrides[id] = false
        let window = try window(host)
        try await window.runUntil { present(window, "tool-arguments-\(id)") }
        #expect(try window.element(identifier: "tool-right-to-left-\(id)").value
            == "Contains right-to-left text; the order may look different.")
    }

    @Test func shortenedOutputSaysSo() async throws {
        let host = DrawnHost()
        let id = step(host, "run_shell", ["command": .string("ls")]) { $0.result = String(repeating: "x", count: 5_000) }
        host.ui.overrides[id] = false
        let window = try window(host)
        try await window.runUntil { present(window, "tool-show-all-\(id)") }
        let words = try window.element(identifier: "tool-shortened-\(id)")
        #expect(words.value == "Shortened \u{00B7}")
        #expect(try words.frame.minX < window.element(identifier: "tool-show-all-\(id)").frame.minX)
    }

    /// A closed step with frames is a bubble, so the last of a run keeps its corner.
    @Test func aClosedStepWithFramesIsABubble() {
        func record(hidden: Bool) -> ToolBlockRecord {
            var record = ToolBlockRecord(call: ToolCall(id: "c1", name: "watch_video", arguments: [:]), status: .done)
            record.clip = VideoClip(seconds: 6, start: 0, end: 6, moments: [VideoMoment(seconds: 0, files: ["a.png"], startsScene: true)])
            record.pictureHidden = hidden ? true : nil
            return record
        }
        let shown = ChatBlock.tool(id: "t", record: record(hidden: false))
        #expect(TranscriptRow.isBubble(step: shown, opened: { _ in false }))
        #expect(!TranscriptRow.isBubble(step: .tool(id: "t", record: record(hidden: true)), opened: { _ in false }))
        #expect(TranscriptRow.places([.steps([shown])])[0].lastOfRun)
    }

    // MARK: - Words that became icons

    @Test func showAllAndTheCardsAddsAreNamedIcons() async throws {
        let host = DrawnHost()
        let id = step(host, "run_shell", ["command": .string("ls")]) { $0.result = String(repeating: "x", count: 5_000) }
        host.ui.overrides[id] = false
        let window = try window(host)
        try await window.runUntil { present(window, "tool-show-all-\(id)") }
        #expect(try window.element(identifier: "tool-show-all-\(id)").label == HelpIcon.showAll.words)
    }

    @Test func thePicturesControlsKeepTheirNames() async throws {
        let host = DrawnHost()
        let id = step(host, "web_open", ["url": .string("https://example.com/")]) {
            $0.url = "https://example.com/"
            $0.snapshotFile = "k1.png"
        }
        host.ui.overrides[id] = false
        let window = try window(host)
        try await window.runUntil { present(window, "snapshot-hide-\(id)") }
        #expect(try window.element(identifier: "snapshot-hide-\(id)").label == "Hide")
        #expect(try window.element(identifier: "open-in-safari-\(id)").label == "Open in Safari")
        #expect(try window.element(identifier: "snapshot-hide-\(id)").frame.size.width.value == 24)
        host.log.setPictureHidden(id, true)
        try await window.runUntil { present(window, "snapshot-show-\(id)") }
        #expect(try window.element(identifier: "snapshot-show-\(id)").label == "Show")
        #expect(try window.element(identifier: "snapshot-show-\(id)").frame.size.width.value == 24)
    }

    /// The drawing names the decisions' column; the plus for the first one stands in it.
    @Test func theFirstDecisionsPlusStandsInTheDecidedColumn() async throws {
        let host = DrawnHost()
        _ = host.log.appendUser("go", images: [])
        host.cardState.record(TaskCard(goal: CardLine(text: "Split the film", by: .user)), after: nil)
        host.ui.cardExpanded = true
        host.ui.cardEditing = true
        let window = try window(host)
        try await window.runUntil { present(window, "task-decision-add") }
        let label = try #require(try window.elements(where: { $0.value == "Decided" }).first)
        let add = try window.element(identifier: "task-decision-add")
        #expect(add.frame.minX.value >= label.frame.minX.value + 56)
        #expect(abs(add.frame.minY.value + add.frame.size.height.value / 2 - label.frame.minY.value - label.frame.size.height.value / 2) < 4)
    }

    // MARK: - The shield

    @Test func theShieldSaysWhatItsLevelDoes() {
        #expect(PermissionLevelMenu.help(.chatOnly) == "Chat only: no tools run")
        #expect(PermissionLevelMenu.help(.askFirst) == "Ask first: asks before using tools you haven\u{2019}t always allowed")
        #expect(PermissionLevelMenu.help(.trusted)
            == "Trusted: usually reads without asking, asks before changes you haven\u{2019}t always allowed")
        #expect(PermissionLevelMenu.help(.fullAccess) == "Full access: runs tools without asking")
    }

    // MARK: - Dates

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private let now = Date(timeIntervalSince1970: 1_798_200_000)   // Friday 2026-12-25 12:00 UTC

    @Test func theRowUsesTheBubblesWordsForTomorrowAndAWeekday() {
        let locale = Locale(identifier: "en_GB")
        func row(_ days: Double) -> String {
            ChatRowText.limitReached(.claude, until: now + days * 86_400, now: now, calendar: calendar, locale: locale)
        }
        func bubble(_ days: Double) -> String? {
            LimitFigures.startsAgain(now + days * 86_400, now: now, calendar: calendar, locale: locale)
        }
        #expect(row(1) == "Claude limit reached until tomorrow at 12:00")
        #expect(bubble(1) == "Starts again tomorrow at 12:00")
        #expect(row(3) == "Claude limit reached until Monday 12:00")
        #expect(bubble(3) == "Starts again Monday 12:00")
        #expect(row(7) == "Claude limit reached until 1 Jan at 12:00")
    }

    @Test func datesFollowTheMac() {
        let us = Locale(identifier: "en_US@hours=h23")
        let later = now + 10 * 86_400
        #expect(LimitFigures.startsAgain(later, now: now, calendar: calendar, locale: us) == "Starts again on Jan 4 at 12:00")
        #expect(ChatRowText.limitReached(.claude, until: later, now: now, calendar: calendar, locale: us)
            == "Claude limit reached until Jan 4 at 12:00")
        #expect(LimitFigures.checked(now - 10 * 86_400, now: now, calendar: calendar, locale: us)
            == "Last checked Dec 15 at 12:00")
        #expect(TimeMarks.label(now - 10 * 86_400, withDay: true, now: now, calendar: calendar, locale: us) == "Dec 15 12:00")
    }

    // MARK: - Lists and pages

    @Test func aSearchResultHasNoRing() {
        #expect(ChatRow.showsRing(.running, searched: false))
        #expect(!ChatRow.showsRing(.running, searched: true))
    }

    @Test func detailsStandOnlyAtAProgramThatIsSetUp() {
        #expect(AgentsSettingsView.showsDetails(.ready))
        #expect(!AgentsSettingsView.showsDetails(.checking))
        #expect(!AgentsSettingsView.showsDetails(nil))
        #expect(!AgentsSettingsView.showsDetails(.notInstalled))
        #expect(!AgentsSettingsView.showsDetails(.notSignedIn))
    }

    @Test(arguments: ["en_US", "de_DE"])
    func theRequestLinesTimeFollowsTheMac(identifier: String) {
        let at = Date(timeIntervalSince1970: 1_798_200_000), locale = Locale(identifier: identifier)
        let entry = ServeActivityEntry(date: at, client: "codex", model: "m", promptTokens: 1, outputTokens: 1, durationMs: 1,
                                       outcome: .done, loadSeconds: nil, rereadTokens: nil, skipped: [])
        let time = at.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
            .replacingOccurrences(of: "\u{202F}", with: " ")
        #expect(ServeSettingsView.activityColumns([entry], locale: locale)[0].hasPrefix(time + "  codex"))
    }

    @Test func theRequestLinesColumnsLineUp() {
        let at = Date(timeIntervalSince1970: 1_798_200_000)
        let entries = [
            ServeActivityEntry(date: at, client: "codex", model: "qwen3.8-27b", promptTokens: 18_400, outputTokens: 1_100,
                               durationMs: 46_000, outcome: .done,
                               loadSeconds: nil, rereadTokens: nil, skipped: []),
            ServeActivityEntry(date: at, client: "opencode", model: "qwen3.5-9b", promptTokens: 9_100, outputTokens: 600,
                               durationMs: 9_700, outcome: .done,
                               loadSeconds: nil, rereadTokens: nil, skipped: []),
        ]
        let lines = ServeSettingsView.activityColumns(entries)
        func column(_ line: String, of word: String) -> Int? {
            line.range(of: word).map { line.distance(from: line.startIndex, to: $0.upperBound) }
        }
        #expect(lines.count == 2)
        #expect(column(lines[0], of: "done") == column(lines[1], of: "done"))
        #expect(column(lines[0], of: " s ") == column(lines[1], of: " s "))
        #expect(column(lines[0], of: "1.1K") == column(lines[1], of: "\u{2192}600"))
    }
}
