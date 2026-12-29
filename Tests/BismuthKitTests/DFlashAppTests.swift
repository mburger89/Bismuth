import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// DFlash 2 in the app: when a load asks for it, the drafter's download and delete, and the rows in the model's settings.
@MainActor
@Suite(.serialized) struct DFlashAppTests {
    private static let name = "Qwen3.8 27B Test"
    private static let second = "Qwen3.8 27B Other"
    private static let roomy = MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)
    private static let couldNotStart = "Couldn\u{2019}t start DFlash 2."
    private static let noMemory = "Not enough memory at this context length."

    private func writeModel(_ f: AppFixture, name: String, file: String) throws {
        try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent(file), name: name, architecture: "qwen35",
                             extra: [("qwen35.block_count", .u32(65)), ("qwen35.embedding_length", .u32(5120))])
    }

    /// The fixture with two models the drafter fits, both at an 8K context.
    private func with(script: [String: Any] = ["tokens": ["x"], "delayMs": 1], budget: MemoryBudget = DFlashAppTests.roomy,
                      _ body: (AppFixture, ModelEntry, ModelEntry) async throws -> Void) async throws {
        try await withFixture(script: script, budget: budget, withModels: false) { f in
            try writeModel(f, name: Self.name, file: "a.gguf")
            try writeModel(f, name: Self.second, file: "b.gguf")
            await f.app.refreshModels()
            let first = try f.model(Self.name), other = try f.model(Self.second)
            for model in [first, other] { f.app.setByHand(model) { $0.contextLength = 8192 } }
            try await body(f, first, other)
        }
    }

    private func drafter(_ app: AppModel) -> URL { app.draftersDirectory.appendingPathComponent(KnownDrafter.qwen38_27B.fileName) }

    /// A sparse file of the drafter's size (or `bytes`): the size without the disk.
    nonisolated private static func writeSparse(_ url: URL, bytes: Int = KnownDrafter.qwen38_27B.bytes) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
    }

    private func installDrafter(_ f: AppFixture) async throws {
        try Self.writeSparse(drafter(f.app))
        await f.app.refreshModels()
    }

    private func switchOn(_ f: AppFixture, _ model: ModelEntry) { f.app.setByHand(model) { $0.dflash = true } }

    // MARK: - What a load asks for

    @Test func asksForTheDrafterOnlyWithBothSwitchesAndTheWholeFile() async throws {
        try await with { f, model, _ in
            var mtp = model
            mtp.mtp = .builtIn
            let off = await f.app.loadParams(for: mtp)
            #expect(off.dflash == nil && off.mtp != nil)
            switchOn(f, mtp)
            #expect(await f.app.loadParams(for: mtp).dflash == nil, "no file")
            try Self.writeSparse(drafter(f.app), bytes: 1000)
            #expect(await f.app.loadParams(for: mtp).dflash == nil, "cut short")
            try Self.writeSparse(drafter(f.app))
            let on = await f.app.loadParams(for: mtp)
            #expect(on.dflash == DFlashParams(path: drafter(f.app).path))
            var stripped = on
            stripped.dflash = nil
            #expect(stripped == off, "MTP is sent too, worked out as before")
            f.app.setByHand(mtp) { $0.mtp = false }
            #expect(await f.app.loadParams(for: mtp).dflash == nil)
            #expect(f.app.modelSettings(for: mtp).dflash, "it keeps its value")
        }
    }

    @Test func neverForAModelItDoesNotFit() async throws {
        try await withFixture(budget: Self.roomy) { f in
            await f.app.refreshModels()
            let model = try f.model(AppFixture.small)
            try await installDrafter(f)
            switchOn(f, model)
            #expect(await f.app.loadParams(for: model).dflash == nil)
        }
    }

    @Test func theEstimateWithItAndTheProjectorMustFit() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("dflash-projector-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let projector = temp.appendingPathComponent("mmproj.gguf")
        try Self.writeSparse(projector, bytes: 900 << 20)
        var limit = Self.roomy
        try await with { f, found, _ in
            let app = AppModel(engine: f.engine, catalog: f.catalog, chats: f.chats, settings: f.settings, budget: limit,
                               budgetProvider: { limit }, permissions: f.permissions,
                               dataDirectory: f.scratchData(), secrets: f.secrets)
            app.controlServerEnabled = false
            try Self.writeSparse(drafter(app))
            await app.refreshModels()
            var model = found
            model.projectorURL = projector
            app.setByHand(model) { $0.contextLength = 8192; $0.dflash = true }
            let info = try #require(model.info)
            // The estimate counts the projector already.
            let needed = try #require(app.estimate(for: model)).totalBytes
                + FitEstimator.dflashBytes(info, fileBytes: UInt64(KnownDrafter.qwen38_27B.bytes), contextLength: 8192)
            for (gpu, expected) in [(needed, true), (needed - 1, false)] {
                limit.gpuWorkingSetBytes = gpu
                app.recheckBudget()
                #expect((await app.loadParams(for: model).dflash != nil) == expected)
                #expect(app.dflashStatus(for: model) == (expected ? nil : Self.noMemory))
            }
            var withMTP = model
            withMTP.mtp = .builtIn
            #expect(app.dflashStatus(for: withMTP) == Self.noMemory + " Using MTP.")
            app.setByHand(model) { $0.mtp = false }
            #expect(app.dflashStatus(for: withMTP) == nil, "the switch is greyed out then")
            await app.shutdown()
        }
    }

    @Test(arguments: [true, false]) func aMovingMemoryLimitAloneDoesNotReload(startsRoomy: Bool) async throws {
        var limit = Self.roomy
        try await with(script: ["tokens": Array(repeating: "x", count: 500), "delayMs": 20]) { f, _, _ in
            let app = AppModel(engine: f.engine, catalog: f.catalog, chats: f.chats, settings: f.settings, budget: limit,
                               budgetProvider: { limit }, permissions: f.permissions,
                               dataDirectory: f.scratchData(), secrets: f.secrets)
            app.controlServerEnabled = false
            app.servePortOverride = 0
            app.sleepGuard = SleepGuard(backend: FakeSleepBackend())
            app.isLowPowerMode = { false }
            app.thermalState = { .nominal }
            try Self.writeSparse(drafter(app))
            await app.refreshModels()
            let model = try #require(app.models.first { $0.displayName == Self.name })
            app.setByHand(model) { $0.contextLength = 8192; $0.dflash = true }
            let tight = try #require(app.estimate(for: model)).totalBytes
            limit.gpuWorkingSetBytes = startsRoomy ? Self.roomy.gpuWorkingSetBytes : tight
            app.recheckBudget()
            await app.select(model: model)
            #expect((app.loadedParams?.dflash != nil) == startsRoomy)
            limit.gpuWorkingSetBytes = startsRoomy ? tight : Self.roomy.gpuWorkingSetBytes
            app.recheckBudget()
            let session = try #require(app.current)
            session.send("hi")
            #expect(await waitUntil { session.isGenerating })
            #expect(await app.isLoadedWithCurrentSettings(model))
            await app.select(model: model)
            #expect(app.loadHistory.count == 1, "no reload")
            #expect(session.isGenerating, "the reply goes on")
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            await app.shutdown()
        }
    }

    @Test func turningTheSwitchReloadsWhenTheModelIsChosenAgain() async throws {
        try await with { f, model, _ in
            try await installDrafter(f)
            await f.app.select(model: model)
            #expect(f.app.loadedParams != nil && f.app.loadedParams?.dflash == nil)
            switchOn(f, model)
            await f.app.select(model: model)
            #expect(f.app.loadHistory.count == 2)
            #expect(f.app.loadedParams?.dflash != nil)
            await f.app.select(model: model)
            #expect(f.app.loadHistory.count == 2)
        }
    }

    /// The switch is on already, and the file arrives: choosing the model again picks it up.
    @Test func theFileArrivingReloadsWhenTheModelIsChosenAgain() async throws {
        try await with { f, model, _ in
            switchOn(f, model)
            await f.app.select(model: model)
            #expect(f.app.loadedParams != nil && f.app.loadedParams?.dflash == nil)
            try await installDrafter(f)
            await f.app.select(model: model)
            #expect(f.app.loadHistory.count == 2)
            #expect(f.app.loadedParams?.dflash != nil)
        }
    }

    // MARK: - The rows

    private func panel(_ f: AppFixture, _ model: ModelEntry) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(500), height: Pixels(1100))) {
            VStack { ModelSettingsView(app: f.app, model: f.app.models.first { $0.id == model.id } ?? model, onClose: {}) }
        }
        window.tick()
        window.tick()
        return window
    }

    private func has(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    private func text(_ window: TestWindow, _ id: String) -> String {
        let element = try? window.element(identifier: id)
        return element?.value ?? element?.label ?? "<missing>"
    }

    @Test func theRowsWordsAndWhereTheyStand() async throws {
        try await with { f, model, _ in
            var mtp = model
            mtp.mtp = .builtIn
            let window = try TestWindow(size: Size(width: Pixels(500), height: Pixels(1100))) {
                VStack { ModelSettingsView(app: f.app, model: mtp, onClose: {}) }
            }
            window.tick()
            window.tick()
            let above = try window.element(identifier: "mtp-toggle")
            let title = try window.element(label: "Even faster in English and code (DFlash 2)")
            _ = try window.element(label: "Slower in some languages, such as German, Japanese and Chinese. Uses about 2 GB more memory.")
            let get = try window.element(identifier: "get-dflash")
            #expect(get.label == "Get it (1.1 GB)")
            #expect(title.frame.minY.value >= above.frame.maxY.value)
            #expect(get.frame.minY.value >= title.frame.maxY.value)
            #expect(!has(window, "dflash-toggle") && !has(window, "delete-dflash") && !has(window, "dflash-status"))
        }
    }

    @Test func noRowsForAModelItDoesNotFit() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let window = try panel(f, try f.model(AppFixture.small))
            #expect(!has(window, "get-dflash") && !has(window, "dflash-toggle"))
        }
    }

    /// Holds a stub download until the test lets it go.
    private final class Hold: @unchecked Sendable {
        private let lock = NSLock()
        private var started = 0
        private var open = false
        func begin() { lock.withLock { started += 1 } }
        var count: Int { lock.withLock { started } }
        func release() { lock.withLock { open = true } }
        var released: Bool { lock.withLock { open } }
    }

    private func stubFetch(_ app: AppModel, _ hold: Hold) {
        let file = drafter(app)
        app.dflashFetcher = { _, progress in
            hold.begin()
            progress(0.5)
            while !hold.released { try await Task.sleep(for: .milliseconds(10)) }
            try Self.writeSparse(file)
            return file
        }
    }

    @Test func gettingItShowsProgressThenTheSwitchOnForTheModelThatAsked() async throws {
        try await with { f, model, other in
            let hold = Hold()
            stubFetch(f.app, hold)
            let window = try panel(f, model), otherWindow = try panel(f, other)
            try window.click(window.element(identifier: "get-dflash"))
            try await window.runUntil { has(window, "cancel-dflash") }
            #expect(has(window, "dflash-progress") && !has(window, "get-dflash"))
            try await otherWindow.runUntil { has(otherWindow, "dflash-progress") }
            hold.release()
            try await window.runUntil { has(window, "dflash-toggle") }
            try await otherWindow.runUntil { has(otherWindow, "dflash-toggle") }
            #expect(f.app.modelSettings(for: model).dflash)
            #expect(!f.app.modelSettings(for: other).dflash)
            #expect(try window.element(identifier: "dflash-toggle").label == "Even faster in English and code (DFlash 2)")
            #expect(try window.element(identifier: "delete-dflash").label == "Delete file")
            #expect(!has(window, "dflash-progress") && !has(window, "get-dflash"))
        }
    }

    @Test func cancelBringsTheButtonBack() async throws {
        try await with { f, model, _ in
            let hold = Hold()
            stubFetch(f.app, hold)
            let window = try panel(f, model)
            try window.click(window.element(identifier: "get-dflash"))
            try await window.runUntil { has(window, "cancel-dflash") }
            try window.click(window.element(identifier: "cancel-dflash"))
            try await window.runUntil { has(window, "get-dflash") }
            #expect(!has(window, "dflash-status"), "a cancel is not a failure")
            #expect(!f.app.modelSettings(for: model).dflash)
        }
    }

    @Test(arguments: [(false, "Download failed. Try again."), (true, "Not enough disk space.")])
    func aFailureSaysWhyAndTheButtonStays(noSpace: Bool, line: String) async throws {
        try await with { f, model, _ in
            f.app.dflashFetcher = { _, _ in
                if noSpace { throw VerifiedDownloadError.notEnoughSpace }
                throw URLError(.notConnectedToInternet)
            }
            let window = try panel(f, model)
            try window.click(window.element(identifier: "get-dflash"))
            try await window.runUntil { has(window, "dflash-status") }
            #expect(text(window, "dflash-status") == line)
            #expect(try window.element(identifier: "get-dflash").isEnabled)
            #expect(!f.app.modelSettings(for: model).dflash)
        }
    }

    @Test func cancelThenStartAgainKeepsTheNewDownload() async throws {
        try await with { f, model, _ in
            let hold = Hold()
            f.app.dflashFetcher = { _, _ in
                hold.begin()
                // Slow to notice a cancel: the old task ends after the new one has started.
                do { try await Task.sleep(for: .seconds(60)) } catch { try? await Task.sleep(for: .milliseconds(300)); throw error }
                throw URLError(.timedOut)
            }
            f.app.getDFlashDrafter(for: model)
            _ = await waitUntil { hold.count == 1 }
            f.app.cancelDFlashDrafter()
            f.app.getDFlashDrafter(for: model)
            f.app.getDFlashDrafter(for: model)   // a click while downloading starts nothing
            _ = await waitUntil { hold.count >= 2 }
            try await Task.sleep(for: .milliseconds(600))
            #expect(hold.count == 2)
            guard case .downloading? = f.app.dflashState else { Issue.record("state cleared by the old task"); return }
            f.app.cancelDFlashDrafter()
        }
    }

    @Test func withFasterRepliesOffTheSwitchIsDisabledAndKeepsItsValue() async throws {
        try await with { f, model, _ in
            try await installDrafter(f)
            switchOn(f, model)
            f.app.setByHand(model) { $0.mtp = false }
            let window = try panel(f, model)
            let toggle = try window.element(identifier: "dflash-toggle")
            #expect(!toggle.isEnabled)
            #expect(f.app.modelSettings(for: model).dflash)
            f.app.setByHand(model) { $0.mtp = true }
            window.tick(); window.tick()
            #expect(try window.element(identifier: "dflash-toggle").isEnabled)
            try window.click(window.element(identifier: "dflash-toggle"))
            window.tick(); window.tick()
            #expect(!f.app.modelSettings(for: model).dflash)
            #expect(f.app.modelSettings(for: model).custom == [.contextLength])
        }
    }

    @Test func deletingTurnsTheSwitchOffForEveryModel() async throws {
        try await with { f, model, other in
            try await installDrafter(f)
            switchOn(f, model)
            switchOn(f, other)
            let window = try panel(f, model)
            try window.click(window.element(identifier: "delete-dflash"))
            try await window.runUntil { has(window, "get-dflash") }
            #expect(!FileManager.default.fileExists(atPath: drafter(f.app).path))
            #expect(!f.app.modelSettings(for: model).dflash)
            #expect(!f.app.modelSettings(for: other).dflash)
        }
    }

    /// Loaded with the file: neither model can delete it, and the other one's panel says so by a disabled button.
    @Test func deleteIsDisabledWhileAModelHasTheFile() async throws {
        try await with(script: ["tokens": ["x"], "loadDelayMs": 300]) { f, model, other in
            try await installDrafter(f)
            switchOn(f, model)
            let window = try panel(f, other)
            #expect(try window.element(identifier: "delete-dflash").isEnabled)
            let load = Task { await f.app.select(model: model) }
            #expect(await waitUntil { f.app.dflashFileInUse }, "while loading")
            #expect(f.app.loadState == .loading(Self.name))
            f.app.deleteDFlashDrafter()
            #expect(FileManager.default.fileExists(atPath: drafter(f.app).path))
            await load.value
            #expect(f.app.dflashFileInUse, "while loaded")
            window.tick(); window.tick()
            #expect(try !window.element(identifier: "delete-dflash").isEnabled)
            f.app.deleteDFlashDrafter()
            #expect(f.app.modelSettings(for: model).dflash && f.app.dflashFilePresent)
            // A model loaded without it frees the file.
            await f.app.select(model: try f.model(Self.second))
            window.tick(); window.tick()
            #expect(try window.element(identifier: "delete-dflash").isEnabled)
        }
    }

    @Test(arguments: [true, false]) func saysWhenTheEngineCouldNotStartIt(usesMTP: Bool) async throws {
        try await with(script: ["tokens": ["x"], "dflashFails": true]) { f, found, _ in
            var model = found
            model.mtp = usesMTP ? .builtIn : nil
            try await installDrafter(f)
            switchOn(f, model)
            #expect(f.app.dflashStatus(for: model) == nil, "not loaded yet")
            await f.app.select(model: model)
            #expect(f.app.loadedModelID == model.id)
            #expect(f.app.loadedParams?.dflash != nil)
            #expect((f.app.loadedParams?.mtp != nil) == usesMTP)
            #expect(f.app.dflashStatus(for: model) == Self.couldNotStart + (usesMTP ? " Using MTP." : ""))
            let window = try panel(f, model)
            // The panel is given the scanned entry, which has no MTP layer; the loaded one says what runs.
            #expect(text(window, "dflash-status") == Self.couldNotStart + (usesMTP ? " Using MTP." : ""))
            f.app.setByHand(model) { $0.dflash = false }
            #expect(f.app.dflashStatus(for: model) == nil)
        }
    }

    @Test func noStatusWhenItRuns() async throws {
        try await with { f, model, _ in
            try await installDrafter(f)
            switchOn(f, model)
            await f.app.select(model: model)
            #expect(f.app.loadedParams?.dflash != nil)
            #expect(f.app.dflashStatus(for: model) == nil)
        }
    }

    // MARK: - The file

    @Test func leftoverPartFilesGoAtLaunch() async throws {
        try await with { f, _, _ in
            try await installDrafter(f)
            let part = f.app.draftersDirectory.appendingPathComponent("abc.1.part")
            try Data("half".utf8).write(to: part)
            f.app.sweepLeftovers()
            #expect(await waitUntil { !FileManager.default.fileExists(atPath: part.path) })
            #expect(FileManager.default.fileExists(atPath: drafter(f.app).path))
        }
    }

    @Test func aModelRefreshNoticesTheFileComingAndGoing() async throws {
        try await with { f, _, _ in
            #expect(!f.app.dflashFilePresent)
            try await installDrafter(f)
            #expect(f.app.dflashFilePresent)
            try FileManager.default.removeItem(at: drafter(f.app))
            #expect(f.app.dflashFilePresent, "no disk look until asked")
            await f.app.refreshModels()
            #expect(!f.app.dflashFilePresent)
        }
    }
}
