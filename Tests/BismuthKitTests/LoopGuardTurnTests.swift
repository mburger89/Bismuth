@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Answers with fixed text, or with the next of `answers` (the last one repeats). Counts its runs.
private final class ScriptedTool: BismuthTool, @unchecked Sendable {
    let spec: ToolSpec
    private let answers: [String]
    private let lock = NSLock()
    private var count = 0

    /// Picture bytes returned with the next runs, in order (the last repeats); empty is no picture.
    var pictures: [Data] = []
    var fails = false
    /// Image files returned as the model's picture, in order (the last repeats), like an MCP image result.
    var modelImages: [URL] = []

    init(name: String, answers: [String] = ["ok"], readOnly: Bool = true, group: ToolGroup = .files) {
        spec = ToolSpec(name: name, description: "stub", parameters: .object(["type": .string("object")]),
                        isReadOnly: readOnly, group: group, choosesTarget: false)
        self.answers = answers
    }

    var runs: Int { lock.withLock { count } }

    func targetURL(for call: ToolCall) async -> URL? { nil }

    func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        let index = lock.withLock { () -> Int in defer { count += 1 }; return count }
        let picture = pictures.isEmpty ? nil : pictures[min(index, pictures.count - 1)]
        let file = modelImages.isEmpty ? nil : modelImages[min(index, modelImages.count - 1)]
        return ToolOutput(text: answers[min(index, answers.count - 1)], snapshot: picture, isError: fails, imageForModel: file)
    }
}

private func callText(_ name: String = "stub_tool", _ arguments: [String: Any] = [:]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

@MainActor
@Suite struct LoopGuardTurnTests {
    private static let page = "The model keeps opening the same page."
    private static let repeating = "The model is repeating itself."

    @Test func theSamePageOpenedAgainAndAgainIsNamed() async throws {
        let open = ScriptedTool(name: "web_open", group: .web)
        let r = try await rig(replies: same(4, try callText("web_open", ["url": "https://93.184.216.34/"])) + [["Done."]], tools: [open])
        r.session.send("go")
        #expect(await r.waitPaused())
        #expect(r.notices.last == Self.page)
        #expect(r.session.activity.asks == "Keeps opening one page. Go on?")
        await r.finish()
    }

    @Test func anyOtherLoopIsOnlyRepeating() async throws {
        let tool = ScriptedTool(name: "stub_tool")
        let r = try await rig(replies: same(4, try callText()) + [["Done."]], tools: [tool])
        r.session.send("go")
        #expect(await r.waitPaused())
        #expect(r.notices.last == Self.repeating)
        #expect(r.session.activity.asks == "Keeps repeating itself. Go on?")
        await r.finish()
    }

    /// Only a page that was opened may be said to have been: a followed link that opened counts, a failed one and a read don't.
    @Test(arguments: [("web_follow", false, true), ("web_follow", true, false), ("web_read", false, false), ("web_open", true, true)])
    func onlyAnOpenedPageIsCalledOpened(name: String, fails: Bool, opened: Bool) async throws {
        let tool = ScriptedTool(name: name, group: .web)
        tool.fails = fails
        let r = try await rig(replies: same(4, try callText(name, ["url": "https://93.184.216.34/"])) + [["Done."]], tools: [tool])
        r.session.send("go")
        #expect(await r.waitPaused())
        #expect(r.notices.last == (opened ? Self.page : Self.repeating))
        #expect(r.session.activity.asks == (opened ? "Keeps opening one page. Go on?" : "Keeps repeating itself. Go on?"))
        await r.finish()
    }

    /// Two pages in turns are not the same page.
    @Test func twoPagesInTurnsAreOnlyRepeating() async throws {
        let open = ScriptedTool(name: "web_open", group: .web)
        let pair = try [[callText("web_open", ["url": "https://93.184.216.34/a"])], [callText("web_open", ["url": "https://93.184.216.34/b"])]]
        let r = try await rig(replies: pair + pair + pair + pair + [["Done."]], tools: [open])
        r.session.send("go")
        #expect(await r.waitPaused())
        #expect(r.notices.last == Self.repeating)
        await r.finish()
    }

    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let paramsFile: URL
        let folder: URL

        var records: [ToolBlockRecord] {
            session.log.blocks.compactMap { if case .tool(_, let r) = $0 { r } else { nil } }
        }
        var toolIDs: [String] {
            session.log.blocks.compactMap { if case .tool(let id, _) = $0 { id } else { nil } }
        }
        var notices: [String] {
            session.log.blocks.compactMap { if case .notice(_, _, let t) = $0 { t } else { nil } }
        }
        var params: [GenerateParams] {
            guard let text = try? String(contentsOf: paramsFile, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(GenerateParams.self, from: Data($0.utf8)) }
        }
        var paused: Bool { session.pausedNoticeID != nil }

        func waitPaused() async -> Bool { await waitUntil { self.session.pausedNoticeID != nil } }
        func waitPaused(notices count: Int) async -> Bool {
            await waitUntil { self.notices.filter { $0 == "The model is repeating itself." }.count == count && self.paused }
        }
        func waitDone() async -> Bool { await waitUntil { !self.session.isGenerating } }

        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func rig(replies: [[String]], tools: [any BismuthTool], level: PermissionLevel = .fullAccess,
                     limit: Int? = nil, readable: URL? = nil) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-lgt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = folder.appendingPathComponent("params.jsonl")
        let f = try AppFixture(script: ["replies": replies, "delayMs": 1, "recordParamsTo": record.path],
                               tools: ToolRegistry(tools: tools))
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var settings = await f.permissions.settings
            if let limit { settings.maxToolSteps = limit }
            settings.scopes.readable.append(folder.path)
            if let readable { settings.scopes.readable.append(readable.path) }
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            let session = try #require(f.app.current)
            session.permissionLevel = level
            return Rig(f: f, session: session, paramsFile: record, folder: folder)
        } catch {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private func same(_ count: Int, _ call: String? = nil, then rest: [[String]] = [["Done."]]) throws -> [[String]] {
        let call = try call ?? callText()
        return Array(repeating: [call], count: count) + rest
    }

    @Test func secondSameResultGetsTheNote() async throws {
        let tool = ScriptedTool(name: "stub_tool")
        let r = try await rig(replies: same(2), tools: [tool])
        defer { await r.finish() }
        await r.f.send("go")
        try #require(r.records.count > 1)
        #expect(r.records[1].result == LoopGuard.note(step: 1) + "\nok")
        #expect(r.records[0].result == "ok")
        #expect(tool.runs == 2)
    }

    @Test func thirdIsSkipped() async throws {
        let tool = ScriptedTool(name: "stub_tool")
        let r = try await rig(replies: same(3), tools: [tool])
        defer { await r.finish() }
        await r.f.send("go")
        let skip = LoopGuard.skipNote(steps: [1, 2])
        #expect(tool.runs == 2)
        try #require(r.records.count > 2)
        #expect(r.records[2].status == .done)
        #expect(r.records[2].result == skip)
        #expect(r.params.last?.messages.last { $0.role == "tool" }?.content == skip)
    }

    @Test func fourthPauses() async throws {
        let tool = ScriptedTool(name: "stub_tool")
        let r = try await rig(replies: same(4), tools: [tool])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        #expect(r.notices.last == "The model is repeating itself.")
        #expect(r.session.log.blocks.last?.id == r.session.pausedNoticeID)
        #expect(r.session.isGenerating)
        #expect(tool.runs == 2)
        try #require(r.records.count > 3)
        #expect(r.records[3].result == LoopGuard.skipNote(steps: [1, 2]))
        #expect(r.f.app.awaitingApprovalChatIDs.contains(r.session.id))
        #expect(r.f.app.turnLine.current == nil)
        r.session.stop()
        #expect(await r.waitDone())
    }

    @Test func continueResumesWithCountsKept() async throws {
        let tool = ScriptedTool(name: "stub_tool")
        let r = try await rig(replies: same(4), tools: [tool])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        r.session.continueReply()
        #expect(await r.waitDone())
        #expect(r.session.pausedNoticeID == nil)
        #expect(r.session.log.blocks.contains { if case .assistantText(_, "Done.", _) = $0 { true } else { false } })
        #expect(r.f.app.awaitingApprovalChatIDs.isEmpty)
        #expect(r.f.app.sleepGuard.isHeld == false)
    }

    @Test func aSecondPauseAfterContinue() async throws {
        let tool = ScriptedTool(name: "stub_tool")
        let r = try await rig(replies: same(5), tools: [tool])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        r.session.continueReply()
        #expect(await r.waitPaused(notices: 2))
        r.session.continueReply()
        #expect(await r.waitDone())
        #expect(r.notices.filter { $0 == "The model is repeating itself." }.count == 2)
    }

    @Test func readFileKeepsItsOwnNote() async throws {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-lgt-read-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.txt")
        try "hello".write(to: file, atomically: true, encoding: .utf8)
        let call = try callText("read_file", ["path": file.path])
        let r = try await rig(replies: same(3, call), tools: [ReadFileTool()], readable: folder)
        defer { await r.finish() }
        await r.f.send("go")
        try #require(r.records.count > 2)
        let second = try #require(r.records[1].result)
        #expect(second.hasPrefix("[Bismuth: you already read this file at step 1"))
        #expect(!second.contains("this exact call"))
        #expect(r.records[2].result == LoopGuard.skipNote(steps: [1, 2]))
    }

    @Test func failedReadsStillGetTheGuardNote() async throws {
        let call = try callText("read_file", ["path": "/nonexistent-loop-fix/none.txt"])
        let r = try await rig(replies: same(2, call), tools: [ReadFileTool()])
        defer { await r.finish() }
        await r.f.send("go")
        try #require(r.records.count > 1)
        let second = try #require(r.records[1].result)
        #expect(second.hasPrefix(LoopGuard.note(step: 1)))
    }

    @Test func twoToolCyclePauses() async throws {
        let a = ScriptedTool(name: "tool_a")
        let b = ScriptedTool(name: "tool_b")
        let replies = try [[callText("tool_a")], [callText("tool_b")], [callText("tool_a")], [callText("tool_b")],
                       [callText("tool_a")], [callText("tool_b")], ["Done."]]
        let r = try await rig(replies: replies, tools: [a, b])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        #expect(r.records.count == 6)
        #expect(a.runs == 2 && b.runs == 2)
        r.session.stop()
        #expect(await r.waitDone())
    }

    @Test func alternatingResultsCyclePauses() async throws {
        let tool = ScriptedTool(name: "stub_tool", answers: ["x", "y", "x", "y", "x", "y"])
        let r = try await rig(replies: same(6), tools: [tool])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        try #require(r.records.count > 3)
        #expect(r.records[3].result == LoopGuard.note(step: 2) + "\ny")
        #expect(r.records.count == 6)
        r.session.stop()
        #expect(await r.waitDone())
    }

    @Test func pauseSettlesTheRestOfTheStep() async throws {
        let tool = ScriptedTool(name: "stub_tool")
        let other = ScriptedTool(name: "other_tool")
        let step = try [String](repeating: callText(), count: 4) + [callText("other_tool")]
        let r = try await rig(replies: [[step.joined(separator: "\n")], ["Done."]], tools: [tool, other])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        try #require(r.records.count == 5)
        #expect(r.records[3].result == LoopGuard.skipNote(steps: [1, 2]))
        #expect(r.records[4].status == .notRun)
        #expect(other.runs == 0)
        r.session.stop()
        #expect(await r.waitDone())
    }

    @Test func deniedCallsAreAskedAgain() async throws {
        let tool = ScriptedTool(name: "stub_tool", readOnly: false, group: .shell)
        let r = try await rig(replies: same(3), tools: [tool], level: .askFirst)
        defer { await r.finish() }
        r.session.send("go")
        for index in 0..<3 {
            #expect(await waitUntil { r.records.count > index && r.records[index].status == .awaitingApproval })
            r.session.deny(r.toolIDs[index])
        }
        #expect(await r.waitDone())
        #expect(r.records.allSatisfy { $0.status == .denied && $0.result == ToolTurn.denied })
        #expect(tool.runs == 0)
    }

    @Test func newMessageStartsFresh() async throws {
        let tool = ScriptedTool(name: "stub_tool")
        let r = try await rig(replies: [[callText()], [callText()], ["Done."], [callText()], ["Done again."]], tools: [tool])
        defer { await r.finish() }
        await r.f.send("one")
        await r.f.send("two")
        try #require(r.records.count == 3)
        #expect(r.records[2].result == "ok")
        #expect(tool.runs == 3)
    }

    @Test func changingResultIsNeverSkipped() async throws {
        let tool = ScriptedTool(name: "stub_tool", answers: (1...5).map { "n=\($0)" })
        let r = try await rig(replies: same(5), tools: [tool])
        defer { await r.finish() }
        await r.f.send("go")
        #expect(tool.runs == 5)
        #expect(r.records.map(\.result) == (1...5).map { "n=\($0)" })
        #expect(!r.notices.contains("The model is repeating itself."))
    }

    @Test(arguments: [ChatSession.StopOrigin.user, .modelSwitch])
    func stopWhilePausedEnds(origin: ChatSession.StopOrigin) async throws {
        let tool = ScriptedTool(name: "stub_tool")
        let r = try await rig(replies: same(4), tools: [tool])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        r.session.stop(origin: origin)
        #expect(await r.waitDone())
        #expect(r.notices.last == (origin == .user ? "Stopped." : AppModel.modelChangedNotice))
        #expect(r.f.app.awaitingApprovalChatIDs.isEmpty)
        #expect(r.f.app.sleepGuard.isHeld == false)
        #expect(r.session.pausedNoticeID == nil)
    }

    @Test func typedMessageWhilePausedSteers() async throws {
        let tool = ScriptedTool(name: "stub_tool")
        let r = try await rig(replies: same(4, then: [[callText()], ["Done."]]), tools: [tool])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        guard case .queued = r.session.submit("try another way", images: []) else { Issue.record("not queued"); return }
        #expect(await r.waitDone())
        let blocks = r.session.log.blocks
        let noticeIndex = try #require(blocks.firstIndex { if case .notice(_, _, "The model is repeating itself.") = $0 { true } else { false } })
        let after = blocks[(noticeIndex + 1)...]
        #expect(after.contains { if case .user(_, "try another way", _) = $0 { true } else { false } })
        #expect(r.session.isStopping == false)
        #expect(tool.runs == 3)
        #expect(r.notices.filter { $0 == "The model is repeating itself." }.count == 1)
    }

    @Test func steerWhosePicturesDontFitStaysPaused() async throws {
        var script: [String: Any] = ["replies": try same(4), "delayMs": 1, "canSeeImages": true]
        let tool = ScriptedTool(name: "stub_tool")
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-lgt-img-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        script["recordParamsTo"] = folder.appendingPathComponent("params.jsonl").path
        let f = try AppFixture(script: script, tools: ToolRegistry(tools: [tool]))
        do {
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            var settings = f.app.modelSettings(for: small)
            settings.contextLength = 2_048
            f.app.updateByHand(settings, for: small)
            await f.app.select(model: small)
            let session = try #require(f.app.current)
            session.permissionLevel = .fullAccess
            session.send("go")
            #expect(await waitUntil { session.pausedNoticeID != nil }, "\(session.log.blocks)")
            let big = (0..<8).map { ImageAttachment(name: "big\($0).png", file: "big\($0).png", pixelWidth: 2000, pixelHeight: 2000, byteCount: 1) }
            guard case .queued(let id) = session.submit("big", images: big) else { Issue.record("not queued"); return }
            #expect(await waitUntil { session.ui.composer.error == ChatSession.steerImagesDontFit })
            #expect(session.pausedNoticeID != nil)
            #expect(session.queue.items.map(\.id) == [id])
            #expect(session.queue.items.first?.state == .queued)
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
        } catch {
            await f.tearDown()
            throw error
        }
        await f.tearDown()
    }

    @Test func stepLimitWinsOverPause() async throws {
        let tool = ScriptedTool(name: "stub_tool")
        let r = try await rig(replies: same(4, then: []), tools: [tool], limit: 4)
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.notices.last == ToolTurn.stepCapNotice(4))
        #expect(!r.notices.contains("The model is repeating itself."))
        #expect(r.session.pausedNoticeID == nil)
    }

    // MARK: Final-review fixes

    @Test func screenshotsWithDifferentPicturesAreNeverTheSame() async throws {
        // Nothing in between, so only the picture tells the runs apart.
        let shot = ScriptedTool(name: "screenshot", answers: [""])
        shot.pictures = (1...4).map { Data("picture-\($0)".utf8) }
        let r = try await rig(replies: same(4, try callText("screenshot")), tools: [shot])
        defer { await r.finish() }
        await r.f.send("go")
        #expect(shot.runs == 4)
        #expect(r.records.allSatisfy { $0.result == "" && $0.status == .done })
        #expect(!r.notices.contains("The model is repeating itself."))
    }

    @Test func screenshotsWithTheSamePictureAreNotedThenSkipped() async throws {
        let shot = ScriptedTool(name: "screenshot", answers: [""])
        shot.pictures = [Data("same".utf8)]
        let r = try await rig(replies: same(3, callText("screenshot")), tools: [shot])
        defer { await r.finish() }
        await r.f.send("go")
        #expect(shot.runs == 2)
        try #require(r.records.count > 2)
        #expect(r.records[1].result == LoopGuard.note(step: 1) + "\n")
        #expect(r.records[2].result == LoopGuard.skipNote(steps: [1, 2]))
    }

    @Test func differentModelImageFilesAreNeverTheSame() async throws {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-lgt-mi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try (1...3).map { n -> URL in
            let url = folder.appendingPathComponent("img\(n).jpg")
            try Data("image-\(n)".utf8).write(to: url)
            return url
        }
        let shot = ScriptedTool(name: "capture", answers: [""])
        shot.modelImages = files
        let r = try await rig(replies: same(3, callText("capture")), tools: [shot])
        await r.f.send("go")
        #expect(shot.runs == 3)
        #expect(r.records.allSatisfy { $0.result == "" })
        #expect(!r.notices.contains("The model is repeating itself."))
        await r.finish()
        // The same file bytes twice are the same picture.
        let same = ScriptedTool(name: "capture", answers: [""])
        same.modelImages = [files[0]]
        try Data("image-1".utf8).write(to: files[0])
        let again = try await rig(replies: self.same(3, callText("capture")), tools: [same])
        await again.f.send("go")
        #expect(same.runs == 2)
        await again.finish()
    }

    @Test func skippedFailureIsFailedAndNotAFact() async throws {
        let tool = ScriptedTool(name: "stub_tool", answers: ["boom"])
        tool.fails = true
        let r = try await rig(replies: same(3, callText("stub_tool", ["q": "v"])), tools: [tool])
        defer { await r.finish() }
        await r.f.send("go")
        #expect(tool.runs == 2)
        try #require(r.records.count > 2)
        #expect(r.records[2].result == LoopGuard.skipNote(steps: [1, 2]))
        #expect(r.records[2].status == .failed)
        #expect(TaskFacts.facts(from: r.session.log.blocks, covering: nil).map(\.step) == [1, 2])
    }

    @Test func runTestsEditRunTestsIsNeverSkipped() async throws {
        let tests = ScriptedTool(name: "run_tests", answers: ["fail X"], readOnly: false, group: .shell)
        let edit = ScriptedTool(name: "edit", answers: ["edited"], readOnly: false, group: .files)
        var replies: [[String]] = []
        for round in 1...3 {
            try replies.append([callText("run_tests")])
            if round < 3 { try replies.append([callText("edit", ["n": round])]) }
        }
        let r = try await rig(replies: replies + [["Done."]], tools: [tests, edit])
        defer { await r.finish() }
        await r.f.send("go")
        #expect(tests.runs == 3)
        let runs = r.records.filter { $0.call.name == "run_tests" }
        #expect(runs.allSatisfy { $0.result == "fail X" })
        #expect(!r.notices.contains("The model is repeating itself."))
    }

    @Test func identicalShellFourTimesStillPauses() async throws {
        let tool = ScriptedTool(name: "run_tests", answers: ["fail X"], readOnly: false, group: .shell)
        let r = try await rig(replies: same(4, try callText("run_tests")), tools: [tool])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        #expect(tool.runs == 2)
        r.session.stop()
        #expect(await r.waitDone())
    }

    @Test func readOnlyRereadsInterleavedStillLoop() async throws {
        let reread = ScriptedTool(name: "list_directory", answers: ["a b"])
        let other = ScriptedTool(name: "other_read", answers: ["z"])
        let replies = try [[callText("list_directory")], [callText("other_read")], [callText("list_directory")],
                       [callText("other_read")], [callText("list_directory")], [callText("other_read")],
                       [callText("list_directory")], ["Done."]]
        let r = try await rig(replies: replies, tools: [reread, other])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        #expect(reread.runs == 2)
        let lists = r.records.filter { $0.call.name == "list_directory" }
        try #require(lists.count > 2)
        #expect(lists[1].result == LoopGuard.note(step: 1) + "\na b")
        #expect(lists[2].result == LoopGuard.skipNote(steps: [1, 3]))
        r.session.stop()
        #expect(await r.waitDone())
    }
}
