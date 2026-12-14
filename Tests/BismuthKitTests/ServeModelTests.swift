import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

@MainActor
@Suite struct ServeModelTests {
    private let roomy = MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)

    @Test func serveModelsListOnlyFittingOnes() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let listed = f.app.serveModels()
            #expect(listed.map(\.entry.displayName) == [AppFixture.small])
            #expect(listed.first?.slug == "small-model")
            let small = try f.model(AppFixture.small)
            #expect(listed.first?.contextLength == f.app.modelSettings(for: small).contextLength)
        }
    }

    @Test func resolveOrder() async throws {
        try await withFixture(budget: roomy) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), medium = try f.model(AppFixture.medium)
            func name(_ r: Result<ModelEntry, ServeError>) -> String? { try? r.get().displayName }

            // current: nothing loaded or picked
            if case .failure(let e) = f.app.resolveServeModel("current") {
                #expect(e.status == 404 && e.code == "model_not_found")
                #expect(e.message == "No model is loaded or picked in Bismuth.")
            } else { Issue.record("expected failure") }
            // current: the picked one
            await f.app.select(model: medium)
            f.app.engineDidStop()
            #expect(f.app.loadedModelID == nil)
            #expect(name(f.app.resolveServeModel("current")) == AppFixture.medium)
            // current: the loaded one wins over the picked one
            _ = await f.app.loadForServe(small, client: "Codex")
            #expect(f.app.selectedModelID == medium.id)
            #expect(name(f.app.resolveServeModel("current")) == AppFixture.small)
            // exact slug, exact id, close name
            #expect(name(f.app.resolveServeModel("small-model")) == AppFixture.small)
            #expect(name(f.app.resolveServeModel(small.id)) == AppFixture.small)
            #expect(name(f.app.resolveServeModel("medium")) == AppFixture.medium)
            // unknown
            if case .failure(let e) = f.app.resolveServeModel("nonsense-zzz") {
                #expect(e.status == 404 && e.code == "model_not_found")
                #expect(e.message == "Bismuth has no model called \"nonsense-zzz\". Ask GET /v1/models for the list.")
            } else { Issue.record("expected failure") }
        }
    }

    @Test func notFittingIsNotAvailable() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let huge = try f.model(AppFixture.huge), medium = try f.model(AppFixture.medium)
            guard case .failure(let tooBig) = f.app.resolveServeModel(huge.id) else { Issue.record("expected failure"); return }
            #expect(tooBig.code == "model_not_available")
            #expect(tooBig.message == "\(AppFixture.huge) isn't offered to other apps: \(AppModel.tooBigReason)")
            guard case .failure(let limit) = f.app.resolveServeModel(medium.id) else { Issue.record("expected failure"); return }
            #expect(limit.code == "model_not_available")
            #expect(limit.message == "\(AppFixture.medium) isn't offered to other apps: it needs the memory limit raised in Bismuth")
            // A close name never reaches a model that doesn't fit
            for close in ["medium", "huge mod"] {
                guard case .failure(let e) = f.app.resolveServeModel(close) else { Issue.record("\(close) resolved"); continue }
                #expect(e.code == "model_not_available")
            }
        }
    }

    @Test func serveLoadLeavesTheWindowsChoice() async throws {
        try await withFixture(budget: roomy) { f in
            await f.app.refreshModels()
            let a = try f.model(AppFixture.small), b = try f.model(AppFixture.medium)
            await f.app.select(model: a)
            #expect(f.app.loadedModelID == a.id)
            let message = await f.app.loadForServe(b, client: "Codex")
            #expect(message == nil)
            #expect(f.app.loadedModelID == b.id)
            #expect(f.app.selectedModelID == a.id)
            #expect(f.app.current != nil)
            #expect(await f.settings.lastModelID == a.id)
            #expect(f.app.loadedForClient == "Codex")
            // A chat send loads the window's model again and clears the badge.
            await f.send("hi")
            #expect(f.app.loadedModelID == a.id)
            #expect(f.app.loadedForClient == nil)
            #expect(await f.settings.lastModelID == a.id)
        }
    }

    @Test func serveLoadOfThePickedModelSetsNoBadge() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let a = try f.model(AppFixture.small)
            await f.app.select(model: a)
            #expect(await f.app.loadForServe(a, client: "Codex") == nil)
            #expect(f.app.loadedForClient == nil)
        }
    }

    @Test func replacedServeLoadReportsItself() async throws {
        try await withFixture(script: ["tokens": ["x"], "loadDelayMs": 200], budget: roomy) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), medium = try f.model(AppFixture.medium), huge = try f.model(AppFixture.huge)
            // The load queue itself, below the turn line: window picks now wait their turn, so the replacement is driven directly.
            let first = Task { await f.app.runLoad(small, notify: nil, remember: true) }
            #expect(await waitUntil { f.app.loadState == .loading(AppFixture.small) })
            let serve = Task { await f.app.loadForServe(medium, client: "Codex") }
            try await Task.sleep(for: .milliseconds(50))
            let newer = Task { await f.app.runLoad(huge, notify: nil, remember: true) }
            await first.value; await newer.value
            let message = await serve.value
            #expect(message == "Another load replaced this one. Try again.")
            #expect(f.app.loadedModelID == huge.id)
        }
    }

    @Test func loadedOpensThinkingComesFromTheLoadResult() async throws {
        try await withFixture(script: ["tokens": ["x"], "opensThinking": true]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            #expect(f.app.loadedOpensThinking)
        }
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            #expect(!f.app.loadedOpensThinking)
        }
    }

    @Test func adoptingAServeLoadedModelSavesIt() async throws {
        try await withFixture(budget: roomy) { f in
            await f.app.refreshModels()
            let a = try f.model(AppFixture.small), b = try f.model(AppFixture.medium)
            await f.app.select(model: a)
            _ = await f.app.loadForServe(b, client: "Codex")
            await f.app.select(model: b)
            #expect(f.app.loadedForClient == nil)
            #expect(await f.settings.lastModelID == b.id)
            #expect(f.app.loadHistory == [a.id, b.id], "adopting reloads nothing")
        }
    }

    @Test func aChatSendAfterAServeLoadClearsTheBadgeAndKeepsThePick() async throws {
        try await withFixture(budget: roomy) { f in
            await f.app.refreshModels()
            let a = try f.model(AppFixture.small), b = try f.model(AppFixture.medium)
            await f.app.select(model: a)
            _ = await f.app.loadForServe(b, client: "Codex")
            #expect(await f.app.ensureLoaded(a, notify: nil) == nil)
            #expect(f.app.loadedModelID == a.id)
            #expect(f.app.loadedForClient == nil)
            #expect(await f.settings.lastModelID == a.id)
            // Already loaded and ready: the ready path adopts it too and writes nothing new.
            #expect(await f.app.ensureLoaded(a, notify: nil) == nil)
            #expect(await f.settings.lastModelID == a.id)
        }
    }
}
