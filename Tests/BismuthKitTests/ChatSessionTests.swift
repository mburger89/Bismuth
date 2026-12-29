import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

@MainActor
@Suite struct ChatSessionTests {
    @Test func sendStreamsReplyAndSaves() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            await f.send("hi there")
            #expect(f.app.loadedModelID == (try f.model(AppFixture.small)).id)
            guard case .assistantText(_, let text, let modelName) = session.log.blocks.last else {
                Issue.record("expected an assistant block, got \(session.log.blocks)")
                return
            }
            #expect(text == "Hello world")
            #expect(modelName == AppFixture.small)
            let record = try await f.chats.load(session.id)
            #expect(record.title == "hi there")
            #expect(record.blocks.contains(.assistant(id: record.blocks.last?.chatBlock.id ?? "", text: "Hello world", modelName: AppFixture.small)))
            #expect(f.app.chatList.map(\.id) == [session.id])
        }
    }

    @Test func deletingAChatRemovesItsWorkFolder() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            await f.send("hi")
            let work = BismuthPaths.workDirectory(chatID: session.id, environment: ["BISMUTH_DATA_DIR": f.app.dataDirectory.path])
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            await f.app.delete(session.id)
            #expect(!FileManager.default.fileExists(atPath: work.path))
        }
    }

    @Test func crashShowsNoticeAndNextSendRecovers() async throws {
        try await withFixture(script: ["tokens": ["a", "b", "c", "d"], "delayMs": 1, "crashAfter": 2]) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            await f.app.select(model: small)
            let session = try #require(f.app.current)
            await f.send("first")
            // The partial reply stays, then the notice.
            let blocks = session.log.blocks
            guard blocks.count == 3, case .assistantText(_, "ab", _) = blocks[1],
                  case .notice(_, .error, let text) = blocks[2] else {
                Issue.record("unexpected blocks \(blocks)")
                return
            }
            #expect(text.hasPrefix("The engine stopped: "))
            #expect(text.hasSuffix(" Send again to restart it."))
            #expect(f.app.loadedModelID == nil)
            // The next send restarts the engine, reloads the model, and streams again (until the scripted crash).
            await f.send("second")
            let assistants = session.log.blocks.filter { if case .assistantText = $0 { true } else { false } }
            #expect(assistants.count == 2)
            #expect(session.log.blocks.count == 6)
        }
    }

    @Test func switchModelKeepsHistory() async throws {
        try await withFixture(budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), medium = try f.model(AppFixture.medium)
            await f.app.select(model: small)
            let session = try #require(f.app.current)
            await f.send("one")
            let before = session.log.blocks
            await f.app.select(model: medium)
            #expect(f.app.loadedModelID == medium.id)
            #expect(session.log.blocks == before, "switching keeps the chat as it was")
            await f.send("two")
            let names: [String] = session.log.blocks.compactMap { if case .assistantText(_, _, let n) = $0 { n } else { nil } }
            #expect(names == [AppFixture.small, AppFixture.medium])
            #expect(Array(session.log.blocks.prefix(before.count)) == before)
            // The full history goes to the new model.
            let params = await session.generateParams(requestID: "x")
            #expect(params.messages.map(\.role) == ["user", "assistant", "user", "assistant"])
            let status = try await f.engine.status()
            #expect(status.loadedModelPath == medium.fileURL.path)
        }
    }

    @Test func templateFallbackShowsNotice() async throws {
        try await withFixture(script: ["tokens": ["x"], "templateFallback": true]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let notices: [String] = f.app.current?.log.blocks.compactMap {
                if case .notice(_, .info, let text) = $0 { text } else { nil }
            } ?? []
            #expect(notices == ["This model's chat format isn't recognised; using a generic one."])
        }
    }

    @Test func systemPromptIsSentFirst() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            await f.app.select(model: small)
            var settings = f.app.modelSettings(for: small)
            settings.systemPrompt = "Be brief."
            settings.thinking = false
            f.app.updateByHand(settings, for: small)
            let session = try #require(f.app.current)
            session.send("question")
            let params = await session.generateParams(requestID: "r1")
            #expect(params.messages.first == WireMessage(role: "system", content: "Be brief."))
            #expect(params.messages.dropFirst().first == WireMessage(role: "user", content: "question"))
            #expect(params.thinking == false)
            #expect(session.thinking == false)
            _ = await waitUntil { !session.isGenerating }
        }
    }

    @Test func stopKeepsPartialReply() async throws {
        try await withFixture(script: ["tokens": (0..<400).map { $0 % 2 == 0 ? "w " : "v " }, "delayMs": 100]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.send("go")
            _ = await waitUntil { session.log.blocks.count >= 2 }
            session.stop()
            _ = await waitUntil { !session.isGenerating }
            await f.app.flushSaves()
            guard case .notice(_, .info, "Stopped.") = session.log.blocks.last else {
                Issue.record("expected Stopped notice, got \(session.log.blocks.suffix(2))")
                return
            }
            #expect(session.log.blocks.count == 3)
        }
    }

    @Test func sendWithoutModelAsksForOne() async throws {
        try await withFixture { f in
            await f.send("hi")
            guard case .notice(_, .error, "Choose a model first.") = f.app.current?.log.blocks.last else {
                Issue.record("expected a notice")
                return
            }
        }
    }

    @Test func loadFailureShowsInTopBarState() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            // Remove the file after the scan: the engine cannot load it, and the fake accepts any path, so use an unreachable engine.
            let bad = AppModel(engine: EngineClient(executable: URL(fileURLWithPath: "/nonexistent/bismuth-engine")),
                               catalog: f.catalog, chats: f.chats, settings: f.settings, budget: AppFixture.budget,
                               permissions: f.permissions, dataDirectory: f.scratchData(), secrets: f.secrets)
            await bad.refreshModels()
            await bad.select(model: small)
            guard case .failed(let message) = bad.loadState else {
                Issue.record("expected .failed, got \(bad.loadState)")
                return
            }
            #expect(message.hasPrefix("Couldn't load \(AppFixture.small): "))
            #expect(bad.loadedModelID == nil)
        }
    }

    @Test func rerunReplacesLastReply() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            await f.send("q")
            session.rerunLast()
            _ = await waitUntil { !session.isGenerating }
            #expect(session.log.blocks.count == 2)
        }
    }

    @Test func latestSelectWinsWhileALoadRuns() async throws {
        try await withFixture(script: ["tokens": ["x"], "loadDelayMs": 200],
                               budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), medium = try f.model(AppFixture.medium), huge = try f.model(AppFixture.huge)
            let first = Task { await f.app.select(model: small) }
            #expect(await waitUntil { f.app.loadState == .loading(AppFixture.small) })
            let second = Task { await f.app.select(model: medium) }
            let third = Task { await f.app.select(model: huge) }
            await first.value
            await second.value
            await third.value
            #expect(f.app.loadedModelID == huge.id)
            #expect(f.app.loadState == .idle)
            #expect(f.app.loadHistory == [small.id, huge.id], "the middle request was dropped without touching the engine")
            let status = try await f.engine.status()
            #expect(status.loadedModelPath == huge.fileURL.path)
        }
    }

    @Test func ensureLoadedDoesNotLoadAStaleTargetOverANewSelection() async throws {
        try await withFixture(script: ["tokens": ["x"], "loadDelayMs": 50],
                               budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), medium = try f.model(AppFixture.medium)
            await f.app.select(model: small)
            await f.engine.stop()   // loadedModelID still says small, so ensureLoaded awaits the engine state before deciding
            let ensure = Task { await f.app.ensureLoaded(small, notify: nil) }
            let switching = Task { await f.app.select(model: medium) }
            _ = await ensure.value
            await switching.value
            #expect(f.app.loadedModelID == medium.id, "the latest selection wins")
            #expect(f.app.loadHistory.last == medium.id)
        }
    }

    @Test func selectingTheLoadedModelWithUnchangedParamsIsANoOp() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            await f.app.select(model: small)
            await f.app.select(model: small)
            #expect(f.app.loadHistory == [small.id])
        }
    }

    @Test func selectingTheQueuedOrLoadingModelAgainDoesNotLoadTwice() async throws {
        try await withFixture(script: ["tokens": ["x"], "loadDelayMs": 150],
                               budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), medium = try f.model(AppFixture.medium)
            let first = Task { await f.app.select(model: small) }
            #expect(await waitUntil { f.app.loadState == .loading(AppFixture.small) })
            let again = Task { await f.app.select(model: small) }          // already loading
            let queued = Task { await f.app.select(model: medium) }
            let queuedAgain = Task { await f.app.select(model: medium) }   // already queued
            await first.value; await again.value; await queued.value; await queuedAgain.value
            #expect(f.app.loadHistory == [small.id, medium.id])
            #expect(f.app.loadedModelID == medium.id)
        }
    }

    @Test func sendDuringSwitchWaitsAndUsesTheNewModel() async throws {
        try await withFixture(script: ["tokens": ["x"], "loadDelayMs": 200],
                               budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), medium = try f.model(AppFixture.medium)
            await f.app.select(model: small)
            let switching = Task { await f.app.select(model: medium) }
            #expect(await waitUntil { f.app.loadState == .loading(AppFixture.medium) })
            await f.send("hello")
            await switching.value
            let names: [String] = f.app.current?.log.blocks.compactMap { if case .assistantText(_, _, let n) = $0 { n } else { nil } } ?? []
            #expect(names == [AppFixture.medium])
            #expect(f.app.loadHistory == [small.id, medium.id])
        }
    }

    @Test func selectDuringGenerationKeepsPartialThenLoads() async throws {
        try await withFixture(script: ["tokens": (0..<400).map { $0 % 2 == 0 ? "w " : "v " }, "delayMs": 100],
                               budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), medium = try f.model(AppFixture.medium)
            await f.app.select(model: small)
            let session = try #require(f.app.current)
            session.send("go")
            #expect(await waitUntil { session.log.blocks.count >= 2 })
            await f.app.select(model: medium)
            #expect(!session.isGenerating)
            #expect(f.app.loadedModelID == medium.id)
            guard case .assistantText(_, let text, let name) = session.log.blocks[1] else {
                Issue.record("expected the partial reply, got \(session.log.blocks)")
                return
            }
            #expect(!text.isEmpty)
            #expect(name == AppFixture.small)
            // A model switch stops the reply and says why, in one notice.
            guard case .notice(_, .info, "Stopped: the model changed.") = session.log.blocks.last else {
                Issue.record("expected the model-changed notice, got \(session.log.blocks.suffix(2))")
                return
            }
            let status = try await f.engine.status()
            #expect(status.loadedModelPath == medium.fileURL.path)
        }
    }
}
