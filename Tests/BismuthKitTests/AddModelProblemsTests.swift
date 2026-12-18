@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// What a failed add tells the user, in the picker and in Settings, and when the terminal socket opens.
@MainActor
@Suite struct AddModelProblemsTests {
    private let sentence = "No models in this folder."

    @Test func aPlaceThatGivesNothingAddsItsReasonToTheProblems() async throws {
        try await withFixture { f in
            await f.app.start()
            f.app.scanOverride = { catalog, added in
                var scan = catalog.scan(added: added)
                for location in added { scan.locations[location.id] = .problem("No models in this folder.") }
                return scan
            }
            let dir = f.root.appendingPathComponent("empty", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            await f.app.addModels([dir])
            #expect(f.app.addModelProblems == ["\u{201C}empty\u{201D}: \(sentence)"])
        }
    }

    @Test func aPlaceThatWorksAddsNothing() async throws {
        try await withFixture { f in
            await f.app.start()
            f.app.scanOverride = { catalog, added in
                var scan = catalog.scan(added: added)
                for location in added { scan.locations[location.id] = .found(models: 1, leftOut: 0) }
                return scan
            }
            let dir = f.root.appendingPathComponent("fine", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            await f.app.addModels([dir])
            #expect(f.app.addModelProblems.isEmpty)
        }
    }

    @Test func settingsDoesNotRepeatWhatAStatusLineSays() {
        let place = ModelLocation(path: "/tmp/empty", kind: .folder)
        let line = AppModel.problemLine(for: place, sentence: sentence)
        #expect(line == "\u{201C}empty\u{201D}: \(sentence)")
        let other = "\u{201C}x\u{201D} is already added."
        let shown = ModelsSettingsView.visibleProblems([line, other], locations: [place], status: [place.id: .problem(sentence)])
        #expect(shown == [other])
        // A place no longer listed, or one whose status changed, has nothing to hide behind.
        #expect(ModelsSettingsView.visibleProblems([line], locations: [], status: [:]) == [line])
        #expect(ModelsSettingsView.visibleProblems([line], locations: [place], status: [place.id: .missing]) == [line])
    }

    // MARK: The terminal socket does not wait for a slow scan

    private func socketPath(_ f: AppFixture) -> URL {
        RemoteSocketPath.url(dataDirectory: f.app.dataDirectory, temporaryDirectory: URL(fileURLWithPath: NSTemporaryDirectory()))
    }

    private func clean(_ path: URL) {
        try? FileManager.default.removeItem(at: path)
        try? FileManager.default.removeItem(atPath: path.path + ".lock")
    }

    @Test func socketOpensAfterTheDelayWhileTheFirstScanIsStillRunning() async throws {
        try await withFixture { f in
            f.app.controlServerEnabled = true
            f.app.controlServerDelay = .milliseconds(150)
            let gate = ScanGate()
            f.app.scanOverride = { catalog, added in gate.scan(added) { catalog.scan(added: $0) } }
            let path = socketPath(f)
            defer { clean(path); gate.openAll() }
            let starting = Task { await f.app.start() }
            #expect(await waitUntil(timeout: .seconds(30)) { FileManager.default.fileExists(atPath: path.path) })
            #expect(await waitUntil(timeout: .seconds(30)) { gate.startedCount >= 1 })
            let client = try TestClient(path: path)
            guard case .hello? = await client.hello() else { Issue.record("no hello"); return }
            gate.openAll()
            await starting.value
            guard case .hello? = await client.hello() else { Issue.record("no hello after the scan"); return }
        }
    }

    @Test func socketWaitsForTheScanWhenItEndsFirst() async throws {
        try await withFixture { f in
            f.app.controlServerEnabled = true
            f.app.controlServerDelay = .seconds(3600)
            let gate = ScanGate()
            f.app.scanOverride = { catalog, added in gate.scan(added) { catalog.scan(added: $0) } }
            let path = socketPath(f)
            defer { clean(path); gate.openAll() }
            let starting = Task { await f.app.start() }
            #expect(await waitUntil(timeout: .seconds(30)) { gate.startedCount >= 1 })
            try await Task.sleep(for: .milliseconds(300))
            #expect(!FileManager.default.fileExists(atPath: path.path), "not before the scan is done or the delay is over")
            gate.openAll()
            await starting.value
            #expect(FileManager.default.fileExists(atPath: path.path))
            let client = try TestClient(path: path)
            guard case .hello? = await client.hello() else { Issue.record("no hello"); return }
        }
    }
}
