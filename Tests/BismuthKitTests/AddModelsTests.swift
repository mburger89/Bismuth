import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Lets a test decide when each scan ends, and records how scans overlap.
final class ScanGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var running = 0
    private var open = false
    private(set) var started = 0
    private(set) var maxRunning = 0

    func scan(_ added: [ModelLocation], _ make: ([ModelLocation]) -> ModelScan) -> ModelScan {
        let passes = lock.withLock { () -> Bool in
            started += 1; running += 1; maxRunning = max(maxRunning, running)
            return open
        }
        if !passes { semaphore.wait() }
        let result = make(added)
        lock.withLock { running -= 1 }
        return result
    }

    var startedCount: Int { lock.withLock { started } }
    var peak: Int { lock.withLock { maxRunning } }
    /// Lets one waiting scan end.
    func releaseOne() { semaphore.signal() }
    /// Lets every scan, waiting or later, end at once.
    func openAll() {
        lock.withLock { open = true }
        for _ in 0..<20 { semaphore.signal() }
    }
}

@MainActor
@Suite struct AddModelsTests {
    private func folder(_ f: AppFixture, _ name: String) throws -> URL {
        let url = f.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private var locationsFile: (AppFixture) -> URL { { $0.root.appendingPathComponent("data/model-locations.json") } }

    /// A scan that lists one entry per added place, copied from `template`.
    private func fakeScan(_ template: ModelEntry) -> @Sendable (ModelLocation) -> ModelEntry {
        { location in
            var entry = template
            entry.id = "folder:\(location.path)"
            entry.displayName = URL(fileURLWithPath: location.path).lastPathComponent
            entry.source = .folder
            return entry
        }
    }

    @Test func addingFolderSavesAndSurvivesRelaunch() async throws {
        try await withFixture { f in
            await f.app.start()
            let dir = try folder(f, "mine")
            await f.app.addModels([dir])
            #expect(f.app.addedLocations == [ModelLocation(path: dir.path, kind: .folder)])
            // The folder is empty: the add works, and the scan says why nothing is listed.
            #expect(f.app.addModelProblems == ["\u{201C}mine\u{201D}: No models in this folder."])
            #expect(FileManager.default.fileExists(atPath: locationsFile(f).path))
            #expect(f.app.scannedFolderLabels.contains(dir.path))
            #expect(!f.app.builtInFolderLabels.contains(dir.path))
            let again = f.relaunch()
            await again.loadLocationsIfNeeded()
            #expect(again.addedLocations == f.app.addedLocations)
        }
    }

    @Test func problemsAreReportedAndReplaced() async throws {
        try await withFixture { f in
            await f.app.start()
            let dir = try folder(f, "mine")
            let projector = f.root.appendingPathComponent("mmproj-F16.gguf")
            try Data("x".utf8).write(to: projector)
            await f.app.addModels([projector, dir, dir])
            #expect(f.app.addedLocations.count == 1)
            #expect(f.app.addModelProblems.count == 3)
            #expect(f.app.addModelProblems[0].hasPrefix("\u{201C}mmproj-F16.gguf\u{201D} only adds image support"))
            #expect(f.app.addModelProblems[1] == "\u{201C}mine\u{201D} is already added.")
            #expect(f.app.addModelProblems[2] == "\u{201C}mine\u{201D}: No models in this folder.")
            let other = try folder(f, "other")
            await f.app.addModels([other])
            #expect(f.app.addModelProblems == ["\u{201C}other\u{201D}: No models in this folder."])
            #expect(f.app.addedLocations.map(\.path) == [dir.path, other.path])
        }
    }

    @Test func removingForgetsAndSaves() async throws {
        try await withFixture { f in
            await f.app.start()
            let a = try folder(f, "a"), b = try folder(f, "b")
            await f.app.addModels([a, b])
            f.app.locationStatus[ModelLocation(path: a.path, kind: .folder).id] = .missing
            await f.app.removeModelLocation(ModelLocation(path: a.path, kind: .folder))
            #expect(f.app.addedLocations.map(\.path) == [b.path])
            #expect(f.app.locationStatus[a.path] == nil)
            let again = f.relaunch()
            await again.loadLocationsIfNeeded()
            #expect(again.addedLocations.map(\.path) == [b.path])
            // Files are never touched.
            #expect(FileManager.default.fileExists(atPath: a.path))
        }
    }

    @Test func saveFailureAddsNothing() async throws {
        try await withFixture { f in
            // A folder where the file should be: unreadable and unmovable as a file, so writes are blocked.
            try FileManager.default.createDirectory(at: locationsFile(f), withIntermediateDirectories: true)
            await f.app.start()
            let dir = try folder(f, "mine")
            await f.app.addModels([dir])
            #expect(f.app.addedLocations.isEmpty)
            #expect(f.app.addModelProblems.count == 1)
            #expect(f.app.addModelProblems[0].hasPrefix("Couldn\u{2019}t save the list of added models: "))
        }
    }

    @Test func damagedFileAtLaunchIsSetAsideAndAppStarts() async throws {
        try await withFixture { f in
            let data = f.root.appendingPathComponent("data", isDirectory: true)
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            try Data("{ damaged".utf8).write(to: locationsFile(f))
            await f.app.start()
            #expect(f.app.addedLocations.isEmpty)
            #expect(!f.app.models.isEmpty)
            let aside = try FileManager.default.contentsOfDirectory(atPath: data.path).filter { $0.hasPrefix("model-locations.json.corrupt-") }
            #expect(aside.count == 1)
            #expect(try String(contentsOf: data.appendingPathComponent(aside[0]), encoding: .utf8) == "{ damaged")
            await f.app.addModels([try folder(f, "mine")])
            #expect(f.app.addedLocations.count == 1)
        }
    }

    @Test func locationsLoadBeforeTheFirstScan() async throws {
        try await withFixture { f in
            let dir = try folder(f, "saved")
            try await ModelLocationStore(file: locationsFile(f)).save([ModelLocation(path: dir.path, kind: .folder)])
            let seen = ScanGate()
            let box = LockedBox<[ModelLocation]>([])
            f.app.scanOverride = { _, added in
                box.set(added)
                return seen.scan(added) { _ in ScanGate.empty }
            }
            seen.openAll()
            await f.app.start()
            #expect(box.get() == [ModelLocation(path: dir.path, kind: .folder)])
        }
    }

    @Test func scansNeverOverlapAndWaitingCallsShareOne() async throws {
        try await withFixture { f in
            await f.app.start()
            let gate = ScanGate()
            f.app.scanOverride = { catalog, added in gate.scan(added) { catalog.scan(added: $0) } }
            let a = Task { await f.app.refreshModels() }
            #expect(await waitUntil { gate.startedCount == 1 })
            let b = Task { await f.app.refreshModels() }
            let c = Task { await f.app.refreshModels() }
            try await Task.sleep(for: .milliseconds(100))
            #expect(gate.startedCount == 1)          // B and C wait; no second scan yet
            gate.releaseOne()
            await a.value
            #expect(await waitUntil { gate.startedCount == 2 })
            try await Task.sleep(for: .milliseconds(100))
            #expect(gate.startedCount == 2)          // one scan for B and C together
            gate.releaseOne()
            await b.value
            await c.value
            #expect(gate.startedCount == 2)
            #expect(gate.peak == 1)
        }
    }

    @Test func newestListWinsAndAnAddedModelNeverVanishes() async throws {
        try await withFixture { f in
            await f.app.start()
            let template = try f.model(AppFixture.small)
            let make = fakeScan(template)
            let gate = ScanGate()
            f.app.scanOverride = { catalog, added in
                gate.scan(added) { added in
                    var scan = catalog.scan(added: added)
                    for location in added {
                        scan.entries.append(make(location))
                        scan.locations[location.id] = .found(models: 1, leftOut: 0)
                    }
                    return scan
                }
            }
            let dir = try folder(f, "mine")
            let refresh = Task { await f.app.refreshModels() }          // scans the old list, and waits
            #expect(await waitUntil { gate.startedCount == 1 })
            let add = Task { await f.app.addModels([dir]) }
            #expect(await waitUntil { f.app.addedLocations.count == 1 })
            gate.openAll()
            await refresh.value
            await add.value
            let id = "folder:\(dir.path)"
            #expect(f.app.models.contains { $0.id == id })
            #expect(f.app.locationStatus[dir.path] == .found(models: 1, leftOut: 0))
        }
    }

    @Test func removingTheSelectedModelsPlaceKeepsTheSelectionAndTheReply() async throws {
        let script: [String: Any] = ["tokens": Array(repeating: "x", count: 40), "delayMs": 50]
        try await withFixture(script: script) { f in
            await f.app.start()
            let template = try f.model(AppFixture.small)
            let make = fakeScan(template)
            f.app.scanOverride = { catalog, added in
                var scan = catalog.scan(added: added)
                for location in added { scan.entries.append(make(location)) }
                return scan
            }
            let dir = try folder(f, "mine")
            await f.app.addModels([dir])
            let entry = try #require(f.app.models.first { $0.id == "folder:\(dir.path)" })
            await f.app.select(model: entry)
            #expect(f.app.selectedModelID == entry.id)
            f.app.newChat()
            f.app.current?.send("hello")
            #expect(await waitUntil { f.app.current?.isGenerating == true })
            await f.app.removeModelLocation(ModelLocation(path: dir.path, kind: .folder))
            #expect(f.app.selectedModelID == entry.id)
            #expect(f.app.currentModel == nil)
            #expect(f.app.current?.isGenerating == true)
            #expect(await waitUntil { f.app.current?.isGenerating == false })
            let texts = f.app.current?.log.blocks.compactMap { block -> String? in if case .assistantText(_, let t, _) = block { t } else { nil } } ?? []
            #expect(texts == [String(repeating: "x", count: 40)])
            let errors = f.app.current?.log.blocks.compactMap { block -> String? in if case .notice(_, .error, let t) = block { t } else { nil } } ?? []
            #expect(errors.isEmpty)
        }
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ new: T) { lock.withLock { value = new } }
}

extension ScanGate {
    static var empty: ModelScan { ModelScan() }
}
