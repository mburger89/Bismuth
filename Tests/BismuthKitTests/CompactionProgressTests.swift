@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

private func callText(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

private let read = "Reading the notes.\n" + callText("read_file", ["path": "notes.txt"])
private let fixture = String(String(repeating: "abcdefghi ", count: 600).prefix(6_000))

/// Records every change of a session's `compactionProgress`, as the observation sees it.
@MainActor private final class ProgressWatch {
    let session: ChatSession
    private(set) var values: [Double?] = []
    private(set) var fires = 0

    init(_ session: ChatSession) {
        self.session = session
        arm()
    }

    private func arm() {
        withObservationTracking { _ = session.compactionProgress } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.fires += 1
                let now = self.session.compactionProgress
                if self.values.last != .some(now) { self.values.append(now) }
                self.arm()
            }
        }
    }
}

@MainActor
@Suite struct CompactionProgressTests {
    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let folder: URL

        /// How many generates the engine has been asked for (chat replies and summary chunks).
        var generates: Int {
            guard let text = try? String(contentsOf: folder.appendingPathComponent("params.jsonl"), encoding: .utf8) else { return 0 }
            return text.split(separator: "\n").count
        }

        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func rig(replies: [[String]], summary: [String], delayMs: Int = 1, contextLength: Int = 4_096) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-cprog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script: [String: Any] = ["replies": replies, "delayMs": delayMs, "summaryTokens": summary,
                                     "recordParamsTo": folder.appendingPathComponent("params.jsonl").path]
        let tool = StubTool(name: "read_file", group: .files, readOnly: true, answer: String(fixture.prefix(3_800)))
        let f = try AppFixture(script: script, tools: ToolRegistry(tools: [tool]))
        let session: ChatSession
        do {
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            var model = f.app.modelSettings(for: small)
            model.contextLength = contextLength
            f.app.updateByHand(model, for: small)
            await f.app.select(model: small)
            var settings = await f.permissions.settings
            settings.rules = ["read_file": .always]
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            session = try #require(f.app.current)
            session.permissionLevel = .trusted
        } catch {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return Rig(f: f, session: session, folder: folder)
    }

    /// Each read carries its own number, so no two calls are identical (the loop guard would skip and pause a repeated one).
    private func reads(_ count: Int) -> [[String]] {
        (1...).prefix(count).map { ["Reading the notes.\n" + callText("read_file", ["path": "notes.txt", "n": $0])] } + [["All done."]]
    }

    @Test func progressRisesAcrossChunks() async throws {
        // Long turns make a transcript of more than one chunk; the summary is slow enough to be seen.
        // Each sentence carries its number: a repeated one would be cut as the model repeating itself.
        func longText(_ reply: Int) -> String { (1...180).map { "A long answer about notes \(reply).\($0). " }.joined() }
        let r = try await rig(replies: [[longText(1)], [longText(2)], [longText(3)]], summary: Array(repeating: "word ", count: 60), delayMs: 8)
        defer { await r.finish() }
        let session = r.session
        for text in ["one", "two", "three"] {
            session.send(text)
            #expect(await waitUntil(timeout: .seconds(30)) { !session.isGenerating })
        }
        let watch = ProgressWatch(session)
        #expect(session.compact(hint: nil) == nil)
        var started = false
        let done = await waitUntil(timeout: .seconds(60)) {
            if session.compactionProgress != nil { started = true }
            return started && !session.isCompacting
        }
        #expect(done)
        _ = await waitUntil { !session.isGenerating }
        // The watch records on its own main-actor hop after a change: let it catch up with the last one before reading it.
        #expect(await waitUntil { watch.values.last == .some(nil) })
        // Three chat replies came first; every generate after them wrote one chunk of the summary.
        #expect(r.generates - 3 >= 2)
        // The watch gets a value from every main-actor turn that changed the progress (not one per piece), so these
        // checks do not depend on how often the test polls.
        let seen = watch.values.compactMap { $0 }
        #expect(seen.sorted() == seen)
        #expect(seen.contains { $0 > 0 && $0 < 0.5 })
        #expect(seen.contains { $0 >= 0.5 })
        #expect(session.compactionProgress == nil)
    }

    @Test func progressNilAfterStoppedCompaction() async throws {
        let r = try await rig(replies: reads(4), summary: Array(repeating: "word ", count: 80), delayMs: 25)
        defer { await r.finish() }
        let session = r.session
        session.send("go")
        #expect(await waitUntil(timeout: .seconds(20)) { session.isCompacting })
        #expect(session.compactionProgress != nil)
        session.stop()
        _ = await waitUntil { !session.isGenerating }
        #expect(session.compactionProgress == nil)
        #expect(!session.isCompacting)
    }

    @Test func progressChangesAreCoarse() async throws {
        let r = try await rig(replies: reads(4), summary: Array(repeating: "w ", count: 400), delayMs: 1)
        defer { await r.finish() }
        let session = r.session
        let watch = ProgressWatch(session)
        session.send("go")
        #expect(await waitUntil(timeout: .seconds(60)) { !session.isGenerating && watch.fires > 0 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(watch.fires <= 103)
        #expect(Set(watch.values.compactMap { $0 }).count <= 101)
        #expect(watch.values.last == .some(nil))
    }

    @Test func barShownWhileCompacting() async throws {
        let host = CommandStubHost()
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        func present(_ id: String) -> Bool { (try? window.element(identifier: id)) != nil }
        #expect(!present("compacting-bar"))
        host.isCompacting = true
        host.compactionProgress = 0.25
        try await window.runUntil { present("compacting-bar") }
        #expect(present("compacting"))
        #expect((try? window.element(label: "Compacting\u{2026}")) == nil)
        host.isCompacting = false
        try await window.runUntil { !present("compacting-bar") }
    }

    @Test func flagsQuantizeToFivePercent() {
        #expect(ControlServer.quantized(0.37) == 0.35)
        #expect(ControlServer.quantized(0.05) == 0.05)
        #expect(ControlServer.quantized(0.049) == 0)
        #expect(ControlServer.quantized(1) == 1)
        #expect(ControlServer.quantized(0.99) == 0.95)
    }
}
