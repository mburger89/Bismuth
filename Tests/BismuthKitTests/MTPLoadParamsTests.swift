import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Whether `model.load` asks for MTP: only when it fits beside everything chosen without it.
@MainActor
@Suite struct MTPLoadParamsTests {
    private static let info = GGUFInfo(architecture: "qwen35", blockCount: 32, contextLength: 32_768, embeddingLength: 2048,
                                       headCount: 8, headCountKV: [4], keyLength: 256, valueLength: 256, fileSize: 1 << 30)

    private func entry(_ mtp: MTPSource?, format: ModelFormat = .gguf) -> ModelEntry {
        ModelEntry(id: "folder:/models/q.gguf", displayName: "Q", source: .folder,
                   fileURL: URL(fileURLWithPath: "/models/q.gguf"), info: Self.info, format: format, mtp: mtp)
    }

    /// What the model takes without MTP, and what MTP adds, at the longest context.
    private func sizes(_ source: MTPSource) -> (model: UInt64, mtp: UInt64) {
        let kv = ModelSettings.defaults(for: Self.info).kvCache
        return (FitEstimator.estimate(Self.info, contextLength: 32_768, kvCache: kv).totalBytes,
                FitEstimator.mtpBytes(Self.info, source: source, contextLength: 32_768, kvCache: kv))
    }

    /// The params with a GPU working set of `gpu` bytes, after checking that MTP changed nothing else.
    private func params(gpu: UInt64, _ model: ModelEntry) async throws -> LoadParams {
        try await withFixture(budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: gpu), withModels: false) { f in
            var plain = model
            plain.mtp = nil
            let without = await f.app.loadParams(for: plain)
            let with = await f.app.loadParams(for: model)
            var stripped = with
            stripped.mtp = nil
            #expect(stripped == without)
            return with
        }
    }

    @Test func asksForBuiltInMTPWhenItFits() async throws {
        let s = sizes(.builtIn)
        let p = try await params(gpu: s.model + s.mtp, entry(.builtIn))
        #expect(p.mtp == MTPParams(path: nil))
        #expect(p.contextLength == 32_768)
    }

    @Test func namesTheFileBesideTheModelAndCountsIt() async throws {
        let source = MTPSource.file(URL(fileURLWithPath: "/models/mtp-q.gguf"), bytes: 700 << 20)
        let s = sizes(source)
        #expect(try await params(gpu: s.model + s.mtp, entry(source)).mtp == MTPParams(path: "/models/mtp-q.gguf"))
        #expect(try await params(gpu: s.model + s.mtp - 1, entry(source)).mtp == nil)
    }

    /// Models are often linked in from elsewhere: the projector counts with the size of the file behind the link.
    @Test func countsALinkedProjectorBesideMTP() async throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("mtp-projector-\(UUID().uuidString)")
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let target = temp.appendingPathComponent("target.gguf"), link = temp.appendingPathComponent("mmproj.gguf")
        fm.createFile(atPath: target.path, contents: nil)
        let handle = try FileHandle(forWritingTo: target)
        try handle.truncate(atOffset: 900 << 20)  // sparse
        try handle.close()
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        var model = entry(.builtIn)
        model.projectorURL = link
        let s = sizes(.builtIn)
        let needed = s.model + s.mtp + FitEstimator.projectorBytes(fileBytes: 900 << 20)
        #expect(try await params(gpu: needed, model).mtp == MTPParams())
        #expect(try await params(gpu: needed - 1, model).mtp == nil)
    }

    /// The memory limit can move while a model is loaded, and with it whether MTP fits. That alone must not reload the
    /// model when it is picked again, which would stop a running reply.
    @Test(arguments: [true, false]) func aChangeOfTheMemoryLimitAloneDoesNotReload(startsRoomy: Bool) async throws {
        try await withFixture(script: ["tokens": Array(repeating: "x", count: 500), "delayMs": 20]) { f in
            var limit = AppFixture.budget
            let app = AppModel(engine: f.engine, catalog: f.catalog, chats: f.chats, settings: f.settings,
                               budget: limit, budgetProvider: { limit }, permissions: f.permissions,
                               dataDirectory: f.scratchData(), secrets: f.secrets)
            app.controlServerEnabled = false
            app.servePortOverride = 0
            app.sleepGuard = SleepGuard(backend: FakeSleepBackend())
            app.isLowPowerMode = { false }
            app.thermalState = { .nominal }
            await app.refreshModels()
            var small = try #require(app.models.first { $0.displayName == AppFixture.small })
            small.mtp = .builtIn
            app.setByHand(small) { $0.contextLength = 8192 }
            let tight = try #require(app.estimate(for: small)).totalBytes

            let roomy = AppFixture.budget.gpuWorkingSetBytes
            limit.gpuWorkingSetBytes = startsRoomy ? roomy : tight
            app.recheckBudget()
            await app.select(model: small)
            #expect(app.loadHistory.count == 1)
            let loaded = try #require(app.loadedParams)
            #expect((loaded.mtp != nil) == startsRoomy)
            limit.gpuWorkingSetBytes = startsRoomy ? tight : roomy
            app.recheckBudget()
            #expect(await app.loadParams(for: small).mtp != loaded.mtp)
            let session = try #require(app.current)
            session.send("hi")
            #expect(await waitUntil { session.isGenerating })
            #expect(await app.isLoadedWithCurrentSettings(small))
            await app.select(model: small)
            #expect(app.loadHistory.count == 1, "no reload")
            #expect(session.isGenerating, "the reply goes on")
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            await app.shutdown()
        }
    }

    @Test(arguments: [MTPSource.builtIn, .file(URL(fileURLWithPath: "/models/mtp-q.gguf"), bytes: 700 << 20)])
    func switchedOffAsksForNoMTP(source: MTPSource) async throws {
        try await withFixture(budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30), withModels: false) { f in
            let model = entry(source)
            let on = await f.app.loadParams(for: model)
            #expect(on.mtp != nil)
            f.app.setByHand(model) { $0.mtp = false }
            let off = await f.app.loadParams(for: model)
            var expected = on
            expected.mtp = nil
            #expect(off == expected)
            // Use recommended leaves the switch as it was set.
            f.app.useRecommended(for: model)
            #expect(!f.app.modelSettings(for: model).mtp)
        }
    }

    /// The small fixture model with a built-in MTP layer, at a context that leaves room for it.
    private func smallWithMTP(_ app: AppModel) async throws -> ModelEntry {
        await app.refreshModels()
        var small = try #require(app.models.first { $0.displayName == AppFixture.small })
        small.mtp = .builtIn
        app.setByHand(small) { $0.contextLength = 8192 }
        return small
    }

    @Test func turningItOffAndOnReloadsWhenTheModelIsChosenAgain() async throws {
        try await withFixture { f in
            let small = try await smallWithMTP(f.app)
            await f.app.select(model: small)
            #expect(f.app.loadedParams?.mtp != nil)

            f.app.setByHand(small) { $0.mtp = false }
            #expect(f.app.loadHistory.count == 1, "nothing until the model is chosen again")
            #expect(await !f.app.isLoadedWithCurrentSettings(small))
            await f.app.select(model: small)
            #expect(f.app.loadHistory.count == 2)
            #expect(f.app.loadedParams?.mtp == nil)
            await f.app.select(model: small)
            #expect(f.app.loadHistory.count == 2)

            f.app.setByHand(small) { $0.mtp = true }
            await f.app.select(model: small)
            #expect(f.app.loadHistory.count == 3)
            #expect(f.app.loadedParams?.mtp != nil)
        }
    }

    @Test func flippingItWhenMTPDoesNotFitDoesNotReload() async throws {
        try await withFixture { f in
            var limit = AppFixture.budget
            let app = AppModel(engine: f.engine, catalog: f.catalog, chats: f.chats, settings: f.settings,
                               budget: limit, budgetProvider: { limit }, permissions: f.permissions,
                               dataDirectory: f.scratchData(), secrets: f.secrets)
            app.controlServerEnabled = false
            app.servePortOverride = 0
            app.sleepGuard = SleepGuard(backend: FakeSleepBackend())
            app.isLowPowerMode = { false }
            app.thermalState = { .nominal }
            let small = try await smallWithMTP(app)
            limit.gpuWorkingSetBytes = try #require(app.estimate(for: small)).totalBytes
            app.recheckBudget()
            await app.select(model: small)
            #expect(app.loadedParams != nil && app.loadedParams?.mtp == nil)
            for on in [false, true] {
                app.setByHand(small) { $0.mtp = on }
                #expect(await app.isLoadedWithCurrentSettings(small))
                await app.select(model: small)
                #expect(app.loadHistory.count == 1)
            }
            await app.shutdown()
        }
    }

    @Test func aFlipDuringALoadIsNotLost() async throws {
        try await withFixture(script: ["tokens": ["x"], "loadDelayMs": 300]) { f in
            let small = try await smallWithMTP(f.app)
            // Another model first: `loadedModelID` turning nil then marks the moment the next params are built.
            await f.app.select(model: try f.model(AppFixture.medium))
            let load = Task { await f.app.select(model: small) }
            #expect(await waitUntil { f.app.loadState == .loading(AppFixture.small) && f.app.loadedModelID == nil })
            f.app.setByHand(small) { $0.mtp = false }
            await load.value
            #expect(f.app.loadedParams?.mtp != nil, "built before the flip")
            await f.app.select(model: small)
            #expect(f.app.loadHistory.count == 3)
            #expect(f.app.loadedParams?.mtp == nil)
        }
    }

    @Test func givesWayToContext() async throws {
        let s = sizes(.builtIn)
        let p = try await params(gpu: s.model, entry(.builtIn))
        #expect(p.mtp == nil)
        #expect(p.contextLength == 32_768)
    }

    @Test func leftOffWhenNothingFits() async throws {
        #expect(try await params(gpu: 1 << 20, entry(.builtIn)).mtp == nil)
    }

    @Test func neverForMLX() async throws {
        #expect(try await params(gpu: 32 << 30, entry(.builtIn, format: .mlx)).mtp == nil)
    }
}
