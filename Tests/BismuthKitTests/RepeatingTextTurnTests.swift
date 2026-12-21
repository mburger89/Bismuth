@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private final class CountingTool: BismuthTool, @unchecked Sendable {
    let spec = ToolSpec(name: "stub_tool", description: "stub", parameters: .object(["type": .string("object")]),
                        isReadOnly: true, group: .files, choosesTarget: false)
    private let lock = NSLock()
    private var count = 0
    var runs: Int { lock.withLock { count } }
    func targetURL(for call: ToolCall) async -> URL? { nil }
    func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        lock.withLock { count += 1 }
        return ToolOutput(text: "ok")
    }
}

@MainActor
@Suite struct RepeatingTextTurnTests {
    private static let s = "I will check the file again to be sure. "
    private static let notice = "The model is repeating itself."

    /// The text as streamed tokens of 4 scalars.
    private static func tokens(_ text: String) -> [String] {
        let scalars = Array(text.unicodeScalars)
        return stride(from: 0, to: scalars.count, by: 4).map { start in
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars[start..<min(start + 4, scalars.count)])
            return String(view)
        }
    }

    private static func many(_ count: Int) -> String { String(repeating: s, count: count) }

    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let paramsFile: URL
        let folder: URL
        var notices: [String] {
            session.log.blocks.compactMap { if case .notice(_, _, let t) = $0 { t } else { nil } }
        }
        var records: [ToolBlockRecord] {
            session.log.blocks.compactMap { if case .tool(_, let r) = $0 { r } else { nil } }
        }
        var texts: [String] {
            session.log.blocks.compactMap { if case .assistantText(_, let t, _) = $0 { t } else { nil } }
        }
        var generates: Int {
            guard let text = try? String(contentsOf: paramsFile, encoding: .utf8) else { return 0 }
            return text.split(separator: "\n").count
        }
        func waitPaused(notices count: Int = 1) async -> Bool {
            await waitUntil { self.notices.filter { $0 == RepeatingTextTurnTests.notice }.count == count && self.session.pausedNoticeID != nil }
        }
        func waitDone() async -> Bool { await waitUntil { !self.session.isGenerating } }
        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func rig(replies: [[String]], tool: CountingTool? = nil, limit: Int? = nil) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-rtt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = folder.appendingPathComponent("params.jsonl")
        let f = try AppFixture(script: ["replies": replies, "delayMs": 1, "recordParamsTo": record.path],
                               tools: ToolRegistry(tools: tool.map { [$0] } ?? []))
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            if let limit {
                var settings = await f.permissions.settings
                settings.maxToolSteps = limit
                try await f.permissions.update(settings)
                await f.app.reloadPermissions()
            }
            let session = try #require(f.app.current)
            session.permissionLevel = .fullAccess
            return Rig(f: f, session: session, paramsFile: record, folder: folder)
        } catch {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    @Test func repeatingReplyIsCutAndPauses() async throws {
        let r = try await rig(replies: [Self.tokens("Intro. " + Self.many(60))])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        // The cut falls at the firing scalar; two copies of the stretch stay, the second one maybe a little short.
        let kept = try #require(r.texts.first)
        #expect(r.texts.count == 1)
        #expect(kept.hasPrefix("Intro. " + Self.s + "I will check the file again"))
        #expect(kept.count <= "Intro. ".count + 2 * Self.s.count)
        #expect(r.notices.last == Self.notice)
        #expect(!r.notices.contains("Stopped."))
        #expect(r.generates == 1)
        #expect(r.session.isGenerating)
        r.session.stop()
        #expect(await r.waitDone())
    }

    @Test func stepLimitWinsOverATextPause() async throws {
        let r = try await rig(replies: [Self.tokens(Self.many(60))], limit: 1)
        defer { await r.finish() }
        await r.f.send("go")
        #expect(r.notices.last == ToolTurn.stepCapNotice(1))
        #expect(!r.notices.contains(Self.notice))
        #expect(r.session.pausedNoticeID == nil)
        #expect(!r.session.isGenerating)
    }

    @Test func continueIsPrimed() async throws {
        // The kept tail (2 copies) counts: 49 fresh copies stay under 2000 scalars alone, and pause with the prime.
        let r = try await rig(replies: [Self.tokens(Self.many(60)), Self.tokens(Self.many(49)), ["Done."]])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        r.session.continueReply()
        #expect(await r.waitPaused(notices: 2))
        #expect(r.generates == 2)
        r.session.continueReply()
        #expect(await r.waitDone())
        #expect(r.notices.filter { $0 == Self.notice }.count == 2)
        #expect(r.texts.last == "Done.")
    }

    @Test func unprimedCopiesBelowTheThresholdDoNotPause() async throws {
        let r = try await rig(replies: [Self.tokens(Self.many(49)), ["Done."]])
        defer { await r.finish() }
        await r.f.send("go")
        #expect(!r.notices.contains(Self.notice))
    }

    @Test func steerStartsTheTextFresh() async throws {
        let r = try await rig(replies: [Self.tokens(Self.many(60)), Self.tokens(Self.many(49)) + ["Done."]])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        guard case .queued = r.session.submit("try another way", images: []) else { Issue.record("not queued"); return }
        #expect(await r.waitDone())
        #expect(r.notices.filter { $0 == Self.notice }.count == 1)
        #expect(r.texts.last?.hasSuffix("Done.") == true)
        #expect(r.generates == 2)
    }

    @Test func callsInACutGenerateNeverRun() async throws {
        let tool = CountingTool()
        let call = "<tool_call>\n{\"name\":\"stub_tool\",\"arguments\":{}}\n</tool_call>"
        let r = try await rig(replies: [Self.tokens(call + Self.many(60))], tool: tool)
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        #expect(tool.runs == 0)
        #expect(r.records.count == 1)
        #expect(r.records.first?.status == .notRun)
        r.session.stop()
        #expect(await r.waitDone())
    }

    @Test func longTableReplyIsNotCut() async throws {
        var table = "| Feature | Support | Notes | Time | State | Extra |\n"
        table += String(repeating: "|----------------------|", count: 6) + "\n"
        for i in 0..<60 { table += "| row \(i) | macOS 15 and later | yes | 12 ms | ok | — |\n" }
        let r = try await rig(replies: [Self.tokens(table)])
        defer { await r.finish() }
        await r.f.send("go")
        #expect(!r.notices.contains(Self.notice))
        #expect(r.session.pausedNoticeID == nil)
        #expect(r.texts.count == 1)
    }

    @Test func repeatInThinkingPauses() async throws {
        let r = try await rig(replies: [["<think>"] + Self.tokens(Self.many(60))])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        let thinking = r.session.log.blocks.compactMap { if case .thinking(_, let t) = $0 { t } else { nil } }
        #expect(thinking == [Self.s + Self.s])
        r.session.stop()
        #expect(await r.waitDone())
    }

    @Test func stopWhilePausedEndsWithStopped() async throws {
        let r = try await rig(replies: [Self.tokens(Self.many(60))])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        r.session.stop()
        #expect(await r.waitDone())
        #expect(r.notices.last == "Stopped.")
        #expect(r.session.pausedNoticeID == nil)
    }

    @Test func continueDuringTheGapAfterAStubbornSteerIsNotLost() async throws {
        // A steer whose pictures don't fit keeps the reply paused; the next wait must take a Continue that came before it armed.
        let r = try await rig(replies: [Self.tokens(Self.many(60)), ["Done."]])
        defer { await r.finish() }
        r.session.send("go")
        #expect(await r.waitPaused())
        // Resume with a steer and, in the same main-actor turn, answer Continue: the second lands between the two waits.
        r.session.resumeLoopPause(.steered)
        r.session.continueReply()
        #expect(await r.waitDone())
        #expect(r.texts.last == "Done.")
    }
}
