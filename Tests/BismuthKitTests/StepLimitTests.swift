@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Answers at once, except call number `holdAt`, which waits until `release()`.
private final class GateTool: BismuthTool, @unchecked Sendable {
    let spec = ToolSpec(name: "list_directory", description: "stub", parameters: .object(["type": .string("object")]),
                        isReadOnly: true, group: .files, choosesTarget: false)
    let holdAt: Int
    private let lock = NSLock()
    private var count = 0
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false

    init(holdAt: Int) { self.holdAt = holdAt }

    var calls: Int { lock.withLock { count } }

    func release() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { waiting = nil }
            return waiting
        }
        waiter?.resume()
    }

    func targetURL(for call: ToolCall) async -> URL? { nil }

    func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        let hold = lock.withLock { () -> Bool in count += 1; return count == holdAt && !released }
        if hold {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if released { return true }
                    waiting = c
                    return false
                }
                if resumeNow { c.resume() }
            }
        }
        return ToolOutput(text: "ok")
    }
}

/// `{n}` becomes the generate's number (the fake engine's `numberCalls`), so no two calls are identical and the loop guard
/// never skips or pauses them.
private func callText() -> String {
    "<tool_call>\n{\"name\":\"list_directory\",\"arguments\":{\"n\":\"{n}\"}}\n</tool_call>"
}

@MainActor
@Suite struct StepLimitTests {
    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let paramsFile: URL
        let folder: URL

        var generates: Int {
            guard let text = try? String(contentsOf: paramsFile, encoding: .utf8) else { return 0 }
            return text.split(separator: "\n").count
        }

        var notices: [String] {
            session.log.blocks.compactMap { if case .notice(_, _, let t) = $0 { t } else { nil } }
        }

        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func rig(calls: Int, thenAnswer: Bool, tool: any BismuthTool, limit: Int? = nil) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-sl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = folder.appendingPathComponent("params.jsonl")
        var replies = [[String]](repeating: [callText()], count: calls)
        if thenAnswer { replies.append(["All done."]) }
        let f = try AppFixture(script: ["replies": replies, "delayMs": 1, "recordParamsTo": record.path, "numberCalls": true],
                               tools: ToolRegistry(tools: [tool]))
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var settings = await f.permissions.settings
            if let limit { settings.maxToolSteps = limit }
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            let session = try #require(f.app.current)
            session.permissionLevel = .fullAccess
            return Rig(f: f, session: session, paramsFile: record, folder: folder)
        } catch {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private let notice50 = "Stopped after 50 tool steps. Send a message to let it continue."

    @Test func defaultLimitIs50() async throws {
        let r = try await rig(calls: 60, thenAnswer: false, tool: GateTool(holdAt: 0))
        defer { await r.finish() }
        await r.f.send("loop")
        #expect(r.generates == 50)
        #expect(r.notices.last == notice50)
        #expect(ToolTurn.stepCapNotice(50) == notice50)
    }

    @Test func noLimitNeverShowsNotice() async throws {
        let r = try await rig(calls: 60, thenAnswer: true, tool: GateTool(holdAt: 0), limit: 0)
        defer { await r.finish() }
        await r.f.send("loop")
        #expect(r.generates == 61)
        #expect(!r.notices.contains { $0.hasPrefix("Stopped after") })
    }

    @Test func limitChangeAppliesNextStep() async throws {
        let gate = GateTool(holdAt: 3)
        let r = try await rig(calls: 60, thenAnswer: false, tool: gate)
        defer { await r.finish() }
        r.session.send("loop")
        #expect(await waitUntil { gate.calls == 3 })
        r.f.app.updatePermissions { $0.maxToolSteps = 5 }
        gate.release()
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(r.generates == 5)
        #expect(r.notices.last == "Stopped after 5 tool steps. Send a message to let it continue.")
    }
}
