import BismuthCore
import CryptoKit
@testable import BismuthKit
import Foundation
import Testing

/// Records what would have gone to APNs.
private final class RecordingTransport: PushTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var captured: [URLRequest] = []
    var count: Int { lock.withLock { captured.count } }
    func send(_ request: URLRequest) async throws -> (Int, Data) {
        lock.withLock { captured.append(request) }
        return (200, Data())
    }
}

@MainActor
@Suite struct ChatQueueTests {
    /// A slow reply (about 0.4 s of streaming) so a test can act while it runs.
    private static let slow: [String: Any] = ["tokens": ["a", "b", "c", "d", "e", "f", "g", "h"], "delayMs": 50]

    private func start(_ f: AppFixture, text: String = "first") async throws -> ChatSession {
        await f.app.refreshModels()
        await f.app.select(model: try f.model(AppFixture.small))
        let session = try #require(f.app.current)
        session.send(text)
        #expect(await waitUntil { session.isGenerating })
        return session
    }

    private func userTexts(_ session: ChatSession) -> [String] {
        session.log.blocks.compactMap { if case .user(_, let text, _) = $0 { text } else { nil } }
    }

    private func settle(_ session: ChatSession, users: Int) async {
        _ = await waitUntil(timeout: .seconds(20)) { !session.isGenerating && userTexts(session).count >= users }
    }

    private func attachment(_ f: AppFixture, chat: UUID) throws -> ImageAttachment {
        let file = try f.app.attachmentStore.save(Data([1, 2, 3]), ext: "png", chatID: chat)
        return ImageAttachment(name: "i.png", file: file, pixelWidth: 10, pixelHeight: 10, byteCount: 3)
    }

    @Test func submitWhileRunningQueues() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            let blocks = session.log.blocks.count
            #expect(session.submit("later", images: []) == .queued("q1"))
            #expect(session.log.blocks.count == blocks)
            #expect(session.queue.items.map(\.text) == ["later"])
            session.stop()
            await settle(session, users: 2)
        }
    }

    @Test func queueSendsAsOneMessageWhenReplyEnds() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            _ = session.submit("a", images: [])
            _ = session.submit("b", images: [])
            await settle(session, users: 2)
            #expect(userTexts(session) == ["first", "a\n\nb"])
            #expect(session.queue.isEmpty)
        }
    }

    @Test func queueSendsAfterStop() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            _ = session.submit("a", images: [])
            session.stop()
            await settle(session, users: 2)
            #expect(userTexts(session) == ["first", "a"])
            #expect(session.queue.isEmpty)
        }
    }

    @Test func refusedDrainLeavesQueueAndRefusesSubmit() async throws {
        var script = Self.slow
        script["canSeeImages"] = true
        try await withFixture(script: script) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            var settings = f.app.modelSettings(for: small)
            settings.contextLength = 512
            f.app.updateByHand(settings, for: small)
            await f.app.select(model: small)
            let session = try #require(f.app.current)
            session.send("first")
            #expect(await waitUntil { session.isGenerating })
            // Images too big for this context: the drain is refused and q1 stays.
            let big = (0..<8).map { ImageAttachment(name: "big\($0).png", file: "big\($0).png", pixelWidth: 2000, pixelHeight: 2000, byteCount: 1) }
            #expect(session.submit("q1text", images: big) == .queued("q1"))
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            try await Task.sleep(for: .milliseconds(100))
            #expect(session.queue.items.map(\.id) == ["q1"])
            #expect(userTexts(session) == ["first"])
            #expect(session.submit("c", images: []) == .refused(ChatSession.imagesTooBig))
            #expect(session.queue.items.map(\.id) == ["q1"])
            #expect(userTexts(session) == ["first"])
        }
    }

    @Test func leftoversGoFirstThenNewMessage() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            _ = session.submit("q1text", images: [])
            // Taken by a phone, q1 is not sent when the run ends; released later, it is a leftover.
            _ = session.takeQueued("q1", by: .connection(7), label: "phone")
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            session.releaseTaken(by: .connection(7))
            #expect(session.queue.items.map(\.id) == ["q1"])
            #expect(session.submit("c", images: []) == .sent)
            await settle(session, users: 2)
            #expect(userTexts(session) == ["first", "q1text\n\nc"])
            #expect(session.queue.isEmpty)
        }
    }

    @Test func modelSwitchStopSendsQueueAfterSwitch() async throws {
        try await withFixture(script: Self.slow, budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)) { f in
            let session = try await start(f)
            _ = session.submit("queued", images: [])
            let medium = try f.model(AppFixture.medium)
            await f.app.select(model: medium)
            await settle(session, users: 2)
            #expect(userTexts(session) == ["first", "queued"])
            #expect(f.app.loadedModelID == medium.id)
            let names: [String] = session.log.blocks.compactMap { if case .assistantText(_, _, let n) = $0 { n } else { nil } }
            #expect(names.last == AppFixture.medium)
        }
    }

    @Test func overlappingSwitchesDrainOnceAfterTheLast() async throws {
        try await withFixture(script: Self.slow, budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)) { f in
            let session = try await start(f)
            _ = session.submit("queued", images: [])
            let medium = try f.model(AppFixture.medium), small = try f.model(AppFixture.small)
            async let first: Void = f.app.select(model: medium)
            // The two have no fixed order of their own: the second pick comes once the first has been made. Yielding, not
            // sleeping: the first must still be under way, and the fake engine can load it within one poll.
            let deadline = ContinuousClock.now + .seconds(10)
            while f.app.selectedModelID != medium.id, ContinuousClock.now < deadline { await Task.yield() }
            #expect(f.app.selectedModelID == medium.id && f.app.loadedModelID == small.id)
            async let second: Void = f.app.select(model: small)
            _ = await (first, second)
            await settle(session, users: 2)
            #expect(userTexts(session) == ["first", "queued"])
            #expect(f.app.loadedModelID == small.id)
            let names: [String] = session.log.blocks.compactMap { if case .assistantText(_, _, let n) = $0 { n } else { nil } }
            #expect(names.last == AppFixture.small)
        }
    }

    @Test func takenItemIsNotSent() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            _ = session.submit("a", images: [])
            let taken = session.takeQueued("q1", by: .connection(7), label: "phone")
            #expect(taken?.text == "a")
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            try await Task.sleep(for: .milliseconds(100))
            #expect(userTexts(session) == ["first"])
            #expect(session.queue.items.map(\.id) == ["q1"])
            #expect(!session.isGenerating)
        }
    }

    @Test func releaseTakenPutsItBack() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            _ = session.submit("a", images: [])
            _ = session.takeQueued("q1", by: .connection(7), label: "phone")
            session.releaseTaken(by: .connection(7))
            #expect(session.queue.items.first?.state == .queued)
            session.stop()
            await settle(session, users: 2)
            #expect(userTexts(session) == ["first", "a"])
        }
    }

    @Test func windowTakeRemovesAtOnce() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            _ = session.submit("a", images: [])
            #expect(session.takeQueued("q1")?.text == "a")
            #expect(session.queue.isEmpty)
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    @Test func deleteDiscardsImageFiles() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            let image = try attachment(f, chat: session.id)
            let url = f.app.attachmentStore.url(chatID: session.id, file: image.file)
            _ = session.submit("a", images: [image])
            #expect(FileManager.default.fileExists(atPath: url.path))
            session.deleteQueued("q1")
            #expect(await waitUntil { !FileManager.default.fileExists(atPath: url.path) })
            #expect(session.queue.isEmpty)
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    @Test func noFinishedPushWhenQueueStartsNextReply() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("queue-push-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await withFixture(script: Self.slow) { f in
            let secrets = MemorySecretStore()
            let phones = PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: secrets)
            try secrets.set(P256.Signing.PrivateKey().pemRepresentation, for: PhoneHost.apnsKeyAccount)
            try phones.add(PhoneDeviceInfo(name: "Phone", topic: "app.bismuth.phone", pushToken: "aabbcc", pushEnvironment: .production))
            let settingsFile = dir.appendingPathComponent("phone-settings.json")
            try JSONEncoder().encode(PhoneSettings(enabled: true, apnsKeyID: "KEY1234567", apnsTeamID: "TEAM123456")).write(to: settingsFile)
            let transport = RecordingTransport()
            f.app.phoneHost = PhoneHost(app: f.app, settingsFile: settingsFile, phones: phones, secrets: secrets,
                                        pushTransport: transport, idleSeconds: { 600 })
            let session = try await start(f)
            _ = session.submit("a", images: [])
            await settle(session, users: 2)
            #expect(await waitUntil { transport.count == 1 })
            try await Task.sleep(for: .milliseconds(200))
            #expect(transport.count == 1)
        }
    }

    @Test func steerWhileIdleSendsQueue() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            _ = session.submit("a", images: [])
            session.stop(origin: .modelSwitch)
            #expect(await waitUntil { !session.isGenerating })
            #expect(session.steerQueued("q1") == .sentQueue)
            await settle(session, users: 2)
            #expect(userTexts(session) == ["first", "a"])
        }
    }

    @Test func steeredIDsSurviveSaveAndLoad() async throws {
        try await withFixture { f in
            let session = try #require(f.app.current)
            let id = session.log.appendUser("steered", steered: true)
            f.app.persist(session)
            await f.app.flushSaves()
            let record = try await f.chats.load(session.id)
            #expect(record.steeredUserIDs == [id])
            let loaded = ChatSession(record: record, app: f.app)
            #expect(loaded.log.steeredUserIDs == [id])
        }
    }

    @Test func deleteThenSteerFromAnotherHolderIsGone() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            _ = session.submit("a", images: [])
            session.deleteQueued("q1")
            #expect(session.steerQueued("q1", by: .connection(3)) == .gone)
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    @Test func releasedChatWithQueueStaysLiveAndDrains() async throws {
        try await withFixture(script: Self.slow) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = f.app.newSession(by: .connection(9))
            let id = session.id
            session.send("first")
            #expect(await waitUntil { session.isGenerating })
            _ = session.submit("queued", images: [])
            f.app.release(id, by: .connection(9))
            #expect(f.app.sessionFor(id) != nil)
            await settle(session, users: 2)
            #expect(userTexts(session) == ["first", "queued"])
            await f.app.flushSaves()
            let record = try await f.chats.load(id)
            #expect(record.blocks.contains { if case .user(_, "queued", _) = $0.chatBlock { true } else { false } })
            #expect(await waitUntil { f.app.sessionFor(id) == nil })
        }
    }

    @Test func deletingChatDropsQueueAndImages() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            let image = try attachment(f, chat: session.id)
            let url = f.app.attachmentStore.url(chatID: session.id, file: image.file)
            _ = session.submit("a", images: [image])
            await f.app.delete(session.id)
            #expect(await waitUntil { !FileManager.default.fileExists(atPath: url.path) })
            #expect(session.queue.isEmpty)
            #expect(userTexts(session) == ["first"])
            #expect(!session.isGenerating)
        }
    }

    @Test func submitDuringDeleteStopIsRefusedAndNeverSent() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            _ = session.submit("a", images: [])
            // The delete empties the queue, then waits for the stop; a send in between must not queue.
            session.dropQueue()
            #expect(session.submit("late", images: []) == .refused(ChatSession.nothingToSend))
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            try await Task.sleep(for: .milliseconds(100))
            #expect(session.queue.isEmpty)
            #expect(userTexts(session) == ["first"])
            #expect(session.submit("later", images: []) == .refused(ChatSession.nothingToSend))
        }
    }

    @Test func queueIDsDifferAcrossChats() async throws {
        try await withFixture(script: Self.slow) { f in
            let first = try await start(f)
            guard case .queued(let a) = first.submit("one", images: []) else { Issue.record("not queued"); return }
            f.app.newChat()
            let second = try #require(f.app.current)
            #expect(second.id != first.id)
            second.send("other")
            #expect(await waitUntil { second.isGenerating })
            guard case .queued(let b) = second.submit("two", images: []) else { Issue.record("not queued"); return }
            #expect(a != b)
            first.stop()
            second.stop()
            await settle(first, users: 2)
            await settle(second, users: 2)
        }
    }

    @Test func leftoversThatLeaveNoRoomForPicturesGoAndTheNewMessageQueues() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            let old = try (0..<5).map { _ in try attachment(f, chat: session.id) }
            _ = session.submit("left", images: old)
            _ = session.takeQueued("q1", by: .connection(7), label: "phone")
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            session.releaseTaken(by: .connection(7))
            let new = try (0..<5).map { _ in try attachment(f, chat: session.id) }
            let outcome = session.submit("new", images: new)
            guard case .queued(let id) = outcome else { Issue.record("not queued: \(outcome)"); return }
            #expect(session.queue.items.map(\.id) == [id])
            #expect(session.queue.items[0].images.count == 5)
            #expect(userTexts(session) == ["first", "left"])
            session.stop()
            await settle(session, users: 3)
        }
    }

    @Test func steerWhileIdleOnATakenItemSendsNothingAndIsGone() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await start(f)
            _ = session.submit("a", images: [])
            _ = session.takeQueued("q1", by: .connection(7), label: "phone")
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            #expect(session.steerQueued("q1", by: .connection(3)) == .gone)
            #expect(userTexts(session) == ["first"])
            #expect(!session.isGenerating)
        }
    }

    @Test func steerWhoseImagesDontFitShowsAComposerErrorAndStaysQueued() async throws {
        var script = Self.slow
        script["canSeeImages"] = true
        try await withFixture(script: script) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            var settings = f.app.modelSettings(for: small)
            settings.contextLength = 512
            f.app.updateByHand(settings, for: small)
            await f.app.select(model: small)
            let session = try #require(f.app.current)
            session.send("first")
            #expect(await waitUntil { session.isGenerating })
            let big = (0..<8).map { ImageAttachment(name: "big\($0).png", file: "big\($0).png", pixelWidth: 2000, pixelHeight: 2000, byteCount: 1) }
            guard case .queued(let id) = session.submit("big", images: big) else { Issue.record("not queued"); return }
            #expect(session.steerQueued(id) == .steering)
            #expect(await waitUntil(timeout: .seconds(10)) { session.ui.composer.error == ChatSession.steerImagesDontFit })
            #expect(session.queue.items.map(\.id) == [id])
            #expect(session.queue.items[0].state == .queued)
            // The refusal is a composer line only: nothing was added to the chat.
            #expect(userTexts(session) == ["first"])
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
        }
    }
}
