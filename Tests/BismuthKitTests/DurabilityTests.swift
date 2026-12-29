import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Never lose a turn: saves on send and while streaming, quit and delete mid-reply, failures that show, settings that apply.
@MainActor
@Suite struct DurabilityTests {
    /// 40 s of reply: still running however late a loaded machine looks.
    private static let slow: [String: Any] = ["tokens": (0..<400).map { $0 % 2 == 0 ? "tok " : "tik " }, "delayMs": 100]

    private func onDisk(_ f: AppFixture, _ id: UUID) async -> ChatRecord? { try? await f.chats.load(id) }

    private func assistantText(_ record: ChatRecord) -> String? {
        for case .assistant(_, let text, _) in record.blocks { return text }
        return nil
    }

    @Test func sendSavesTheUserMessageBeforeTheReplyEnds() async throws {
        try await withFixture(script: Self.slow) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.send("keep me")
            #expect(await waitUntil { session.isGenerating })
            var saved: ChatRecord?
            for _ in 0..<200 where saved == nil {
                saved = await onDisk(f, session.id)
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(saved?.blocks.first == .user(id: "u1", text: "keep me"))
            #expect(session.isGenerating, "saved while the reply was still running")
            await session.stopAndWait()
        }
    }

    @Test func partialRepliesAreSavedWhileStreaming() async throws {
        try await withFixture(script: Self.slow) { f in
            f.app.autosaveInterval = .milliseconds(60)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.send("go")
            var partial: String?
            for _ in 0..<3_000 where partial == nil {
                if let record = await onDisk(f, session.id) { partial = assistantText(record) }
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(partial?.hasPrefix("tok") == true)
            #expect(session.isGenerating, "the partial text was on disk before the reply ended")
            await session.stopAndWait()
        }
    }

    @Test func quitMidReplyKeepsTheUserMessageAndThePartialReply() async throws {
        try await withFixture(script: Self.slow) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.send("quit on me")
            #expect(await waitUntil { session.log.blocks.contains { if case .assistantText = $0 { true } else { false } } })
            await f.app.shutdown()
            let record = try await f.chats.load(session.id)
            #expect(record.blocks.first == .user(id: "u1", text: "quit on me"))
            #expect(assistantText(record)?.hasPrefix("tok") == true)
            #expect(!session.isGenerating)
        }
    }

    @Test func settingsChangedJustBeforeQuitArePersisted() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            var changed = f.app.modelSettings(for: small)
            changed.contextLength = 4096
            changed.systemPrompt = "be brief"
            f.app.updateByHand(changed, for: small)
            let expected = f.app.modelSettings(for: small)
            #expect(expected.contextLength == 4096 && expected.systemPrompt == "be brief" && expected.custom == [.contextLength])
            await f.app.shutdown()
            let reread = SettingsStore(file: f.root.appendingPathComponent("settings.json"))
            #expect(await reread.settings(for: small.id, info: small.info) == expected)
        }
    }

    @Test func settingsWritesAreDebounced() async throws {
        try await withFixture { f in
            f.app.settingsDebounceDelay = .milliseconds(300)
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            var next = f.app.modelSettings(for: small)
            for step in 1...5 {
                next.sampling.temperature = Double(step) / 10
                f.app.updateByHand(next, for: small)
            }
            let expected = f.app.modelSettings(for: small)
            #expect(expected.sampling.temperature == 0.5 && expected.custom == [.temperature], "the cache already has it")
            #expect(await f.settings.settings(for: small.id, info: small.info) != expected, "not written yet")
            await f.app.flushSaves()
            #expect(await f.settings.settings(for: small.id, info: small.info) == expected)
        }
    }

    @Test func deletingMidReplyDoesNotResurrectTheChat() async throws {
        try await withFixture(script: Self.slow) { f in
            f.app.autosaveInterval = .milliseconds(40)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.send("doomed")
            #expect(await waitUntil { session.log.blocks.contains { if case .assistantText = $0 { true } else { false } } })
            await f.app.delete(session.id)
            await f.app.flushSaves()
            try? await Task.sleep(for: .milliseconds(200))
            #expect(await f.chats.list().isEmpty)
            let file = f.root.appendingPathComponent("chats/\(session.id.uuidString).json")
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(f.app.chatList.isEmpty)
            #expect(f.app.current?.id != session.id)
        }
    }

    @Test func aFailedChatSaveIsShownAndTheChatStaysOpen() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let chats = f.root.appendingPathComponent("chats")
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: chats.path)
            let session = try #require(f.app.current)
            await f.send("cannot save this")
            let notices: [String] = session.log.blocks.compactMap { if case .notice(_, .error, let text) = $0 { text } else { nil } }
            #expect(notices.count == 1, "one notice per streak, not one per failed save")
            #expect(notices.first?.hasPrefix("Couldn't save this chat: ") == true)
            #expect(notices.first?.hasSuffix(". It's still open \u{2014} try again or check disk space.") == true)
            #expect(f.app.saveFailedChatIDs.contains(session.id))
            #expect(session.log.blocks.contains { if case .assistantText(_, "Hello world", _) = $0 { true } else { false } })
            // Once the disk works again the next save clears the flag.
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: chats.path)
            await f.send("now it can")
            #expect(f.app.saveFailedChatIDs.isEmpty)
            #expect(try await f.chats.load(session.id).blocks.count >= 4)
        }
    }

    @Test func aFailedSettingsWriteSetsABanner() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.root.path)
            var changed = f.app.modelSettings(for: small)
            changed.contextLength = 4096
            f.app.updateByHand(changed, for: small)
            await f.app.flushSaves()
            #expect(f.app.settingsSaveError != nil)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.root.path)
            await f.app.flushSaves()
            #expect(f.app.settingsSaveError == nil, "the failed change is retried and now written")
            #expect(await f.settings.settings(for: small.id, info: small.info) == f.app.modelSettings(for: small))
            #expect(await f.settings.settings(for: small.id, info: small.info).contextLength == 4096)
        }
    }

    @Test func unreadableChatFilesAreCountedForTheSidebar() async throws {
        try await withFixture { f in
            let dir = f.root.appendingPathComponent("chats")
            try Data("garbage".utf8).write(to: dir.appendingPathComponent("\(UUID().uuidString).json"))
            let app = AppModel(engine: f.engine, catalog: f.catalog, chats: ChatStore(directory: dir), settings: f.settings,
                               budget: AppFixture.budget, permissions: f.permissions, dataDirectory: f.scratchData(), secrets: f.secrets)
            await app.refreshChatList()
            #expect(app.unreadableChatCount == 1)
            #expect(SidebarView.unreadableText(1) == "1 chat couldn't be read \u{2014} kept on disk")
            #expect(SidebarView.unreadableText(3) == "3 chats couldn't be read \u{2014} kept on disk")
        }
    }

    @Test func theRecordsModelIsTheOneThatAnswered() async throws {
        try await withFixture(budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small), medium = try f.model(AppFixture.medium)
            await f.app.select(model: small)
            let session = try #require(f.app.current)
            await f.send("one")
            await f.app.select(model: medium)
            // Hold the engine, so medium cannot have started to answer when the file is read.
            let other = EngineTurnLine.Holder(id: UUID(), label: "Chat", isChat: true)
            #expect(await f.app.turnLine.take(other))
            session.send("two")                       // user block saved at once, before medium has answered
            await f.app.flushSaves()
            #expect(try await f.chats.load(session.id).modelID == small.id)
            f.app.turnLine.release(other.id)
            _ = await waitUntil { !session.isGenerating }
            await f.app.flushSaves()
            #expect(try await f.chats.load(session.id).modelID == medium.id)
            // Reopening does not switch models.
            await f.app.open(session.id)
        }
    }

    @Test func partOfASplitModelMissingShowsWhyAndCannotBeChosen() async throws {
        try await withFixture(withModels: false) { f in
            let entry = ModelEntry(id: "folder:/x/big-00001-of-00002.gguf", displayName: "Big", source: .folder,
                                   fileURL: URL(fileURLWithPath: "/x/big-00001-of-00002.gguf"), unavailableReason: "Missing part 2 of 2")
            let row = f.app.row(for: entry)
            #expect(row.disabledReason == "Missing part 2 of 2")
            #expect(row.badge == .offline)
            #expect(f.app.verdict(for: entry) == nil)
        }
    }

    @Test func emptyPickerNamesTheFoldersItLookedIn() async throws {
        try await withFixture(withModels: false) { f in
            #expect(f.app.scannedFolderLabels == [f.modelsDirectory.path])
            let text = ModelPickerView.emptyDetail(folders: ["~/.lmstudio/models", "~/.hermes/models", "~/.ollama/models"])
            #expect(text == "Looked in: ~/.lmstudio/models, ~/.hermes/models, ~/.ollama/models. Models on a disconnected drive show as offline.")
            let home = FileManager.default.homeDirectoryForCurrentUser
            let standard = ModelCatalog(roots: .standard(home: home), cacheFile: f.root.appendingPathComponent("c.json"))
            let app = AppModel(engine: f.engine, catalog: standard, chats: f.chats, settings: f.settings, budget: AppFixture.budget,
                               permissions: f.permissions, dataDirectory: f.scratchData(), secrets: f.secrets)
            #expect(app.scannedFolderLabels == ["~/.lmstudio/models", "~/.hermes/models", "~/.ollama/models", "~/.cache/huggingface/hub"])
        }
    }

    @Test func openingThePickerRechecksTheBudget() async throws {
        try await withFixture { f in
            var calls = 0
            let app = AppModel(engine: f.engine, catalog: f.catalog, chats: f.chats, settings: f.settings,
                               budget: AppFixture.budget, budgetProvider: { calls += 1; return AppFixture.budget },
                               permissions: f.permissions, dataDirectory: f.scratchData(), secrets: f.secrets)
            app.pickerOpen = true
            app.pickerOpen = true
            #expect(calls == 1)
            app.pickerOpen = false
            app.pickerOpen = true
            #expect(calls == 2)
        }
    }

    @Test func changedLoadSettingsReloadTheLoadedModelWhenChosenAgain() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            await f.app.select(model: small)
            await f.app.select(model: small)
            #expect(f.app.loadHistory == [small.id], "unchanged params: no reload")
            var changed = f.app.modelSettings(for: small)
            changed.contextLength = 4096
            f.app.updateByHand(changed, for: small)
            await f.app.select(model: small)
            #expect(f.app.loadHistory == [small.id, small.id])
            let status = try await f.engine.status()
            #expect(status.loadedModelPath == small.fileURL.path)
            // Sampling and the system prompt are not load params.
            changed.systemPrompt = "x"
            f.app.updateByHand(changed, for: small)
            await f.app.select(model: small)
            #expect(f.app.loadHistory.count == 2)
        }
    }

    @Test func stopDuringALoadCancelsTheReplyAndShowsStopping() async throws {
        try await withFixture(script: ["tokens": ["x", "y"], "delayMs": 1, "loadDelayMs": 400]) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            let session = try #require(f.app.current)
            // Choose the model but let the reply be the one that waits for the load.
            let selecting = Task { await f.app.select(model: small) }
            #expect(await waitUntil { f.app.loadState == .loading(AppFixture.small) })
            session.send("hello")
            session.stop()
            #expect(session.isStopping)
            #expect(session.isGenerating)
            _ = await waitUntil(timeout: .seconds(15)) { !session.isGenerating }
            await selecting.value
            #expect(!session.isStopping)
            let sawReply = session.log.blocks.contains { if case .assistantText = $0 { true } else { false } }
            #expect(!sawReply, "no generate was sent after the load")
            #expect(session.log.blocks.contains { if case .notice(_, .info, "Stopped.") = $0 { true } else { false } })
        }
    }

    @Test func quitIsBoundedWhenTheHelperIgnoresCancel() async throws {
        #expect(AppModel.replyStopLimit <= .seconds(3))
        var script = Self.slow
        // A reply of over 100 s: a quit that waited for it can't come in under the 12 s below, however busy the Mac is.
        script["delayMs"] = 25
        script["tokens"] = (0..<4000).map { $0 % 2 == 0 ? "tok " : "tik " }
        script["ignoreCancel"] = true
        try await withFixture(script: script) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.send("hang on")
            #expect(await waitUntil { session.log.blocks.contains { if case .assistantText = $0 { true } else { false } } })
            let started = ContinuousClock.now
            await f.app.shutdown()
            // Only that the limit is used at all: its length is checked above, and a busy Mac adds seconds.
            #expect(ContinuousClock.now - started < .seconds(12))
            #expect(!session.isGenerating)
            let record = try await f.chats.load(session.id)
            #expect(record.blocks.first == .user(id: "u1", text: "hang on"))
            #expect(assistantText(record)?.hasPrefix("tok") == true)
            // At 4 characters each 25 ms, this is 12 s of the reply.
            #expect((assistantText(record)?.count ?? .max) < 2000, "the reply was cut off, not waited for")
            #expect(await f.engine.state != .ready, "the helper process is gone")
        }
    }
}
