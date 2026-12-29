@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Removing the place of the model a run uses must not end the run (the spec: a running reply is not stopped).
@MainActor
@Suite struct RemovePlaceDuringRunTests {
    private func callText(_ name: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": [String: Any]()])
        return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
    }

    @MainActor private struct Rig {
        let f: AppFixture
        let dir: URL
        let entry: ModelEntry
        let session: ChatSession
        let stub: StubTool

        var location: ModelLocation { ModelLocation(path: dir.path, kind: .folder) }
        var texts: [String] { session.log.blocks.compactMap { if case .assistantText(_, let t, _) = $0 { t } else { nil } } }
        var errors: [String] { session.log.blocks.compactMap { if case .notice(_, .error, let t) = $0 { t } else { nil } } }
    }

    /// A fixture whose chosen model comes from an added folder, with a chat open at "ask first".
    private func rig(_ f: AppFixture) async throws -> Rig {
        await f.app.start()
        let template = try f.model(AppFixture.small)
        f.app.scanOverride = { catalog, added in
            var scan = catalog.scan(added: added)
            for location in added {
                var entry = template
                entry.id = "folder:\(location.path)"
                entry.displayName = "Mine"
                entry.source = .folder
                scan.entries.append(entry)
            }
            return scan
        }
        let dir = f.root.appendingPathComponent("mine", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        await f.app.addModels([dir])
        let entry = try #require(f.app.models.first { $0.id == "folder:\(dir.path)" })
        await f.app.select(model: entry)
        f.app.newChat()
        let session = try #require(f.app.current)
        session.permissionLevel = .askFirst
        return Rig(f: f, dir: dir, entry: entry, session: session, stub: StubTool(name: "read_file", group: .files, readOnly: true))
    }

    private func fixture(_ replies: [[String]], stub: StubTool) throws -> AppFixture {
        try AppFixture(script: ["replies": replies, "delayMs": 1, "summaryTokens": ["A short summary."]],
                       tools: ToolRegistry(tools: [stub]))
    }

    @Test func aToolReplyFinishesWhenThePlaceGoesWhileTheToolWaits() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let f = try fixture([[callText("read_file")], ["The final text."]], stub: stub)
        do {
            let r = try await rig(f)
            r.session.send("go")
            #expect(await waitUntil { r.session.log.blocks.contains { if case .tool(_, let t) = $0 { t.status == .awaitingApproval } else { false } } })
            await f.app.removeModelLocation(r.location)
            #expect(f.app.currentModel == nil)
            let id = try #require(r.session.log.blocks.compactMap { if case .tool(let id, _) = $0 { id } else { nil } }.first)
            r.session.approve(id, always: false)
            #expect(await waitUntil { !r.session.isGenerating })
            #expect(r.texts == ["The final text."])
            #expect(r.errors.isEmpty)
            #expect(r.session.runModel == nil, "the kept entry is cleared when the run ends")
        } catch { await f.tearDown(); throw error }
        await f.tearDown()
    }

    @Test func aReplyWaitingForItsTurnFinishesWhenThePlaceGoes() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let f = try fixture([["Waited and answered."]], stub: stub)
        do {
            let r = try await rig(f)
            let holder = EngineTurnLine.Holder(id: UUID(), label: "api", isChat: false)
            #expect(await f.app.turnLine.take(holder))
            r.session.send("go")
            await f.app.removeModelLocation(r.location)
            f.app.turnLine.release(holder.id)
            #expect(await waitUntil { !r.session.isGenerating })
            #expect(r.texts == ["Waited and answered."])
            #expect(r.errors.isEmpty)
        } catch { await f.tearDown(); throw error }
        await f.tearDown()
    }

    @Test func aQueuedCompactionRunsWhenThePlaceGoes() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let f = try fixture([["First."], ["Second."]], stub: stub)
        do {
            let r = try await rig(f)
            await f.send("one")
            await f.send("two")
            let holder = EngineTurnLine.Holder(id: UUID(), label: "api", isChat: false)
            #expect(await f.app.turnLine.take(holder))
            #expect(r.session.compact(hint: nil) == nil)   // starts its own run, which waits for the engine
            await f.app.removeModelLocation(r.location)
            f.app.turnLine.release(holder.id)
            #expect(await waitUntil { !r.session.isGenerating })
            #expect(r.errors.isEmpty)
            #expect(r.session.log.blocks.contains { if case .compaction = $0 { true } else { false } })
        } catch { await f.tearDown(); throw error }
        await f.tearDown()
    }
}
