import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

@MainActor
@Suite struct MLXModelTests {
    private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

    private func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    /// A budget that the GGUF estimate just fits but the MLX estimate (10 % headroom) does not.
    @Test func longerContextUsesTheMLXEstimate() {
        let gib: Int64 = 1 << 30
        let info = GGUFInfo(architecture: "llama", blockCount: 32, contextLength: 8192, embeddingLength: 4096,
                            headCount: 32, headCountKV: [8], fileSize: 4 * gib)
        let gguf = FitEstimator.estimate(info, contextLength: 8192, kvCache: .f16)
        let budget = MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: gguf.totalBytes)
        #expect(AppModel.fits(info, format: .gguf, contextLength: 8192, kvCache: .f16, budget: budget))
        #expect(!AppModel.fits(info, format: .mlx, contextLength: 8192, kvCache: .f16, budget: budget))
    }

    @Test func mlxFolderAppearsAsMLXAndFits() async throws {
        try await withFixture(mlxModels: true, mlxEngine: true) { f in
            await f.app.refreshModels()
            let tiny = try f.model(AppFixture.tinyMLX)
            #expect(tiny.format == .mlx)
            #expect(f.app.row(for: tiny).badge == .fits)
            #expect(f.app.estimate(for: tiny)?.weightsBytes == 500 << 20)
        }
    }

    @Test func pickingMLXModelRunsTheMLXHelper() async throws {
        try await withFixture(mlxModels: true, mlxEngine: true) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), tiny = try f.model(AppFixture.tinyMLX)
            await f.app.select(model: small)
            #expect(await f.engine.currentExecutable == f.engine.defaultExecutable)
            let pid = try #require(await f.engine.processID)
            await f.app.select(model: tiny)
            #expect(await f.engine.currentExecutable == f.mlxEngineURL)
            #expect(!alive(pid))
            #expect(f.app.loadedModelID == tiny.id)
            #expect(f.app.loadedParams?.path == tiny.fileURL.path)
        }
    }

    @Test func pickingGGUFAfterMLXSwapsBack() async throws {
        try await withFixture(mlxModels: true, mlxEngine: true) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), tiny = try f.model(AppFixture.tinyMLX)
            await f.app.select(model: tiny)
            let pid = try #require(await f.engine.processID)
            await f.app.select(model: small)
            #expect(await f.engine.currentExecutable == f.engine.defaultExecutable)
            #expect(!alive(pid))
            #expect(f.app.loadedModelID == small.id)
        }
    }

    @Test func chatRepliesWithMLXModel() async throws {
        try await withFixture(mlxModels: true, mlxEngine: true) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.tinyMLX))
            let session = try #require(f.app.current)
            await f.send("hi")
            let texts = session.log.blocks.compactMap { b -> String? in if case .assistantText(_, let t, _) = b { t } else { nil } }
            #expect(texts.last == "Hello world")
        }
    }

    @Test func pickingGGUFDuringMLXReplyStopsItAndSwaps() async throws {
        try await withFixture(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 20],
                              mlxModels: true, mlxEngine: true) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), tiny = try f.model(AppFixture.tinyMLX)
            await f.app.select(model: tiny)
            let session = try #require(f.app.current)
            let pid = try #require(await f.engine.processID)
            session.send("go")
            _ = await waitUntil { session.log.blocks.count >= 2 }
            await f.app.select(model: small)
            _ = await waitUntil { !session.isGenerating }
            // A model switch stops the reply and says why, in one notice.
            guard case .notice(_, .info, "Stopped: the model changed.") = session.log.blocks.last else {
                Issue.record("expected the model-changed notice, got \(session.log.blocks.suffix(2))")
                return
            }
            #expect(!alive(pid))
            #expect(await f.engine.currentExecutable == f.engine.defaultExecutable)
            #expect(f.app.loadedModelID == small.id)
        }
    }

    @Test func mlxHelperCrashRespawnsMLXHelper() async throws {
        try await withFixture(script: ["tokens": ["a", "b", "c"], "delayMs": 1, "crashAfter": 1],
                              mlxModels: true, mlxEngine: true) { f in
            await f.app.refreshModels()
            let tiny = try f.model(AppFixture.tinyMLX)
            await f.app.select(model: tiny)
            let session = try #require(f.app.current)
            let crashed = try #require(await f.engine.processID)
            await f.send("hi")
            guard case .notice(_, .error, let text) = session.log.blocks.last, text.hasPrefix("The engine stopped: ") else {
                Issue.record("expected the engine-stopped notice, got \(session.log.blocks.suffix(2))")
                return
            }
            #expect(f.app.loadedModelID == nil)
            #expect(await f.app.ensureLoaded(tiny, notify: nil) == nil)
            #expect(await f.engine.state == .ready)
            #expect(await f.engine.currentExecutable == f.mlxEngineURL)
            let pid = try #require(await f.engine.processID)
            #expect(pid != crashed && alive(pid))
        }
    }

    @Test func mlxModelWithoutMLXHelperIsDisabled() async throws {
        try await withFixture(mlxModels: true, mlxEngine: false) { f in
            await f.app.refreshModels()
            let tiny = try f.model(AppFixture.tinyMLX)
            #expect(f.app.row(for: tiny).disabledReason == AppModel.noMLXEngineReason)
            await f.app.select(model: tiny)
            #expect(f.app.loadedModelID == nil)
            let small = try f.model(AppFixture.small)
            await f.app.select(model: small)
            #expect(f.app.loadedModelID == small.id)
        }
    }

    @Test func serverListsMLXModel() async throws {
        try await withFixture(mlxModels: true, mlxEngine: true) { f in
            await f.app.refreshModels()
            let tiny = try f.model(AppFixture.tinyMLX)
            #expect(f.app.serveModels().contains { $0.entry.id == tiny.id })
        }
    }

    private func window(_ app: AppModel) throws -> TestWindow {
        let w = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: app) }
        w.tick(); w.tick()
        return w
    }

    @Test func pickerTagsMLXModels() async throws {
        try await withFixture(mlxModels: true, mlxEngine: true) { f in
            await f.app.refreshModels()
            let tiny = try f.model(AppFixture.tinyMLX), small = try f.model(AppFixture.small)
            let w = try window(f.app)
            try w.click(w.element(identifier: "model-picker"))
            try await w.runUntil { has(w, "model-row-\(tiny.id)") }
            #expect(has(w, "model-format-\(tiny.id)"))
            #expect(!has(w, "model-format-\(small.id)"))
        }
    }

    /// Names that differ only at the end: the help has all of one, and the words beside it keep their room.
    @Test func aLongNameKeepsItsHelpAndTheFitWords() async throws {
        try await withFixture(mlxModels: true, mlxEngine: true) { f in
            let stem = "Qwen3-VL-30B-A3B-Instruct-abliterated-unsloth-dynamic-MLX-"
            try MLXFolderWriter.write(to: f.modelsDirectory.appendingPathComponent(stem + "4bit"))
            await f.app.refreshModels()
            let model = try f.model(stem + "4bit")
            let w = try TestWindow(size: Size(width: Pixels(440), height: Pixels(600))) { VStack { ModelPickerView(app: f.app) } }
            w.tick(); w.tick()
            let row = try w.element(identifier: "model-row-\(model.id)")
            #expect(row.hint == stem + "4bit")
            let tag = try w.element(identifier: "model-format-\(model.id)")
            #expect(tag.frame.maxX.value <= row.frame.maxX.value)
            #expect(tag.frame.size.height.value < 20, "on one line")
        }
    }

    @Test func settingsHideKVCacheForMLX() async throws {
        try await withFixture(mlxModels: true, mlxEngine: true) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.tinyMLX))
            let w = try window(f.app)
            try w.click(w.element(identifier: "model-settings"))
            try await w.runUntil { has(w, "context-length.16384") || has(w, "context-length.8192") }
            #expect(!has(w, "kv-cache.f16"))
            await f.app.select(model: try f.model(AppFixture.small))
            try await w.runUntil { has(w, "kv-cache.f16") }
        }
    }
}
