@testable import BismuthAgents
import BismuthCore
@testable import BismuthKit
import Foundation
import Observation
import Testing

private let weekly = AgentLimit(name: "Weekly limit", percent: 40, resetsAt: Date(timeIntervalSince1970: 4_102_444_800))
private let hours = AgentLimit(name: "5-hour limit", percent: 100, resetsAt: Date(timeIntervalSince1970: 4_102_444_800))

/// A stand-in `codex` in the fixture's own folder: it answers the two questions asked before a start, then greets and
/// answers `account/rateLimits/read`. A test never finds a program installed on this Mac.
@MainActor
func installCodex(_ f: AppFixture, answer: String? = nil, reply: String? = nil,
                          appServer: String? = nil, loggedIn: Bool = true) throws -> URL {
    let bin = f.root.appendingPathComponent("agent-bin", isDirectory: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let log = f.root.appendingPathComponent("codex-read")
    let features = CodexLimits.featuresOff.map { "\($0) stable false\\n" }.joined()
    let second = reply ?? #"{"id":2,"result":\#(answer ?? #"{"rateLimits":{"primary":null,"secondary":null}}"#)}"#
    let server = appServer ?? """
    read line; echo "$line" >> '\(log.path)'; echo '{"id":1,"result":{}}'
    read line; echo "$line" >> '\(log.path)'
    read line; echo "$line" >> '\(log.path)'; echo '\(second)'
    read line
    """
    let script = """
    #!/bin/sh
    case "$*" in
      "login status") exit \(loggedIn ? 0 : 1);;
      "features list") printf '\(features)'; exit 0;;
      *"mcp list --json") echo '[]'; exit 0;;
    esac
    \(server)
    """
    let file = bin.appendingPathComponent("codex")
    try script.write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    let data = f.app.dataDirectory, home = f.root, path = bin.path
    f.app.makeLauncher = { AgentLauncher(dataDirectory: data, home: home, loginPath: { path }, extraFolders: []) }
    return log
}

extension ProcessSuites {
    @Suite @MainActor struct AgentLimitsAppTests {
        @Test func reportsAreMergedAndForgotten() async throws {
            try await withFixture { f in
                f.app.setAgentsOn(true)
                #expect(f.app.limits(of: .codex).isEmpty)
                #expect(f.app.agentLimitsChecked[.codex] == nil)
                let at = Date(timeIntervalSince1970: 5)
                f.app.noteLimits(AgentLimitsReport([hours, weekly], full: true), of: .codex, at: at)
                var less = hours
                less.percent = 10
                f.app.noteLimits(AgentLimitsReport([less], full: false), of: .codex, at: at + 1)
                #expect(f.app.limits(of: .codex) == [less, weekly])
                // A partial report is not a check.
                #expect(f.app.agentLimitsChecked[.codex] == at)
                #expect(f.app.limits(of: .claude).isEmpty)
                // A passed reset is not shown.
                #expect(f.app.limits(of: .codex, now: Date(timeIntervalSince1970: 5_000_000_000)).isEmpty)
                f.app.noteLimits(AgentLimitsReport([], full: true), of: .codex)
                #expect(f.app.limits(of: .codex).isEmpty)

                f.app.noteLimits(AgentLimitsReport([weekly], full: true), of: .codex)
                f.app.setAgentsOn(false)
                #expect(f.app.limits(of: .codex).isEmpty)
                #expect(f.app.agentLimitsChecked.isEmpty)
                f.app.noteLimits(AgentLimitsReport([weekly], full: true), of: .codex)
                #expect(f.app.agentLimits.isEmpty)
            }
        }

        @Test func checkNow() async throws {
            try await withFixture { f in
                let log = try installCodex(f, answer: #"{"rateLimits":{"primary":{"usedPercent":40,"windowDurationMins":10080,"resetsAt":4102444800}}}"#)
                await f.app.checkCodexLimits()
                #expect(!FileManager.default.fileExists(atPath: log.path))
                f.app.setAgentsOn(true)
                async let first: Void = f.app.checkCodexLimits()
                async let second: Void = f.app.checkCodexLimits()
                _ = await (first, second)
                #expect(f.app.limits(of: .codex) == [weekly])
                #expect(f.app.agentLimitsChecked[.codex] != nil)
                #expect(!f.app.isCheckingCodexLimits)
                let read = try String(contentsOf: log, encoding: .utf8)
                #expect(read.split(separator: "\n").count == 3)
                #expect(!read.contains("turn/") && !read.contains("thread/"))
            }
        }

        @Test func aReachedLimitOutlivesItsSession() async throws {
            try await withFixture { f in
                let script = AgentScript()
                f.app.makeConversation = { _, _ in ScriptedConversation(script) }
                f.app.setAgentsOn(true)
                await f.app.refreshAgents()
                let agent = ChatAgent(kind: .codex, model: "", modelName: "")
                f.app.choose(agent)
                let first = try #require(f.app.current)
                let id = first.id
                script.answer([.failed(.limit("theirs", reached: hours))])
                first.send("one")
                #expect(await waitUntil { !first.isGenerating && f.app.limitReached(of: id) == hours })
                // Another chat is opened and the idle session goes; the list still knows.
                f.app.newChat()
                await f.app.flushSaves()   // it goes once it is saved
                #expect(!f.app.liveSessions.contains { $0.id == id })
                #expect(f.app.limitReached(of: id) == hours)
                #expect(f.app.limitReached(of: id, now: Date(timeIntervalSince1970: 5_000_000_000)) == nil)

                await f.app.open(id)
                await f.app.refreshAgents()
                let again = try #require(f.app.current)
                script.answer([.session("th"), .text("yes"), .finished])
                again.send("two")
                #expect(await waitUntil { !again.isGenerating && f.app.limitReached(of: id) == nil })

                @MainActor func reach() async {
                    script.answer([.failed(.limit("theirs", reached: hours))])
                    again.send("more")
                    #expect(await waitUntil { !again.isGenerating && f.app.limitReached(of: id) == hours })
                }
                await reach()
                again.setAgent(ChatAgent(kind: .codex, model: "other", modelName: "Other"))
                #expect(f.app.limitReached(of: id) == nil)
                await reach()
                f.app.setAgentsOn(false)
                #expect(f.app.limitReached(of: id) == nil)
                f.app.setAgentsOn(true)
                await f.app.refreshAgents()
                await reach()
                await f.app.delete(id)
                #expect(f.app.limitReached(of: id) == nil)
            }
        }

        /// A failure that doesn't say which limit takes the app's, but only one that is full.
        @Test func aFailureBeforeTheFiguresTakesTheAppsFullOne() async throws {
            try await withFixture { f in
                let script = AgentScript()
                f.app.makeConversation = { _, _ in ScriptedConversation(script) }
                f.app.setAgentsOn(true)
                await f.app.refreshAgents()
                f.app.choose(ChatAgent(kind: .codex, model: "", modelName: ""))
                let session = try #require(f.app.current)
                var nearly = hours
                nearly.percent = 99
                for (known, expected) in [(nearly, nil), (hours, hours)] {
                    f.app.noteLimits(AgentLimitsReport([known], full: true), of: .codex)
                    script.answer([.failed(.limit("theirs"))])
                    session.send("one")
                    #expect(await waitUntil { !session.isGenerating })
                    #expect(f.app.limitReached(of: session.id) == expected)
                }
                let notices = session.log.blocks.compactMap { if case .notice(_, _, let text) = $0 { text } else { nil } }
                #expect(notices.last == AgentFailure.limit("theirs", reached: hours).line(.codex))
            }
        }

        @Test func anAllowedEventEndsTheReachedLimit() async throws {
            try await withFixture { f in
                let script = AgentScript()
                f.app.makeConversation = { _, _ in ScriptedConversation(script) }
                f.app.setAgentsOn(true)
                await f.app.refreshAgents()
                func report(_ info: String) -> AgentLimitsReport {
                    let line = ClaudeWire.decode(Data(#"{"type":"rate_limit_event","rate_limit_info":{"resetsAt":4102444800,\#(info)}}"#.utf8))
                    guard case .rateLimit(_, _, let limit?) = line else { return AgentLimitsReport([], full: false) }
                    return AgentLimitsReport([limit], full: false)
                }
                @MainActor func reach(_ kind: AgentKind) async throws -> UUID {
                    f.app.newChat()
                    f.app.choose(ChatAgent(kind: kind, model: kind == .claude ? "opus" : "", modelName: ""))
                    let session = try #require(f.app.current)
                    script.answer([.failed(.limit("theirs", reached: hours))])
                    session.send("one")
                    #expect(await waitUntil { !session.isGenerating && f.app.limitReached(of: session.id) == hours })
                    return session.id
                }
                let claude = try await reach(.claude)
                let codex = try await reach(.codex)
                f.app.noteLimits(report(#""status":"rejected","rateLimitType":"five_hour""#), of: .claude)
                #expect(f.app.limits(of: .claude).map(\.percent) == [100])
                // Another window says nothing about this one.
                f.app.noteLimits(report(#""status":"allowed","rateLimitType":"seven_day""#), of: .claude)
                #expect(f.app.limitReached(of: claude) == hours)

                f.app.noteLimits(report(#""status":"allowed","rateLimitType":"five_hour""#), of: .claude)
                #expect(f.app.limits(of: .claude).first { $0.name == "5-hour limit" }?.percent == nil)
                #expect(f.app.limitReached(of: claude) == nil)
                #expect(f.app.limitReached(of: codex) == hours)
            }
        }

        /// Opens a new chat of this agent whose reply is turned down by `hours`.
        private func reach(_ kind: AgentKind, _ f: AppFixture, _ script: AgentScript) async throws -> UUID {
            f.app.newChat()
            f.app.choose(ChatAgent(kind: kind, model: kind == .claude ? "opus" : "", modelName: ""))
            let session = try #require(f.app.current)
            script.answer([.failed(.limit("theirs", reached: hours))])
            session.send("one")
            #expect(await waitUntil { !session.isGenerating && f.app.limitReached(of: session.id) == hours })
            return session.id
        }

        private func scripted(_ f: AppFixture) async -> AgentScript {
            let script = AgentScript()
            f.app.makeConversation = { _, _ in ScriptedConversation(script) }
            f.app.setAgentsOn(true)
            await f.app.refreshAgents()
            return script
        }

        /// Whether anyone reading the chats' reached limits would be told to read them again.
        private func tellsReaders(_ f: AppFixture, of chat: UUID, _ change: () -> Void) -> Bool {
            final class Told: @unchecked Sendable { var yes = false }
            let told = Told()
            withObservationTracking { _ = f.app.limitReached(of: chat) } onChange: { told.yes = true }
            change()
            return told.yes
        }

        @Test func nothingToForgetTellsNobody() async throws {
            try await withFixture { f in
                let script = await scripted(f)
                let chat = try await reach(.codex, f, script)
                var allowed = AgentLimit(name: "5-hour limit")
                allowed.endsRejection = true
                var below = hours
                below.percent = 50
                // Another chat, with nothing of its own to forget.
                f.app.newChat()
                f.app.choose(ChatAgent(kind: .codex, model: "", modelName: ""))
                let other = try #require(f.app.current)
                #expect(other.id != chat)
                let told = tellsReaders(f, of: chat) {
                    // Of the other agent, of a window nobody reached, and partial.
                    f.app.noteLimits(AgentLimitsReport([allowed], full: false), of: .claude)
                    f.app.noteLimits(AgentLimitsReport([below], full: false), of: .codex)
                    f.app.noteLimits(AgentLimitsReport([weekly, hours], full: true), of: .codex)
                    other.setAgent(ChatAgent(kind: .codex, model: "x", modelName: "X"))
                }
                #expect(!told)
                #expect(f.app.limitReached(of: chat) == hours)
            }
        }

        @Test func aLostSignInClearsItsChats() async throws {
            try await withFixture { f in
                let script = await scripted(f)
                let claude = try await reach(.claude, f, script)
                let codex = try await reach(.codex, f, script)
                _ = try installCodex(f, loggedIn: false)
                f.app.offeredAgents = [.codex]
                await f.app.refreshAgents()
                #expect(f.app.limitReached(of: codex) == nil)
                #expect(f.app.limitReached(of: claude) == hours)
            }
        }

        @Test func aFullReportBelowAHundredClearsItsWindow() async throws {
            try await withFixture { f in
                let script = await scripted(f)
                let claude = try await reach(.claude, f, script)
                let codex = try await reach(.codex, f, script)
                var below = hours
                below.percent = 99
                f.app.noteLimits(AgentLimitsReport([hours, weekly], full: true), of: .codex)
                f.app.noteLimits(AgentLimitsReport([below], full: false), of: .codex)
                #expect(f.app.limitReached(of: codex) == hours)
                f.app.noteLimits(AgentLimitsReport([below], full: true), of: .codex)
                #expect(f.app.limitReached(of: codex) == nil)
                #expect(f.app.limitReached(of: claude) == hours)
            }
        }

        @Test func aFullReportWithoutAWindowClearsItsReached() async throws {
            try await withFixture { f in
                let script = await scripted(f)
                let claude = try await reach(.claude, f, script)
                let codex = try await reach(.codex, f, script)
                f.app.noteLimits(AgentLimitsReport([weekly], full: false), of: .codex)
                #expect(f.app.limitReached(of: codex) == hours)
                f.app.noteLimits(AgentLimitsReport([weekly], full: true), of: .codex)
                #expect(f.app.limitReached(of: codex) == nil)
                #expect(f.app.limitReached(of: claude) == hours)
            }
        }

        @Test func limitsAreNotWrittenWhenNothingChanged() async throws {
            try await withFixture { f in
                f.app.setAgentsOn(true)
                await f.app.refreshAgents()
                @MainActor func told(_ change: () -> Void) -> Bool {
                    final class Told: @unchecked Sendable { var yes = false }
                    let told = Told()
                    withObservationTracking { _ = f.app.limits(of: .codex) } onChange: { told.yes = true }
                    change()
                    return told.yes
                }
                #expect(!told { f.app.noteLimits(AgentLimitsReport([], full: false), of: .codex) })
                f.app.noteLimits(AgentLimitsReport([hours, weekly], full: true), of: .codex)
                #expect(!told {
                    f.app.noteLimits(AgentLimitsReport([hours, weekly], full: true), of: .codex, at: Date(timeIntervalSince1970: 9))
                    f.app.noteLimits(AgentLimitsReport([weekly], full: false), of: .codex, at: Date(timeIntervalSince1970: 10))
                })
                // Checked again all the same.
                #expect(f.app.agentLimitsChecked[.codex] == Date(timeIntervalSince1970: 9))
                var less = hours
                less.percent = 10
                #expect(told { f.app.noteLimits(AgentLimitsReport([less], full: false), of: .codex) })
            }
        }

        /// Each limit keeps the time its own figure came; an event without one moves nothing.
        @Test func eachFigureKeepsWhenItWasReported() async throws {
            try await withFixture { f in
                f.app.setAgentsOn(true)
                await f.app.refreshAgents()
                let (first, second) = (Date(timeIntervalSince1970: 100), Date(timeIntervalSince1970: 900))
                f.app.noteLimits(AgentLimitsReport([hours], full: false), of: .claude, at: first)
                f.app.noteLimits(AgentLimitsReport([weekly], full: false), of: .claude, at: second)
                var bare = hours
                bare.percent = nil
                f.app.noteLimits(AgentLimitsReport([bare], full: false), of: .claude, at: Date(timeIntervalSince1970: 2000))
                #expect(f.app.agentLimitsReported[.claude] == [hours.name: first, weekly.name: second])
                #expect(f.app.agentLimitsChecked[.claude] == nil)
                f.app.setAgentsOn(false)
                #expect(f.app.agentLimitsReported.isEmpty)
            }
        }

        @Test func codexIsStaleFiveMinutesAfterAFullCheck() async throws {
            try await withFixture { f in
                f.app.setAgentsOn(true)
                let now = Date(timeIntervalSince1970: 10_000)
                #expect(!f.app.limitsAreStale(.codex, now: now))
                f.app.agentStatus[.codex] = .ready
                #expect(f.app.limitsAreStale(.codex, now: now))
                f.app.noteLimits(AgentLimitsReport([], full: true), of: .codex, at: now - 299)
                #expect(!f.app.limitsAreStale(.codex, now: now))
                #expect(f.app.limitsAreStale(.codex, now: now + 2))
                // The clock was set back: a check "in the future" is as far off.
                #expect(!f.app.limitsAreStale(.codex, now: now - 500))
                #expect(f.app.limitsAreStale(.codex, now: now - 600))
                f.app.setAgentsOn(false)
                #expect(!f.app.limitsAreStale(.codex, now: now + 1000))
            }
        }

        @Test func aChangedClockWritesTheTimesAgain() async throws {
            try await withFixture { f in
                let day = f.app.listDay
                NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
                #expect(await waitUntil { f.app.listDay != day })
            }
        }

        @Test func aWindowUnderANewNameLeavesTheOld() async throws {
            try await withFixture { f in
                f.app.setAgentsOn(true)
                await f.app.refreshAgents()
                f.app.noteLimits(AgentLimitsReport([hours], full: true), of: .codex)
                f.app.noteLimits(AgentLimitsReport([weekly], full: false, removed: [hours.name]), of: .codex)
                #expect(f.app.limits(of: .codex) == [weekly])
            }
        }

        @Test func aCheckNowTurnedDownClears() async throws {
            try await withFixture { f in
                _ = try installCodex(f, reply: #"{"id":2,"error":{"code":-32600,"message":"chatgpt authentication required to read rate limits"}}"#)
                f.app.setAgentsOn(true)
                f.app.noteLimits(AgentLimitsReport([weekly], full: true), of: .codex)
                await f.app.checkCodexLimits()
                #expect(f.app.limits(of: .codex).isEmpty)
            }
        }

        // MARK: - No program left behind

        /// A `codex` whose app-server never answers; its process id lands in the returned file.
        private func installSilentCodex(_ f: AppFixture) throws -> URL {
            let pid = f.root.appendingPathComponent("codex-pid")
            _ = try installCodex(f, appServer: "echo $$ > '\(pid.path)'; exec /bin/sleep 60")
            return pid
        }

        private func started(_ file: URL) async throws -> Int32 {
            func read() -> Int32? {
                (try? String(contentsOf: file, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .newlines)) }
            }
            #expect(await waitUntil { read() != nil })
            return try #require(read())
        }

        private func gone(_ pid: Int32) async -> Bool { await waitUntil { kill(pid, 0) != 0 } }

        @Test func aCheckThatTimesOutLeavesNoProgram() async throws {
            try await withFixture { f in
                let file = try installSilentCodex(f)
                f.app.setAgentsOn(true)
                let launcher = try #require(f.app.agentLauncher)
                #expect(await CodexStatus.limits(launcher: launcher, limit: .seconds(5)) == nil)
                let pid = try await started(file)
                #expect(kill(pid, 0) != 0)
            }
        }

        @Test(arguments: [false, true]) func endingACheckLeavesNoProgram(quitting: Bool) async throws {
            try await withFixture { f in
                let file = try installSilentCodex(f)
                f.app.setAgentsOn(true)
                let check = Task { await f.app.checkCodexLimits() }
                let pid = try await started(file)
                #expect(kill(pid, 0) == 0)
                if quitting { await f.app.shutdown() } else { f.app.setAgentsOn(false) }
                #expect(await gone(pid))
                await check.value
                #expect(!f.app.isCheckingCodexLimits)
            }
        }
    }
}
