import BismuthCore
import Foundation
import Testing
@testable import BismuthAgents

/// Asking Claude Code for its limits with `/usage`.
struct ClaudeUsageTests {
    private let fixture: AgentFixture

    init() throws { fixture = try AgentFixture() }

    // MARK: - The fake's lines

    private func send(_ json: String) -> String { #"{"send":\#(json)}"# }
    private func expect(_ text: String) -> String { #"{"expect":"\#(text)"}"# }
    private var waiting: String { expect("never sent") }
    private let hang = #"{"hang":true}"#
    private var asked: String { expect("/usage") }

    /// The shape of the real answer of 2.1.358, with other numbers.
    private static let report = #"""
    {"session":{"total_cost_usd":0},"rate_limits":{"limits":[
    {"kind":"session","group":"session","percent":41,"resets_at":"2099-12-26T02:10:00+00:00","scope":null,"severity":"warning","is_active":true},
    {"kind":"weekly_all","group":"weekly","percent":63,"resets_at":"2099-12-28T15:00:00.250000+00:00","scope":null,"severity":"warning","is_active":false},
    {"kind":"weekly_scoped","group":"weekly","percent":0,"resets_at":"2099-12-28T15:00:00+00:00","scope":{"model":{"display_name":"Fable"},"surface":null},"severity":"normal","is_active":false}],
    "extra_usage":{"is_enabled":false,"monthly_limit":null,"used_credits":null,"utilization":null,"currency":null}}}
    """#.replacingOccurrences(of: "\n", with: "")

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private var expected: [AgentLimit] {
        [AgentLimit(name: "5-hour limit", percent: 41, resetsAt: date("2099-12-26T02:10:00Z")),
         AgentLimit(name: "Weekly limit", percent: 63, resetsAt: date("2099-12-28T15:00:00Z").addingTimeInterval(0.25)),
         AgentLimit(name: "Weekly Fable limit", percent: 0, resetsAt: date("2099-12-28T15:00:00Z"))]
    }

    private func answerLine(_ report: String) -> String {
        send(#"{"type":"assistant","message":{"id":"m1","model":"<synthetic>","content":[{"type":"text","text":"About your own use"}]},"local_command_run":{"command":"usage","args":""},"usage_report":\#(report)}"#)
    }

    private func result(turns: Int = 0, failed: Bool = false) -> String {
        send(#"{"type":"result","subtype":"success","is_error":\#(failed),"num_turns":\#(turns),"local_command":"usage","result":"About your own use"}"#)
    }

    private var initLine: String { send(#"{"type":"system","subtype":"init","session_id":"s","tools":[]}"#) }

    private func usage(_ steps: [String], limit: Duration = .seconds(10)) async throws -> ClaudeUsage {
        try fixture.writeScript(steps)
        return await ClaudeStatus.usage(launcher: fixture.launcher, limit: limit)
    }

    private func parsed(_ json: String) -> ClaudeWire.UsageReport { ClaudeWire.usageReport(JSONValue.parse(Data(json.utf8))) }

    private func entries(_ entries: String) -> [AgentLimit]? {
        if case .limits(let limits) = parsed(#"{"rate_limits":{"limits":[\#(entries)]}}"#) { limits } else { nil }
    }

    // MARK: - Reading

    @Test func theRealAnswersShapeIsRead() {
        #expect(parsed(Self.report) == .limits(expected))
    }

    @Test func nothingIsInvented() {
        let time = #""resets_at":"2099-12-28T15:00:00+00:00""#
        let at = date("2099-12-28T15:00:00Z")
        for figure in [#""percent":null,"#, "", #""percent":-1,"#, #""percent":"12","#] {
            #expect(entries(#"{"kind":"session",\#(figure)\#(time)}"#) == [AgentLimit(name: "5-hour limit", resetsAt: at)])
        }
        for when in [#""resets_at":null"#, #""resets_at":"soon""#, #""x":1"#] {
            #expect(entries(#"{"kind":"weekly_all","percent":7,\#(when)}"#) == [AgentLimit(name: "Weekly limit", percent: 7)])
        }
        // An unknown kind, a window without a model's name and an entry that says nothing are left out.
        #expect(entries(#"{"kind":"monthly","percent":5,\#(time)},{"kind":"weekly_scoped","percent":5,\#(time)},{"kind":"session"},{"kind":"weekly_all","percent":9}"#)
                == [AgentLimit(name: "Weekly limit", percent: 9)])
    }

    @Test func noLimitsAnEmptyListAndAnUnreadableAnswerAreNotTheSame() {
        for absent in [#"{"rate_limits":null}"#, #"{"session":{}}"#] {
            #expect(parsed(absent) == .absent, "\(absent)")
        }
        for none in [#"{"rate_limits":{"limits":null}}"#, #"{"rate_limits":{}}"#] {
            #expect(parsed(none) == .noLimits, "\(none)")
        }
        #expect(parsed(#"{"rate_limits":{"limits":[]}}"#) == .limits([]))
        for unreadable in ["null", "3", #"{"rate_limits":"no"}"#, #"{"rate_limits":{"limits":"no"}}"#,
                           #"{"rate_limits":{"limits":[{"kind":"monthly","percent":1}]}}"#,
                           #"{"rate_limits":{"limits":[7]}}"#] {
            #expect(parsed(unreadable) == .unreadable, "\(unreadable)")
        }
        // No report at all, as with an API key.
        #expect(ClaudeWire.usageReport(nil) == .noLimits)
    }

    @Test func overFullIsFull() {
        #expect(entries(#"{"kind":"session","percent":150}"#) == [AgentLimit(name: "5-hour limit", percent: 100)])
    }

    @Test func aModelsFamilyIsOneWindowAndTheFullerFigureStays() {
        func scoped(_ model: String, _ percent: String) -> String {
            #"{"kind":"weekly_scoped","percent":\#(percent),"scope":{"model":{"display_name":"\#(model)"}}}"#
        }
        for (sent, family) in [("Opus 5.6", "Opus"), ("Claude Sonnet 5.6", "Sonnet"), ("haiku", "Haiku"), ("Fable 5.2", "Fable")] {
            #expect(entries(scoped(sent, "4"))?.map(\.name) == ["Weekly \(family) limit"], "\(sent)")
        }
        #expect(entries(scoped("Octopus", "4"))?.map(\.name) == ["Weekly Octopus limit"])
        for (first, second) in [("20", "90"), ("90", "20"), ("null", "90"), ("90", "null")] {
            let both = entries(scoped("Opus", first) + "," + scoped("Opus 5.6", second) + #",{"kind":"session","percent":1}"#)
            #expect(both?.map(\.name) == ["Weekly Opus limit", "5-hour limit"] && both?.first?.percent == 90, "\(first) \(second)")
        }
    }

    @Test func aModelsNameIsOneShortSpelledLine() {
        func name(_ model: String) -> String? {
            entries(#"{"kind":"weekly_scoped","percent":1,"scope":{"model":{"display_name":"\#(model)"}}}"#)?.first?.name
        }
        #expect(name(#"Fa\nble\u202e"#) == "Weekly Fa\\nble\\u{202E} limit")
        #expect(name(String(repeating: "x", count: 500)) == "Weekly " + String(repeating: "x", count: 30) + "\u{2026} limit")
        #expect(name("  ") == nil)
    }

    // MARK: - The program

    @Test func itIsAskedAloneWithNoToolsAndNoSession() async throws {
        #expect(try await usage([asked, initLine, answerLine(Self.report), result(), waiting]) == .limits(expected))
        let start = try #require(fixture.starts().first)
        #expect(fixture.starts().count == 1)
        #expect(!start.arguments.contains("--disable-slash-commands"))
        for flag in ["-p", "--safe-mode", "--strict-mcp-config", "--no-session-persistence", "--system-prompt"] {
            #expect(start.arguments.contains(flag), "\(flag)")
        }
        #expect(start.arguments.firstIndex(of: "--tools").map { start.arguments[$0 + 1] } == "")
        for flag in ["--resume", "--session-id", "--allowedTools", "--mcp-config"] {
            #expect(!start.arguments.contains(flag), "\(flag)")
        }
        #expect(start.environment.contains("CLAUDE_CODE_DISABLE_ATTACHMENTS"))
        // The command itself, with nothing in front of it that would make it a message.
        #expect(fixture.received() == [#"{"message":{"content":"/usage","role":"user"},"parent_tool_use_id":null,"type":"user"}"#])
    }

    @Test func onlyVersionsFromTheOneTriedAreAsked() async throws {
        for yes in ["2.1.358 (Claude Code)", "2.1.1000 (Claude Code)", "2.2.0", "3.0.0 (Claude Code)"] {
            #expect(ClaudeStatus.reportsUsage(version: yes), "\(yes)")
        }
        for no in ["2.1.357 (Claude Code)", "1.9.999", "2.1", "2.1.358-beta.1", "v2.1.400", "Claude Code 2.1.400", "", "nonsense"] {
            #expect(!ClaudeStatus.reportsUsage(version: no), "\(no)")
        }
        try fixture.writeVersion("2.1.357 (Claude Code)")
        #expect(try await usage([asked]) == .unsupported)
        #expect(await !ClaudeStatus.reportsUsage(launcher: fixture.launcher))
        #expect(fixture.starts().isEmpty)
        try fixture.writeVersion("2.1.358 (Claude Code)")
        #expect(await ClaudeStatus.reportsUsage(launcher: fixture.launcher))
    }

    @Test func aVersionThatCannotBeReadIsAFailedCheck() async throws {
        for shell in ["exit 3", "true", "echo 2.1.358; exit 1"] {
            try Data((shell + "\n").utf8).write(to: fixture.claudeVersion)
            #expect(try await usage([asked]) == .failed, "\(shell)")
            // The button stays.
            #expect(await ClaudeStatus.reportsUsage(launcher: fixture.launcher), "\(shell)")
        }
        #expect(fixture.starts().isEmpty)
    }

    @Test func aVersionThatIsNotThreeNumbersIsNotAsked() async throws {
        for version in ["2.2.0-beta.1", "who knows", "2.1"] {
            try fixture.writeVersion(version)
            #expect(try await usage([asked]) == .unsupported, "\(version)")
            #expect(await !ClaudeStatus.reportsUsage(launcher: fixture.launcher), "\(version)")
        }
        #expect(fixture.starts().isEmpty)
    }

    /// The program behind a shim can change while the shim does not, so a check asks for the version every time.
    @Test func aCheckAsksTheVersionAgainAndARefreshKeepsOnlyARecentOne() async throws {
        let launcher = fixture.launcher
        #expect(await ClaudeStatus.reportsUsage(launcher: launcher))
        try fixture.writeVersion("2.0.0")
        try fixture.writeScript([asked])
        #expect(await ClaudeStatus.usage(launcher: launcher, limit: .seconds(10)) == .unsupported)
        #expect(fixture.starts().isEmpty)
        #expect(await !ClaudeStatus.reportsUsage(launcher: launcher))
        // Neither a too old nor an unreadable version is kept.
        try fixture.writeVersion("2.1.358")
        #expect(await ClaudeStatus.reportsUsage(launcher: launcher))
    }

    @Test func theVersionIsAskedOncePerProgramByRefreshes() async throws {
        let count = fixture.root.appendingPathComponent("versions")
        try Data("echo v >> '\(count.path)'; echo '2.1.358'\n".utf8).write(to: fixture.claudeVersion)
        func asks() -> Int { ((try? String(contentsOf: count, encoding: .utf8)) ?? "").split(separator: "\n").count }
        let launcher = fixture.launcher
        #expect(await ClaudeStatus.reportsUsage(launcher: launcher))
        #expect(await ClaudeStatus.reportsUsage(launcher: launcher))
        #expect(asks() == 1)
        // Every check asks.
        try fixture.writeScript([asked, answerLine(Self.report), result(), waiting])
        #expect(await ClaudeStatus.usage(launcher: launcher, limit: .seconds(10)) == .limits(expected))
        #expect(asks() == 2)
        // The program was updated.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 5)],
                                              ofItemAtPath: fixture.bin.appendingPathComponent("claude").path)
        #expect(await ClaudeStatus.reportsUsage(launcher: launcher))
        #expect(asks() == 3)
    }

    // MARK: - Anything but the local answer

    private var answered: [String] { [asked, initLine, answerLine(Self.report)] }

    /// Each of these may mean a model was asked: the program is ended at once and nothing is asked again.
    @Test func anythingButTheLocalAnswerBlocksAtOnce() async throws {
        let others = [
            #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m"}}}"#,
            #"{"type":"assistant","message":{"id":"m","model":"claude-haiku","content":[]}}"#,
            #"{"type":"assistant","message":{"id":"m","model":"<synthetic>","content":[]}}"#,
            #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour"}}"#,
            #"{"type":"user","message":{"role":"user","content":[]}}"#,
            #"{"type":"system","subtype":"api_retry"}"#,
            #"{"type":"system","subtype":"status","status":"requesting"}"#,
            #"{"type":"system","subtype":"status"}"#,
            #"{"type":"control_request","request_id":"r","request":{"subtype":"can_use_tool","tool_name":"Bash"}}"#,
            #"{"type":"something_new"}"#,
            #"{"type":"system","subtype":"init","session_id":"s","slash_commands":["compact","clear"]}"#,
        ]
        for line in others {
            let before = ContinuousClock.now
            #expect(try await usage([asked, send(line), hang], limit: .seconds(30)) == .blocked, "\(line)")
            #expect(ContinuousClock.now - before < .seconds(10), "\(line)")
        }
        // Also once the answer is there.
        #expect(try await usage(answered + [send(others[0]), hang], limit: .seconds(30)) == .blocked)
        #expect(try await usage(answered + [result(turns: 1), waiting]) == .blocked)
    }

    private var harmless: [String] {
        ["informational", "session_writes_lost", "session_state_changed", "commands_changed", "plugin_install",
         "hook_started", "hook_progress", "hook_response"]
            .map { send(#"{"type":"system","subtype":"\#($0)"}"#) }
            + [send(#"{"type":"system","subtype":"status","status":null}"#)]
    }

    @Test func harmlessLinesBeforeTheAnswerAreReadPast() async throws {
        #expect(try await usage([asked, initLine] + harmless + [answerLine(Self.report), result(), waiting]) == .limits(expected))
    }

    @Test func harmlessLinesAfterTheAnswerLeaveItCounting() async throws {
        #expect(try await usage(answered + harmless + [result(), waiting]) == .limits(expected))
    }

    /// A harmless line is not the answer.
    @Test func harmlessLinesAndNoAnswerStillBlock() async throws {
        #expect(try await usage([asked] + harmless + [hang], limit: .seconds(2)) == .blocked)
        #expect(try await usage([asked] + harmless) == .blocked)
        #expect(try await usage([asked] + harmless + [result(), waiting]) == .blocked)
    }

    @Test func aProgramThatListsUsageIsAsked() async throws {
        let listed = send(#"{"type":"system","subtype":"init","session_id":"s","slash_commands":["clear","usage"]}"#)
        #expect(try await usage([asked, listed, answerLine(Self.report), result(), waiting]) == .limits(expected))
    }

    @Test func aHangOrAnEarlyEndWithNoAnswerBlocks() async throws {
        #expect(try await usage([asked, hang], limit: .seconds(2)) == .blocked)
        #expect(try await usage([asked, initLine, hang], limit: .seconds(2)) == .blocked)
        #expect(try await usage([asked]) == .blocked)
        #expect(try await usage([asked, result(), waiting]) == .blocked)
        #expect(try await usage([asked, result(failed: true), waiting]) == .blocked)
    }

    @Test func alocalAnswerThatFailsOnlyFails() async throws {
        #expect(try await usage(answered + [hang], limit: .seconds(2)) == .failed)
        #expect(try await usage(answered) == .failed)
        #expect(try await usage(answered + [result(failed: true), waiting]) == .failed)
        #expect(try await usage([asked, answerLine("null"), result(), waiting]) == .failed)
    }

    private func cancelled(_ steps: [String], after wait: Duration) async throws -> ClaudeUsage {
        try fixture.writeScript(steps)
        let launcher = fixture.launcher
        let check = Task { await ClaudeStatus.usage(launcher: launcher, limit: .seconds(60)) }
        let deadline = ContinuousClock.now + .seconds(10)
        while fixture.received().isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: wait)
        let before = ContinuousClock.now
        check.cancel()
        let answer = await check.value
        #expect(ContinuousClock.now - before < .seconds(5))
        return answer
    }

    @Test func aCancelledCheckEndsItsProgram() async throws {
        #expect(try await cancelled([asked, hang], after: .zero) == .failed)
    }

    /// The event is read and the program already being ended when the check is cancelled.
    @Test func aCancelAfterSuchAnEventStillBlocks() async throws {
        let event = send(#"{"type":"stream_event","event":{"type":"message_start"}}"#)
        let stubborn = #"{"ignoreSignals":true}"#
        #expect(try await cancelled([stubborn, asked, event, hang], after: .milliseconds(700)) == .blocked)
    }
}
