@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private func callText(_ name: String, _ arguments: [String: Any] = [:]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

/// With "ask first", a read that is certain to fail is answered without a question; everything else asks as before.
@MainActor
@Suite struct SkipReadsTurnTests {
    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let folder: URL
        let paramsFile: URL

        func paramsSent() -> [GenerateParams] {
            guard let text = try? String(contentsOf: paramsFile, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(GenerateParams.self, from: Data($0.utf8)) }
        }

        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }

        var records: [ToolBlockRecord] {
            session.log.blocks.compactMap { if case .tool(_, let r) = $0 { r } else { nil } }
        }
        var toolIDs: [String] {
            session.log.blocks.compactMap { if case .tool(let id, _) = $0 { id } else { nil } }
        }
        var texts: [String] {
            session.log.blocks.compactMap { if case .assistantText(_, let t, _) = $0 { t } else { nil } }
        }
    }

    private func rig(replies: [[String]], tools: [any BismuthTool] = [ReadFileTool()], level: PermissionLevel = .askFirst,
                     rules: [String: ToolRule] = [:]) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-skip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = folder.appendingPathComponent("params.jsonl")
        let f = try AppFixture(script: ["replies": replies, "delayMs": 1, "recordParamsTo": record.path], tools: ToolRegistry(tools: tools))
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var settings = await f.permissions.settings
            settings.rules = rules
            settings.scopes.readable.append(folder.path)
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            let session = try #require(f.app.current)
            session.permissionLevel = level
            return Rig(f: f, session: session, folder: folder, paramsFile: record)
        } catch {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    @Test func missingReadIsFailedWithoutAQuestionAndTheTurnGoesOn() async throws {
        let r = try await rig(replies: [[callText("read_file", ["path": "image.png"])], ["It is not there."]])
        defer { await r.finish() }
        r.f.app.current?.send("look")
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(r.records.count == 1)
        #expect(r.records.first?.status == .failed)
        #expect(r.records.first?.result == "No such file: image.png")
        #expect(r.records.first?.askReason == nil)
        #expect(r.texts == ["It is not there."])
    }

    @Test func refusedReadAndMissingFolderAreSkipped() async throws {
        let r = try await rig(replies: [[callText("read_file", ["path": "/nonexistent-skip-zz/a.txt"])],
                                            [callText("list_directory", ["path": "nope-folder"])], ["done"]],
                                  tools: [ReadFileTool(), ListDirectoryTool()])
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(r.records.map(\.status) == [.failed, .failed])
        #expect(r.records[0].result?.hasPrefix("Not allowed: /nonexistent-skip-zz/a.txt") == true)
        #expect(r.records[1].result == "No such folder: nope-folder")
        #expect(r.texts == ["done"])
    }

    @Test func presentFileStillAsks() async throws {
        let r = try await rig(replies: [[callText("read_file", ["path": "here.txt"])], ["done"]])
        defer { await r.finish() }
        let work = BismuthPaths.workDirectory(chatID: r.session.id, environment: ["BISMUTH_DATA_DIR": r.f.app.dataDirectory.path])
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try "hi".write(to: work.appendingPathComponent("here.txt"), atomically: true, encoding: .utf8)
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        r.session.deny(r.toolIDs[0])
        #expect(await waitUntil { !r.session.isGenerating })
    }

    @Test func taintedChatStillAsks() async throws {
        let web = StubTool(name: "web_search", group: .web, readOnly: true)
        let r = try await rig(replies: [[callText("web_search")], [callText("read_file", ["path": "image.png"])], ["done"]],
                              tools: [web, ReadFileTool()])
        defer { await r.finish() }
        r.f.app.current?.send("go")
        // The web search itself asks first at this level.
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        r.session.approve(r.toolIDs[0], always: false)
        #expect(await waitUntil { r.records.count == 2 && r.records[1].status == .awaitingApproval })
        r.session.deny(r.toolIDs[1])
        #expect(await waitUntil { !r.session.isGenerating })
    }

    @Test func userRuleAskStillAsks() async throws {
        let r = try await rig(replies: [[callText("read_file", ["path": "image.png"])], ["done"]], rules: ["read_file": .ask])
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        r.session.deny(r.toolIDs[0])
        #expect(await waitUntil { !r.session.isGenerating })
    }

    @Test func userRuleNeverStillDenies() async throws {
        // The user rules the second tool out while the first waits; its call for a missing folder is denied, not skipped.
        let r = try await rig(replies: [[callText("read_file", ["path": "here.txt"]), callText("list_directory", ["path": "nope-folder"])], ["done"]],
                              tools: [ReadFileTool(), ListDirectoryTool()])
        defer { await r.finish() }
        let work = BismuthPaths.workDirectory(chatID: r.session.id, environment: ["BISMUTH_DATA_DIR": r.f.app.dataDirectory.path])
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try "hi".write(to: work.appendingPathComponent("here.txt"), atomically: true, encoding: .utf8)
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        var settings = await r.f.permissions.settings
        settings.rules["list_directory"] = .never
        try await r.f.permissions.update(settings)
        await r.f.app.reloadPermissions()
        r.session.approve(r.toolIDs[0], always: false)
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(r.records.map(\.status) == [.done, .denied])
    }

    @Test func repeatedSkippedReadsStillMeetTheLoopGuard() async throws {
        let call = try callText("read_file", ["path": "image.png"])
        let r = try await rig(replies: [[call], [call], [call], ["done"]])
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { !r.session.isGenerating || r.session.pausedNoticeID != nil })
        try #require(r.records.count == 3)
        #expect(r.records.allSatisfy { $0.status == .failed })
        #expect(r.records[1].result?.hasPrefix(LoopGuard.note(step: 1)) == true)
        #expect(r.records[2].result == LoopGuard.skipNote(steps: [1, 2]))
    }

    @Test func aSkippedReadDoesNotMarkLocalDataRead() async throws {
        let web = StubTool(name: "web_search", group: .web, readOnly: true)
        let open = StubTool(name: "web_open", group: .web, readOnly: true, choosesTarget: true)
        let r = try await rig(replies: [[callText("read_file", ["path": "image.png"])], [callText("web_search")],
                                        [callText("web_open")], ["done"]],
                              tools: [ReadFileTool(), web, open])
        defer { await r.finish() }
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.count >= 2 && r.records[1].status == .awaitingApproval })
        r.session.approve(r.toolIDs[1], always: false)
        #expect(await waitUntil { r.records.count == 3 && r.records[2].status == .awaitingApproval })
        #expect(r.records[0].status == .failed)
        #expect(r.records[2].askReason == nil)
        r.session.deny(r.toolIDs[2])
        #expect(await waitUntil { !r.session.isGenerating })
    }

    private static let realName = "Screenshot 2026-11-20 at 9.53.46\u{202F}PM.png"
    private static let typedName = "Screenshot 2026-11-20 at 9.53.46 PM.png"

    private func plant(_ r: Rig, text: String = "pic text") throws {
        let work = BismuthPaths.workDirectory(chatID: r.session.id, environment: ["BISMUTH_DATA_DIR": r.f.app.dataDirectory.path])
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try text.write(to: work.appendingPathComponent(Self.realName), atomically: true, encoding: .utf8)
    }

    @Test func aNearNameStillAsksAndTheReadThenSucceedsWithTheTypedPathKept() async throws {
        let r = try await rig(replies: [[callText("read_file", ["path": Self.typedName])], ["done"]])
        defer { await r.finish() }
        try plant(r)
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        #expect(r.records.first?.call.arguments["path"] == .string(Self.typedName))
        r.session.approve(r.toolIDs[0], always: false)
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(r.records.first?.status == .done)
        #expect(r.records.first?.result == "pic text")
        // The block and the history sent on hold what the model wrote.
        #expect(r.records.first?.call.arguments["path"] == .string(Self.typedName))
        let sent = r.paramsSent()
        #expect(sent.count == 2)
        let wire = try sent.last.map { String(decoding: try JSONEncoder().encode($0.messages), as: UTF8.self) } ?? ""
        #expect(wire.contains(Self.typedName))
        #expect(!wire.contains("\\u202F") && !wire.contains("\u{202F}") && !wire.contains(NSTemporaryDirectory()))
    }

    @Test func aNearNameReadThreeTimesMeetsTheLoopGuardLikeAnExactOne() async throws {
        let call = try callText("read_file", ["path": Self.typedName])
        let r = try await rig(replies: [[call], [call], [call], ["done"]], level: .fullAccess)
        defer { await r.finish() }
        try plant(r)
        r.f.app.current?.send("go")
        #expect(await waitUntil { !r.session.isGenerating || r.session.pausedNoticeID != nil })
        try #require(r.records.count == 3)
        #expect(r.records[0].result == "pic text")
        // The second read of an unchanged file gets the repeat-read note (read bookkeeping keyed on the real file), the third is skipped.
        #expect(r.records[1].result?.hasPrefix("[Bismuth: you already read this file at step 1") == true)
        #expect(r.records[2].result == LoopGuard.skipNote(steps: [1, 2]))
    }
}
