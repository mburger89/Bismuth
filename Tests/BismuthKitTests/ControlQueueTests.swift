@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// A reply that runs for about ten seconds, so a test can act while it does. Every test stops it before it ends.
@MainActor private let longReply: [String: Any] = ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 50]

@MainActor
private struct Rig {
    let phones: PairedPhones
    let pairing: PairingCodes
}

@MainActor
private func withRig(script: [String: Any] = longReply,
                     _ body: (AppFixture, ControlServer, URL, Rig) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("control-queue-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let rig = Rig(phones: PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: MemorySecretStore()),
                  pairing: PairingCodes())
    try await withServer(script: script, phones: rig.phones, pairing: rig.pairing) { f, server, path in
        try await body(f, server, path, rig)
    }
}

/// A phone that paired (so is greeted) speaking versions `min...max`.
@MainActor
private func pairPhone(_ path: URL, _ rig: Rig, min: Int, max: Int) async throws -> TestClient {
    let client = try TestClient(path: path)
    let reply = await client.request(.pair(code: rig.pairing.newCode(), device: PhoneDeviceInfo(name: "Test iPhone", topic: "app.bismuth.phone"),
                                           minVersion: min, maxVersion: max))
    guard case .paired = reply else { throw PairingFailed() }
    return client
}

private struct PairingFailed: Error {}

/// A phone with a new chat open and attached; returns the chat's snapshot.
private func openChat(_ phone: TestClient) async -> RemoteSnapshot? {
    _ = await phone.request(.newChat)
    if case .snapshot(let snapshot)? = await phone.request(.attach(lastBlocks: 50)) { return snapshot }
    return nil
}

private func queueEvents(_ client: TestClient) -> [[RemoteQueueItem]] {
    client.events.compactMap { if case .queueChanged(let items) = $0 { items } else { nil } }
}

@MainActor
@Suite struct ControlQueueTests {
    /// A terminal following the window's chat, which is running a long reply.
    private func runningTerminal(_ f: AppFixture, _ path: URL) async throws -> (TestClient, ChatSession) {
        let session = try #require(f.app.current)
        session.send("first")
        #expect(await waitUntil { session.isGenerating })
        let client = try TestClient(path: path)
        _ = await client.hello()
        guard case .snapshot? = await client.request(.attach(lastBlocks: 20)) else { throw PairingFailed() }
        return (client, session)
    }

    @Test func v3SendWhileRunningIsQueued() async throws {
        try await withRig { f, _, path, _ in
            let (client, session) = try await runningTerminal(f, path)
            let reply = await client.request(.send(text: "later", imagePaths: []))
            #expect(reply == .queued(itemID: "q1"))
            #expect(session.queue.items.map(\.text) == ["later"])
            session.stop()
        }
    }

    @Test func v2PhoneSendWhileRunningStillRefused() async throws {
        try await withRig { f, _, path, rig in
            let phone = try await pairPhone(path, rig, min: 2, max: 2)
            let snapshot = try #require(await openChat(phone))
            let session = try #require(f.app.sessionFor(snapshot.chatID))
            #expect(await phone.request(.send(text: "first", imagePaths: [])) == .ok)
            #expect(await waitUntil { session.isGenerating })
            #expect(await phone.request(.send(text: "later", imagePaths: [])) == .refused(ControlServer.stillRunning))
            #expect(session.queue.isEmpty)
            #expect(await phone.request(.steerQueued(itemID: "q1")) == .refused("Not supported."))
            #expect(await phone.request(.takeQueued(itemID: "q1")) == .refused("Not supported."))
            session.stop()
        }
    }

    @Test func v2PhoneGetsNoQueueInSnapshotOrEvents() async throws {
        try await withRig { f, _, path, rig in
            let old = try await pairPhone(path, rig, min: 2, max: 2)
            let oldSnapshot = try #require(await openChat(old))
            #expect(oldSnapshot.queue == nil)
            let session = try #require(f.app.sessionFor(oldSnapshot.chatID))
            session.send("first")
            #expect(await waitUntil { session.isGenerating })
            // A v3 phone on the same chat gets the queue; the v2 phone is told nothing of it.
            let new = try await pairPhone(path, rig, min: 2, max: 3)
            #expect(await new.request(.open(chatID: session.id)) == .ok)
            guard case .snapshot(let newSnapshot)? = await new.request(.attach(lastBlocks: 20)) else { Issue.record("no snapshot"); return }
            #expect(newSnapshot.queue == [])
            _ = session.submit("later", images: [])
            #expect(await waitUntil { !queueEvents(new).isEmpty })
            #expect(queueEvents(old).isEmpty)
            session.stop()
        }
    }

    @Test func queueChangedReachesPhoneAndTerminal() async throws {
        try await withRig { f, _, path, rig in
            let (terminal, session) = try await runningTerminal(f, path)
            // The phone opens the same chat as its own.
            let phone = try await pairPhone(path, rig, min: 2, max: 3)
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            guard case .snapshot(let snapshot)? = await phone.request(.attach(lastBlocks: 20)) else { Issue.record("no snapshot"); return }
            #expect(snapshot.queue == [])
            #expect(await terminal.request(.send(text: "later", imagePaths: [])) == .queued(itemID: "q1"))
            let expected = [RemoteQueueItem(id: "q1", text: "later", imageCount: 0, state: .queued)]
            #expect(await waitUntil { queueEvents(terminal).last == expected && queueEvents(phone).last == expected })
            session.stop()
        }
    }

    @Test func steerRequestSteers() async throws {
        try await withRig { f, _, path, _ in
            let (client, session) = try await runningTerminal(f, path)
            _ = await client.request(.send(text: "later", imagePaths: []))
            #expect(await client.request(.steerQueued(itemID: "q1")) == .ok)
            #expect(session.queue.items.first?.state == .steering(order: 1))
            #expect(await waitUntil { queueEvents(client).last?.first?.state == .steering })
            #expect(await client.request(.steerQueued(itemID: "nope")) == .ok)
            session.stop()
        }
    }

    @Test func steerWhileIdleOnATakenItemRepliesNothing() async throws {
        try await withRig(script: ["tokens": Array(repeating: "x", count: 40), "delayMs": 50]) { f, _, path, _ in
            let (client, session) = try await runningTerminal(f, path)
            #expect(await client.request(.send(text: "later", imagePaths: [])) == .queued(itemID: "q1"))
            _ = session.takeQueued("q1", by: .connection(7), label: "iPhone")
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            // Taken by another connection, nothing is sendable: no line about sending, and nothing starts.
            #expect(await client.request(.steerQueued(itemID: "q1")) == .ok)
            #expect(!session.isGenerating)
        }
    }

    @Test func steerWhileIdleRepliesSendingTheQueue() async throws {
        try await withRig(script: ["tokens": Array(repeating: "x", count: 40), "delayMs": 50]) { f, _, path, _ in
            let (client, session) = try await runningTerminal(f, path)
            #expect(await client.request(.send(text: "later", imagePaths: [])) == .queued(itemID: "q1"))
            // Taken by another connection, q1 is left behind when the reply is stopped; released, it waits with nothing running.
            _ = session.takeQueued("q1", by: .connection(7), label: "iPhone")
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            session.releaseTaken(by: .connection(7))
            #expect(session.queue.items.map(\.id) == ["q1"])
            #expect(await client.request(.steerQueued(itemID: "q1")) == .line("Nothing is running; sending the queue."))
            #expect(await waitUntil { session.queue.isEmpty })
            session.stop()
        }
    }

    @Test func takeThenConfirmRemoves() async throws {
        try await withRig { f, _, path, rig in
            let phone = try await pairPhone(path, rig, min: 2, max: 3)
            let snapshot = try #require(await openChat(phone))
            let session = try #require(f.app.sessionFor(snapshot.chatID))
            #expect(await phone.request(.send(text: "first", imagePaths: [])) == .ok)
            #expect(await waitUntil { session.isGenerating })
            #expect(await phone.request(.send(text: "later", imagePaths: [])) == .queued(itemID: "q1"))
            #expect(await phone.request(.takeQueued(itemID: "q1")) == .takenMessage(itemID: "q1", text: "later", imageCount: 0))
            #expect(session.queue.items.count == 1)
            #expect(await phone.request(.confirmTaken(itemID: "q1")) == .ok)
            #expect(session.queue.isEmpty)
            #expect(await waitUntil { queueEvents(phone).last == [] })
            session.stop()
        }
    }

    @Test func takenShowsEditingOnIPhone() async throws {
        try await withRig { f, _, path, rig in
            let (terminal, session) = try await runningTerminal(f, path)
            let phone = try await pairPhone(path, rig, min: 2, max: 3)
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            _ = await phone.request(.attach(lastBlocks: 20))
            _ = await terminal.request(.send(text: "later", imagePaths: []))
            #expect(await phone.request(.takeQueued(itemID: "q1")) == .takenMessage(itemID: "q1", text: "later", imageCount: 0))
            #expect(await waitUntil { queueEvents(terminal).last?.first?.state == .taken })
            let item = try #require(queueEvents(terminal).last?.first)
            #expect(item.takenBy == "iPhone")
            session.stop()
        }
    }

    @Test func disconnectBeforeConfirmPutsItBack() async throws {
        try await withRig { f, _, path, rig in
            let (terminal, session) = try await runningTerminal(f, path)
            let phone = try await pairPhone(path, rig, min: 2, max: 3)
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            _ = await phone.request(.attach(lastBlocks: 20))
            _ = await terminal.request(.send(text: "later", imagePaths: []))
            _ = await phone.request(.takeQueued(itemID: "q1"))
            #expect(session.queue.items.first?.state != .queued)
            phone.close()
            #expect(await waitUntil { session.queue.items.first?.state == .queued })
            #expect(await waitUntil { queueEvents(terminal).last?.first?.state == .queued })
            session.stop()
        }
    }

    @Test func secondDeviceActionOnTakenIsNoOp() async throws {
        try await withRig { f, _, path, rig in
            let (terminal, session) = try await runningTerminal(f, path)
            let phone = try await pairPhone(path, rig, min: 2, max: 3)
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            _ = await phone.request(.attach(lastBlocks: 20))
            _ = await terminal.request(.send(text: "later", imagePaths: []))
            _ = await phone.request(.takeQueued(itemID: "q1"))
            #expect(await terminal.request(.takeQueued(itemID: "q1")) == .ok)
            #expect(await terminal.request(.deleteQueued(itemID: "q1")) == .ok)
            #expect(await terminal.request(.steerQueued(itemID: "q1")) == .ok)
            #expect(await terminal.request(.confirmTaken(itemID: "q1")) == .ok)
            #expect(session.queue.items.count == 1)
            guard case .taken(_, let label) = session.queue.items[0].state else { Issue.record("not taken"); return }
            #expect(label == "iPhone")
            session.stop()
        }
    }

    @Test func steeredBlockCarriesFlag() async throws {
        try await withRig(script: ["tokens": ["Hello", " world"], "delayMs": 1]) { f, _, path, _ in
            let session = try #require(f.app.current)
            session.send("first")
            #expect(await waitUntil { !session.isGenerating })
            // Mark the second user block steered, as a steer does, then ask for the chat.
            let id = session.log.appendUser("steer me", steered: true)
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .snapshot(let snapshot)? = await client.request(.attach(lastBlocks: 20)) else { Issue.record("no snapshot"); return }
            #expect(snapshot.blocks.first { $0.block.chatBlock.id == id }?.steered == true)
            #expect(snapshot.blocks.filter { $0.steered == true }.count == 1)
            guard case .blocks(let full, _)? = await client.request(.fullBlock(blockID: id)) else { Issue.record("no block"); return }
            #expect(full.first?.steered == true)
        }
    }

    /// A second terminal that follows the window's chat.
    private func attachedTerminal(_ path: URL) async throws -> TestClient {
        let client = try TestClient(path: path)
        _ = await client.hello()
        guard case .snapshot? = await client.request(.attach(lastBlocks: 20)) else { throw PairingFailed() }
        return client
    }

    @Test func terminalTakeShowsEditingInTerminal() async throws {
        try await withRig { f, _, path, rig in
            let (terminal, session) = try await runningTerminal(f, path)
            let phone = try await pairPhone(path, rig, min: 2, max: 3)
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            _ = await phone.request(.attach(lastBlocks: 20))
            _ = await terminal.request(.send(text: "later", imagePaths: []))
            #expect(await terminal.request(.takeQueued(itemID: "q1")) == .takenMessage(itemID: "q1", text: "later", imageCount: 0))
            #expect(await waitUntil { queueEvents(phone).last?.first?.state == .taken })
            #expect(queueEvents(phone).last?.first?.takenBy == "Terminal")
            session.stop()
        }
    }

    @Test func terminalDisconnectBeforeConfirmPutsItBack() async throws {
        try await withRig { f, _, path, _ in
            let (first, session) = try await runningTerminal(f, path)
            let second = try await attachedTerminal(path)
            _ = await first.request(.send(text: "later", imagePaths: []))
            _ = await second.request(.takeQueued(itemID: "q1"))
            #expect(session.queue.items.first?.state != .queued)
            second.close()
            #expect(await waitUntil { session.queue.items.first?.state == .queued })
            #expect(await waitUntil { queueEvents(first).last?.first?.state == .queued })
            session.stop()
        }
    }

    @Test func terminalTakeKeepsImagesUntilConfirm() async throws {
        try await withRig { f, _, path, _ in
            let (terminal, session) = try await runningTerminal(f, path)
            let file = try f.app.attachmentStore.save(Data([1, 2, 3]), ext: "png", chatID: session.id)
            let image = ImageAttachment(name: "i.png", file: file, pixelWidth: 10, pixelHeight: 10, byteCount: 3)
            #expect(session.submit("later", images: [image]) == .queued("q1"))
            let target = try #require(session.attachmentTarget)
            let url = target.store.url(chatID: target.chatID, file: file)
            #expect(await terminal.request(.takeQueued(itemID: "q1")) == .takenMessage(itemID: "q1", text: "later", imageCount: 1))
            #expect(FileManager.default.fileExists(atPath: url.path))
            #expect(await terminal.request(.confirmTaken(itemID: "q1")) == .ok)
            // The file is deleted in the background.
            #expect(await waitUntil { !FileManager.default.fileExists(atPath: url.path) })
            session.stop()
        }
    }

    @Test func terminalConfirmRemoves() async throws {
        try await withRig { f, _, path, _ in
            let (terminal, session) = try await runningTerminal(f, path)
            _ = await terminal.request(.send(text: "later", imagePaths: []))
            _ = await terminal.request(.takeQueued(itemID: "q1"))
            #expect(session.queue.items.count == 1)
            #expect(await terminal.request(.confirmTaken(itemID: "q1")) == .ok)
            #expect(session.queue.isEmpty)
            session.stop()
        }
    }
}
