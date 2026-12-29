@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

private func callText(_ name: String, _ n: Int = 1) -> String {
    "<tool_call>\n{\"name\":\"\(name)\",\"arguments\":{\"n\":\(n)}}\n</tool_call>"
}

/// One line of the fake engine's `recordNotesTo`.
private struct Note: Decodable {
    struct Params: Decodable {
        var chatID: String?
        var prefillOnly: Bool?
        var on: Bool?
        var savedChats: SavedChatsParams?
    }
    var method: String
    var params: Params?
}

/// The files the fake engine records into.
private struct Records {
    let folder: URL

    init() throws {
        folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-saved-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func script(_ extra: [String: Any] = [:]) -> [String: Any] {
        var script: [String: Any] = ["tokens": ["Hello", " world"], "delayMs": 1,
                                     "recordNotesTo": folder.appendingPathComponent("notes.jsonl").path,
                                     "recordParamsTo": folder.appendingPathComponent("params.jsonl").path]
        for (key, value) in extra { script[key] = value }
        return script
    }

    private func lines<T: Decodable>(_ name: String, as type: T.Type) -> [T] {
        guard let text = try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(T.self, from: Data($0.utf8)) }
    }

    var notes: [Note] { lines("notes.jsonl", as: Note.self) }
    var methods: [String] { notes.map(\.method) }
    var params: [GenerateParams] { lines("params.jsonl", as: GenerateParams.self) }
    func count(_ method: String) -> Int { methods.filter { $0 == method }.count }
    var loads: [Note] { notes.filter { $0.method == EngineMethod.load } }
}

@MainActor
private func withRecords(_ extra: [String: Any] = [:], tools: ToolRegistry? = nil, mlx: Bool = false,
                         model: String? = AppFixture.small,
                         _ body: (AppFixture, Records) async throws -> Void) async throws {
    let records = try Records()
    defer { records.remove() }
    try await withFixture(script: records.script(extra), tools: tools, mlxModels: mlx, mlxEngine: mlx) { f in
        await f.app.refreshModels()
        if let model { await f.app.select(model: try f.model(model)) }
        f.app.current?.permissionLevel = .fullAccess
        try await body(f, records)
    }
}

private var readTool: ToolRegistry {
    ToolRegistry(tools: [StubTool(name: "read_file", group: .files, readOnly: true)])
}

@MainActor
private func savedStore(_ app: AppModel) -> SavedChatStore {
    SavedChatStore(folder: BismuthPaths.savedChatsDirectory(environment: ["BISMUTH_DATA_DIR": app.dataDirectory.path]),
                   limitBytes: 5_000_000_000, freeDisk: { 100_000_000_000 })
}

/// Puts a save of `chat` on disk, as the helper would.
@MainActor
private func writeSave(_ f: AppFixture, chat: UUID) throws {
    let key = try SaveKey.make(model: f.modelsDirectory.appendingPathComponent("small.gguf"), kvCache: .f16, build: "fake",
                               drafter: nil, projector: nil, contextLength: nil)
    let point = SavedPoint(itemsHash: String(repeating: "a", count: 64), positions: 1, pieces: [], layout: Data(), drafterState: [])
    let save = PendingSave(point: point, ranges: [], tail: Data(repeating: 1, count: 1_000), fixed: Data([1]), drafterTail: nil,
                           cut: { _ in (Data(), nil) })
    try savedStore(f.app).save(save, chat: chat, key: key)
}

@MainActor
@Suite struct SavedChatsAppTests {
    // MARK: The switch

    @Test func theSwitchIsOnWhenNeverSavedAndStaysOff() async throws {
        let records = try Records()
        defer { records.remove() }
        let file = records.folder.appendingPathComponent("settings.json")
        #expect(await SettingsStore(file: file).keepReadChats)
        try await SettingsStore(file: file).setKeepReadChats(false)
        #expect(await SettingsStore(file: file).keepReadChats == false)
    }

    @Test func aRelaunchKeepsTheSwitchOff() async throws {
        try await withRecords(model: nil) { f, _ in
            await f.app.setKeepReadChats(false).value
            let again = f.relaunch()
            await again.start()
            #expect(!again.keepReadChats)
        }
    }

    @Test func aGGUFLoadNamesTheFolderAndTheLimit() async throws {
        try await withRecords { f, records in
            let sent = try #require(records.loads.last?.params?.savedChats)
            #expect(sent.folder == f.app.dataDirectory.appendingPathComponent("SavedChats").path)
            #expect(sent.limitBytes == 5_000_000_000)
        }
    }

    // MARK: Chat ids

    @Test func chatRepliesCarryTheirChatID() async throws {
        try await withRecords(["replies": [[callText("read_file")], ["done"]], "reportPromptTokens": [3_000, 3_200]],
                              tools: readTool) { f, records in
            let session = try #require(f.app.current)
            session.send("go")
            #expect(await waitUntil { records.params.contains { $0.prefillOnly == true } })
            #expect(records.params.count == 3)
            #expect(records.params.allSatisfy { $0.chatID == session.id })
        }
    }

    @Test func summariesCarryNoChatID() async throws {
        let replies = (1...4).map { ["Reading the notes.\n" + callText("read_file", $0)] } + [["All done."]]
        let tool = StubTool(name: "read_file", group: .files, readOnly: true, answer: String(repeating: "notes ", count: 630))
        try await withRecords(["replies": replies, "summaryTokens": ["The notes were read."]],
                              tools: ToolRegistry(tools: [tool]), model: nil) { f, records in
            let small = try f.model(AppFixture.small)
            var settings = f.app.modelSettings(for: small)
            settings.contextLength = 4_096
            f.app.updateByHand(settings, for: small)
            await f.app.select(model: small)
            let session = try #require(f.app.current)
            await f.send("go")
            let summaries = records.params.filter { $0.messages.first?.content.hasPrefix("You summarise earlier work") == true }
            #expect(!summaries.isEmpty)
            #expect(summaries.allSatisfy { $0.chatID == nil })
            let steps = records.params.filter { $0.messages.first?.content.hasPrefix("You summarise earlier work") != true }
            #expect(steps.count >= 5)
            #expect(steps.allSatisfy { $0.chatID == session.id })
        }
    }

    @Test func theModelServerSendsNoChatID() async throws {
        try await withRecords { f, records in
            let host = ServeHost(app: f.app, port: 0, requiredKey: nil)
            let port = try await host.start()
            defer { host.stop() }
            let client = try #require(ServeTestClient(port: port))
            let body = #"{"model":"small-model","stream":true,"messages":[{"role":"user","content":"hi"}]}"#
            client.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: body))
            _ = try #require(await client.read(until: "data: [DONE]"))
            #expect(records.params.count == 1)
            #expect(records.params.allSatisfy { $0.chatID == nil })
            #expect(records.count(EngineMethod.turnEnded) == 0)
        }
    }

    // MARK: The turn is over

    @Test func turnEndedComesOnceAfterTheLastToolStep() async throws {
        try await withRecords(["replies": [[callText("read_file", 1)], [callText("read_file", 2)], ["done"]]],
                              tools: readTool) { f, records in
            let session = try #require(f.app.current)
            await f.send("go")
            #expect(await waitUntil { records.count(EngineMethod.turnEnded) == 1 })
            try await Task.sleep(for: .milliseconds(200))
            #expect(records.methods.filter { $0 == EngineMethod.generate || $0 == EngineMethod.turnEnded }
                    == [EngineMethod.generate, EngineMethod.generate, EngineMethod.generate, EngineMethod.turnEnded])
            #expect(records.notes.last { $0.method == EngineMethod.turnEnded }?.params?.chatID == session.id.uuidString)
        }
    }

    @Test func aStoppedReplyEndsTheTurnToo() async throws {
        try await withRecords(["tokens": (0..<400).map { "t\($0) " }, "delayMs": 10]) { f, records in
            let session = try #require(f.app.current)
            session.send("go")
            #expect(await waitUntil { records.count(EngineMethod.generate) == 1 })
            session.stop()
            #expect(await waitUntil { records.count(EngineMethod.turnEnded) == 1 })
            try await Task.sleep(for: .milliseconds(200))
            #expect(records.count(EngineMethod.turnEnded) == 1)
        }
    }

    @Test func aQueuedMessageKeepsTheTurnOpen() async throws {
        try await withRecords(["tokens": ["a", "b", "c", "d"], "delayMs": 40]) { f, records in
            let session = try #require(f.app.current)
            session.send("go")
            _ = session.submit("and then this", images: [], by: .window)
            #expect(await waitUntil { records.count(EngineMethod.generate) == 2 && !session.isGenerating })
            #expect(await waitUntil { records.count(EngineMethod.turnEnded) == 1 })
            try await Task.sleep(for: .milliseconds(200))
            #expect(records.methods.suffix(2) == [EngineMethod.turnEnded, "\(EngineMethod.turnEnded) answered"])
            #expect(records.count(EngineMethod.turnEnded) == 1)
        }
    }

    @Test func turnEndedWaitsForTheReadAhead() async throws {
        try await withRecords(["replies": [[callText("read_file")], ["done"]], "reportPromptTokens": [3_000, 3_200],
                               "prefillMs": 500], tools: readTool) { f, records in
            await f.send("go")
            #expect(await waitUntil { records.count(EngineMethod.turnEnded) == 1 })
            let methods = records.methods
            let read = try #require(records.notes.firstIndex { $0.params?.prefillOnly == true })
            #expect(Array(methods[read...].prefix(3))
                    == [EngineMethod.generate, "\(EngineMethod.generate) answered", EngineMethod.turnEnded])
        }
    }

    @Test func aReadAheadCutByTheNextMessageEndsItsTurnFirst() async throws {
        try await withRecords(["replies": [[callText("read_file")], ["done"]], "reportPromptTokens": [3_000, 3_200],
                               "prefillMs": 600_000], tools: readTool) { f, records in
            let session = try #require(f.app.current)
            session.send("go")
            #expect(await waitUntil { records.notes.contains { $0.params?.prefillOnly == true } })
            #expect(records.count(EngineMethod.turnEnded) == 0)
            session.send("next")
            #expect(await waitUntil { records.params.count == 4 && !session.isGenerating })
            let read = try #require(records.notes.firstIndex { $0.params?.prefillOnly == true })
            let next = try #require(records.notes.indices.first { $0 > read && records.notes[$0].method == EngineMethod.generate })
            #expect(records.methods[..<next].filter { $0 == EngineMethod.turnEnded }.count == 1)
            f.app.stopReadAhead()
        }
    }

    @Test func aChatDeletedDuringItsReadAheadGetsNoTurnEnded() async throws {
        try await withRecords(["replies": [[callText("read_file")], ["done"]], "reportPromptTokens": [3_000, 3_200],
                               "prefillMs": 700], tools: readTool) { f, records in
            let id = try #require(f.app.current?.id)
            f.app.current?.send("go")
            #expect(await waitUntil { records.notes.contains { $0.params?.prefillOnly == true } })
            try writeSave(f, chat: id)
            await f.app.delete(id)
            #expect(await waitUntil { !f.app.readAheadRunning })
            try await Task.sleep(for: .milliseconds(200))
            #expect(records.count(EngineMethod.turnEnded) == 0)
            #expect(records.count(EngineMethod.forget) == 1)
            #expect(savedStore(f.app).bytesUsed() == 0)
        }
    }

    @Test func aModelSwitchDuringAReplyEndsTheTurnBeforeTheUnload() async throws {
        try await withRecords(["tokens": (0..<400).map { "t\($0) " }, "delayMs": 10]) { f, records in
            try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("other.gguf"), name: "Other Model")
            await f.app.refreshModels()
            let session = try #require(f.app.current)
            session.send("go")
            #expect(await waitUntil { records.count(EngineMethod.generate) == 1 })
            await f.app.select(model: try f.model("Other Model"))
            #expect(records.count(EngineMethod.turnEnded) == 1)
            let ended = try #require(records.methods.firstIndex(of: EngineMethod.turnEnded))
            let unload = try #require(records.methods.firstIndex(of: EngineMethod.unload))
            #expect(ended < unload)
        }
    }

    // MARK: Stopping the helper

    @Test func stopSavesFirst() async throws {
        let records = try Records()
        defer { records.remove() }
        let client = try engineClient(records, ["noteDelayMs": 300])
        _ = try await client.start()
        let pid = try #require(await client.processID)
        await client.stop()
        // The answer came before the helper went.
        #expect(records.methods == [EngineMethod.flush, "\(EngineMethod.flush) answered"])
        #expect(kill(pid, 0) != 0)
    }

    @Test func aHungHelperIsStoppedAfterFiveSeconds() async throws {
        let records = try Records()
        defer { records.remove() }
        let client = try engineClient(records, ["noteDelayMs": 600_000])
        _ = try await client.start()
        let pid = try #require(await client.processID)
        let start = ContinuousClock.now
        await client.stop()
        let took = start.duration(to: .now)
        #expect(took >= .seconds(4.5))
        #expect(took < .seconds(60))
        #expect(records.methods == [EngineMethod.flush])
        #expect(kill(pid, 0) != 0)
    }

    @Test func anMLXHelperGetsNoFlush() async throws {
        let records = try Records()
        defer { records.remove() }
        let client = try engineClient(records)
        let link = records.folder.appendingPathComponent("bismuth-engine-mlx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: client.defaultExecutable)
        await client.setExecutable(link)
        _ = try await client.start()
        await client.turnEnded(chatID: UUID())
        await client.forget(chatID: UUID())
        await client.setSaving(false)
        await client.stop()
        #expect(records.methods.isEmpty)
    }

    @Test func changingToTheOtherHelperSavesFirst() async throws {
        try await withRecords(mlx: true) { f, records in
            await f.app.select(model: try f.model(AppFixture.tinyMLX))
            let methods = records.methods
            let flushed = try #require(methods.firstIndex(of: "\(EngineMethod.flush) answered"))
            let mlxLoad = try #require(methods.lastIndex(of: EngineMethod.load))
            #expect(flushed < mlxLoad)
            #expect(records.loads.last?.params?.savedChats == nil, "the MLX engine keeps no chats")
        }
    }

    @Test func quittingSavesFirst() async throws {
        try await withRecords { f, records in
            await f.send("go")
            await f.app.shutdown()
            #expect(records.count("\(EngineMethod.flush) answered") == 1)
            #expect(await f.engine.processID == nil)
        }
    }

    @Test func aCrashedHelperGetsNoFlush() async throws {
        try await withRecords(["crashAfter": 1]) { f, records in
            await f.send("go")
            await f.app.shutdown()
            #expect(records.count(EngineMethod.flush) == 0)
        }
    }

    private func engineClient(_ records: Records, _ extra: [String: Any] = [:]) throws -> EngineClient {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: records.script(extra)), as: UTF8.self)
        return EngineClient(executable: try fakeEngineURL(), environment: ["BISMUTH_FAKE_SCRIPT": text])
    }

    // MARK: Deleting a chat

    @Test func deletingAChatForgetsThenDeletes() async throws {
        try await withRecords(["noteDelayMs": 700]) { f, records in
            await f.send("go")
            let id = try #require(f.app.current?.id)
            try writeSave(f, chat: id)
            let store = savedStore(f.app)
            let deleting = Task { await f.app.delete(id) }
            #expect(await waitUntil { records.count(EngineMethod.forget) == 1 })
            #expect(store.bytesUsed() > 0, "the files stay until the helper has dropped the chat")
            await deleting.value
            #expect(store.bytesUsed() == 0)
            #expect(records.notes.first { $0.method == EngineMethod.forget }?.params?.chatID == id.uuidString)
        }
    }

    @Test func withoutARunningHelperOnlyTheFilesAreDeleted() async throws {
        try await withRecords(model: nil) { f, records in
            let id = UUID()
            try writeSave(f, chat: id)
            await f.app.delete(id)
            #expect(savedStore(f.app).bytesUsed() == 0)
            #expect(records.methods.isEmpty)
        }
    }

    @Test func aHungHelperDoesNotKeepTheFiles() async throws {
        try await withRecords(["noteDelayMs": 600_000]) { f, _ in
            let id = UUID()
            try writeSave(f, chat: id)
            let start = ContinuousClock.now
            await f.app.delete(id)
            #expect(start.duration(to: .now) < .seconds(30))
            #expect(savedStore(f.app).bytesUsed() == 0)
        }
    }

    @Test func aReplyThatNeverEndsDoesNotKeepTheFiles() async throws {
        // The fake answers neither the reply nor its cancel for ten minutes.
        try await withRecords(["delayMs": 600_000, "ignoreCancel": true]) { f, records in
            let session = try #require(f.app.current)
            session.send("go")
            #expect(await waitUntil { records.count(EngineMethod.generate) == 1 })
            try writeSave(f, chat: session.id)
            let deleting = Task { await f.app.delete(session.id) }
            #expect(await waitUntil { savedStore(f.app).bytesUsed() == 0 })
            await f.app.shutdown()   // ends the hung helper, and with it the reply the delete waits for
            await deleting.value
        }
    }

    @Test func aCrashedHelperDoesNotKeepTheFiles() async throws {
        try await withRecords(["crashAfter": 1]) { f, records in
            await f.send("go")
            let id = try #require(f.app.current?.id)
            try writeSave(f, chat: id)
            await f.app.delete(id)
            #expect(savedStore(f.app).bytesUsed() == 0)
            #expect(records.count(EngineMethod.forget) == 0)
        }
    }

    @Test func theRowGoesBeforeAHungHelperAnswers() async throws {
        try await withRecords(["noteDelayMs": 600_000]) { f, _ in
            await f.send("go")
            let id = try #require(f.app.current?.id)
            try writeSave(f, chat: id)
            let deleting = Task { await f.app.delete(id) }
            #expect(await waitUntil { !f.app.chatList.contains { $0.id == id } })
            #expect(savedStore(f.app).bytesUsed() > 0, "the row did not wait for the helper")
            await deleting.value
            #expect(savedStore(f.app).bytesUsed() == 0)
        }
    }

    @Test func quittingWaitsForADeleteUnderWay() async throws {
        try await withRecords(model: nil) { f, _ in
            let id = UUID()
            try writeSave(f, chat: id)
            // The store's lock held, so the delete cannot finish.
            let folder = BismuthPaths.savedChatsDirectory(environment: ["BISMUTH_DATA_DIR": f.app.dataDirectory.path])
            let lock = open(folder.appendingPathComponent("lock").path, O_CREAT | O_RDWR, 0o600)
            try #require(lock >= 0 && flock(lock, LOCK_EX) == 0)
            let deleting = Task { await f.app.delete(id) }
            try await Task.sleep(for: .milliseconds(100))
            var quit = false
            let quitting = Task {
                await f.app.shutdown()
                quit = true
            }
            try await Task.sleep(for: .milliseconds(800))
            #expect(!quit)
            close(lock)
            await quitting.value
            #expect(savedStore(f.app).bytesUsed() == 0)
            await deleting.value
        }
    }

    // MARK: Off and Clear

    @Test func turningItOffDeletesEverySave() async throws {
        try await withRecords(["noteDelayMs": 700]) { f, records in
            try writeSave(f, chat: UUID())
            let store = savedStore(f.app)
            let off = f.app.setKeepReadChats(false)
            #expect(!f.app.keepReadChats, "the switch moves at once")
            #expect(await waitUntil { records.count(EngineMethod.saving) == 1 })
            #expect(store.bytesUsed() > 0, "the helper stops saving before the files go")
            await off.value
            #expect(store.bytesUsed() == 0)
            #expect(f.app.savedChatsBytes == 0)
            #expect(records.notes.first { $0.method == EngineMethod.saving }?.params?.on == false)

            // No reload: choosing the loaded model again does nothing.
            let small = try f.model(AppFixture.small)
            await f.app.select(model: small)
            #expect(records.loads.count == 1)
            #expect(records.count(EngineMethod.unload) == 0)

            // The next load has no folder to save to.
            var settings = f.app.modelSettings(for: small)
            settings.contextLength = 16_384
            f.app.updateByHand(settings, for: small)
            await f.app.select(model: small)
            #expect(records.loads.count == 2)
            #expect(records.loads.last?.params != nil)
            #expect(records.loads.last?.params?.savedChats == nil)
        }
    }

    @Test func turningItOnTellsTheHelperToGoOn() async throws {
        try await withRecords { f, records in
            await f.app.setKeepReadChats(false).value
            await f.app.setKeepReadChats(true).value
            #expect(records.notes.filter { $0.method == EngineMethod.saving }.map { $0.params?.on } == [false, true])
            #expect(records.loads.count == 1)
        }
    }

    @Test func switchingOffDuringALoadReachesThatLoad() async throws {
        // The load is answered only once this file is there, so the switch surely moves while it runs.
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-load-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: gate) }
        try await withRecords(["loadGate": gate.path], model: nil) { f, records in
            let small = try f.model(AppFixture.small)
            let loading = Task { await f.app.select(model: small) }
            #expect(await waitUntil(timeout: .seconds(60)) { records.loads.count == 1 })
            await f.app.setKeepReadChats(false).value
            #expect(records.count(EngineMethod.saving) == 1, "the loading helper was told")
            #expect(FileManager.default.createFile(atPath: gate.path, contents: nil))
            await loading.value
            // Told again once the load was answered, and the last word is off.
            #expect(records.notes.filter { $0.method == EngineMethod.saving }.map { $0.params?.on } == [false, false])
            #expect(records.methods.first == EngineMethod.load)
        }
    }

    @Test func switchingOnGivesAModelLoadedWhileOffTheFolder() async throws {
        try await withRecords(model: nil) { f, records in
            await f.app.setKeepReadChats(false).value
            await f.app.select(model: try f.model(AppFixture.small))
            #expect(records.loads.count == 1)
            #expect(records.loads.last?.params?.savedChats == nil)
            #expect(records.count(EngineMethod.saving) == 0)
            await f.app.setKeepReadChats(true).value
            let sent = records.notes.filter { $0.method == EngineMethod.saving }
            #expect(sent.map { $0.params?.on } == [true])
            #expect(sent.first?.params?.savedChats
                    == SavedChatsParams(folder: f.app.dataDirectory.appendingPathComponent("SavedChats").path,
                                        limitBytes: 5_000_000_000))
            await f.app.select(model: try f.model(AppFixture.small))
            #expect(records.loads.count == 1, "no reload")
            #expect(records.count(EngineMethod.unload) == 0)
        }
    }

    @Test func switchingOnDuringALoadReachesThatLoad() async throws {
        try await withRecords(["loadDelayMs": 800], model: nil) { f, records in
            await f.app.setKeepReadChats(false).value
            let small = try f.model(AppFixture.small)
            let loading = Task { await f.app.select(model: small) }
            #expect(await waitUntil { records.loads.count == 1 })
            await f.app.setKeepReadChats(true).value
            await loading.value
            // Once while the load ran, which the helper may drop, and once after it.
            #expect(await waitUntil { records.count("\(EngineMethod.saving) answered") == 2 })
            let sent = records.notes.filter { $0.method == EngineMethod.saving }
            #expect(sent.map { $0.params?.on } == [true, true])
            #expect(sent.allSatisfy { $0.params?.savedChats != nil })
        }
    }

    @Test func quickFlipsEndInTheLastPosition() async throws {
        try await withRecords(["noteDelayMs": 300]) { f, records in
            for last in [true, false] {
                try writeSave(f, chat: UUID())
                var work: Task<Void, Never>?
                for on in [false, true, false, last] { work = f.app.setKeepReadChats(on) }
                await work?.value
                #expect(f.app.keepReadChats == last)
                #expect(savedStore(f.app).bytesUsed() == 0, "a superseded off still deletes")
                #expect(records.notes.last { $0.method == EngineMethod.saving }?.params?.on == last)
            }
            // The flips in between are not sent one by one.
            #expect(records.count(EngineMethod.saving) <= 3)
        }
    }

    @Test(arguments: [true, false])
    func quittingAfterFlipsWithAHungHelperStaysBounded(endsOn: Bool) async throws {
        try await withRecords(["noteDelayMs": 600_000]) { f, _ in
            try writeSave(f, chat: UUID())
            for on in [false, true, false, endsOn] { f.app.setKeepReadChats(on) }
            let start = ContinuousClock.now
            await f.app.shutdown()
            // The helper answers after 600 s: this only says quitting doesn't wait for it. A loaded machine takes many
            // times the 5 s limit.
            #expect(start.duration(to: .now) < .seconds(60))
            #expect(savedStore(f.app).bytesUsed() == 0)
        }
    }

    @Test func aLaunchWithTheSwitchOffDeletesWhatWasLeft() async throws {
        try await withRecords(model: nil) { f, _ in
            try await f.settings.setKeepReadChats(false)
            try writeSave(f, chat: UUID())
            let again = f.relaunch()
            await again.start()
            #expect(await waitUntil { savedStore(f.app).bytesUsed() == 0 })
            await again.shutdown()
        }
    }

    @Test func clearKeepsTheSwitchOn() async throws {
        try await withRecords { f, records in
            try writeSave(f, chat: UUID())
            await f.app.refreshSavedChatsBytes()
            #expect(f.app.savedChatsBytes > 1_000)
            await f.app.clearSavedChats()
            #expect(f.app.savedChatsBytes == 0)
            #expect(savedStore(f.app).bytesUsed() == 0)
            #expect(f.app.keepReadChats)
            #expect(records.count(EngineMethod.saving) == 0)
        }
    }

    // MARK: Leftovers

    /// What a helper killed in the middle of a write leaves in a key's folder.
    private func writeStray(_ f: AppFixture) throws -> URL {
        let folder = BismuthPaths.savedChatsDirectory(environment: ["BISMUTH_DATA_DIR": f.app.dataDirectory.path])
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.count == 64 })
        let stray = folder.appendingPathComponent("\(name)/tmp-\(UUID().uuidString)")
        try Data(count: 100).write(to: stray)
        return stray
    }

    @Test func aLaunchSweepsWhatAKilledHelperLeft() async throws {
        try await withRecords(model: nil) { f, _ in
            try writeSave(f, chat: UUID())
            let stray = try writeStray(f)
            let again = f.relaunch()
            await again.start()
            #expect(await waitUntil { !FileManager.default.fileExists(atPath: stray.path) })
            await again.shutdown()
        }
    }

    @Test func aQuitSweepsWhatAKilledHelperLeft() async throws {
        try await withRecords(model: nil) { f, _ in
            try writeSave(f, chat: UUID())
            let stray = try writeStray(f)
            await f.app.shutdown()
            #expect(!FileManager.default.fileExists(atPath: stray.path))
            #expect(savedStore(f.app).bytesUsed() > 0)
        }
    }

    @Test func aHeldFolderDoesNotKeepTheQuit() async throws {
        try await withRecords(model: nil) { f, _ in
            try writeSave(f, chat: UUID())
            let stray = try writeStray(f)
            let folder = BismuthPaths.savedChatsDirectory(environment: ["BISMUTH_DATA_DIR": f.app.dataDirectory.path])
            let lock = open(folder.appendingPathComponent("lock").path, O_CREAT | O_RDWR, 0o600)
            try #require(lock >= 0 && flock(lock, LOCK_EX) == 0)
            await f.app.shutdown()
            #expect(FileManager.default.fileExists(atPath: stray.path))
            close(lock)
            // The sweep left waiting finishes before the folder goes.
            #expect(await waitUntil { !FileManager.default.fileExists(atPath: stray.path) })
        }
    }

    @Test func savesOfChatsThatAreGoneAreDropped() async throws {
        try await withRecords { f, _ in
            await f.send("go")
            let saved = try #require(f.app.current?.id)
            await f.app.flushSaves()
            f.app.newChat()
            let open = try #require(f.app.current?.id)
            let gone = UUID()
            for id in [saved, open, gone] { try writeSave(f, chat: id) }
            let store = savedStore(f.app)
            let key = try SaveKey.make(model: f.modelsDirectory.appendingPathComponent("small.gguf"), kvCache: .f16,
                                       build: "fake", drafter: nil, projector: nil, contextLength: nil)
            // One made just now stays, whatever the list says.
            await f.app.sweepSavedChats()
            #expect(store.hasSave(chat: gone, key: key))
            await f.app.sweepSavedChats(recentWindow: -1)
            #expect(!store.hasSave(chat: gone, key: key))
            #expect(store.hasSave(chat: saved, key: key))
            #expect(store.hasSave(chat: open, key: key))
        }
    }

    @Test func aChatListThatCantBeReadDropsNoSave() async throws {
        try await withRecords(model: nil) { f, _ in
            let id = UUID()
            try writeSave(f, chat: id)
            let folder = f.root.appendingPathComponent("chats")  // the fixture's
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            #expect(await f.app.savedOrOpenChatIDs() == nil)
            await f.app.sweepSavedChats(recentWindow: -1)
            #expect(savedStore(f.app).bytesUsed() > 0)
        }
    }

    // MARK: Settings

    @Test func theUsageLineIsInGigabytes() {
        #expect(ModelsSettingsView.usageText(2_300_000_000) == "Using 2.3 GB")
        #expect(ModelsSettingsView.usageText(0) == "Using 0.0 GB")
    }

    @Test func theModelsTabHasTheSwitchAndClear() async throws {
        try await withRecords(model: nil) { f, _ in
            try writeSave(f, chat: UUID())
            let w = try TestWindow(size: Size(width: Pixels(600), height: Pixels(1000))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            w.tick()
            w.tick()
            @MainActor func text(_ id: String) -> String? {
                guard let element = try? w.element(identifier: id) else { return nil }
                return element.value ?? element.label
            }
            try await w.runUntil { (try? w.element(identifier: "settings.tab.models")) != nil }
            try w.click(w.element(identifier: "settings.tab.models"))
            try await w.runUntil { (try? w.element(identifier: "saved-chats-clear")) != nil }
            #expect((try w.element(identifier: "saved-chats-toggle")).hint == "With GGUF models, going back to a chat can start faster. Uses up to 5 GB. "
                    + "Turning this off deletes what is kept.")
            // The size is read when the tab opens.
            try await w.runUntil { f.app.savedChatsBytes > 0 }
            #expect(text("saved-chats-usage") == "Using 0.0 GB")
            try w.click(w.element(identifier: "saved-chats-clear"))
            try await w.runUntil { f.app.savedChatsBytes == 0 }
            #expect(f.app.keepReadChats)
            try w.click(w.element(identifier: "saved-chats-toggle"))
            try await w.runUntil { !f.app.keepReadChats }
        }
    }
}
