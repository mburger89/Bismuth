@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private func callText(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

/// The pairing state a phone-enabled server runs with.
@MainActor
private struct PhoneRig {
    let phones: PairedPhones
    let pairing: PairingCodes
}

/// A control server with phones enabled, over the Unix socket (phone mode is chosen by the first line, not the transport).
@MainActor
private func withPhoneServer(script: [String: Any] = ["tokens": ["Hello", " world"], "delayMs": 1], tools: ToolRegistry? = nil,
                             _ body: (AppFixture, ControlServer, URL, PhoneRig) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("phone-control-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let rig = PhoneRig(phones: PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: MemorySecretStore()),
                       pairing: PairingCodes())
    try await withServer(script: script, tools: tools, phones: rig.phones, pairing: rig.pairing) { f, server, path in
        try await body(f, server, path, rig)
    }
}

private struct Paired {
    var client: TestClient
    var deviceID: UUID
    var key: String
}

private struct PairFailed: Error { var reply: RemoteReply? }

@MainActor
private func pair(_ path: URL, _ rig: PhoneRig, name: String = "Test iPhone") async throws -> Paired {
    let client = try TestClient(path: path)
    let reply = await client.request(.pair(code: rig.pairing.newCode(), device: PhoneDeviceInfo(name: name, topic: "app.bismuth.phone"),
                                           minVersion: 2, maxVersion: 2))
    guard case .paired(let deviceID, let key, _)? = reply else { throw PairFailed(reply: reply) }
    return Paired(client: client, deviceID: deviceID, key: key)
}

/// A new connection that said `helloPhone` with the key.
@MainActor
private func connect(_ path: URL, _ paired: Paired) async throws -> TestClient {
    let client = try TestClient(path: path)
    let reply = await client.request(.helloPhone(deviceID: paired.deviceID, key: paired.key, minVersion: 2, maxVersion: 2))
    guard case .helloPhone? = reply else { throw PairFailed(reply: reply) }
    return client
}

private func snapshot(_ client: TestClient) async -> RemoteSnapshot? {
    if case .snapshot(let snapshot)? = await client.request(.attach(lastBlocks: 50)) { return snapshot }
    return nil
}

@MainActor
private func savedChat(_ f: AppFixture, title: String = "Saved", blocks: Int = 2) async throws -> UUID {
    let record = ChatRecord(title: title, blocks: seedBlocks(blocks))
    try await f.chats.save(record)
    await f.app.refreshChatList()
    return record.id
}

private func isTextAppended(_ event: RemoteEvent) -> Bool { if case .textAppended = event { true } else { false } }
private func isListChanged(_ event: RemoteEvent) -> Bool { event == .chatListChanged }

@MainActor
@Suite struct PhoneControlTests {
    @Test func pairThenHelloWithKey() async throws {
        try await withPhoneServer { _, _, path, rig in
            let paired = try await pair(path, rig)
            #expect(rig.phones.phones.map(\.id) == [paired.deviceID])
            // The pairing connection is greeted as that phone already.
            guard case .chats? = await paired.client.request(.chats) else { Issue.record("not greeted"); return }
            let again = try TestClient(path: path)
            let reply = await again.request(.helloPhone(deviceID: paired.deviceID, key: paired.key, minVersion: 2, maxVersion: 2))
            guard case .helloPhone(let version, _, let macName, let commands)? = reply else { Issue.record("no hello"); return }
            #expect(version == 2)
            #expect(!macName.isEmpty)
            #expect(!commands.isEmpty)
        }
    }

    @Test func wrongCodeRefused() async throws {
        try await withPhoneServer { _, _, path, rig in
            _ = rig.pairing.newCode()
            let client = try TestClient(path: path)
            let reply = await client.request(.pair(code: "WRONGONE", device: PhoneDeviceInfo(name: "x", topic: "t"),
                                                   minVersion: 2, maxVersion: 2))
            #expect(reply == .refused("That pairing code isn't valid."))
            #expect(await waitUntil { client.isClosed })
            #expect(rig.phones.phones.isEmpty)
        }
    }

    @Test func revokedKeyRefusedBeforeAnyOtherReply() async throws {
        try await withPhoneServer { _, _, path, rig in
            let paired = try await pair(path, rig)
            try rig.phones.remove(paired.deviceID)
            // Unpair closes that phone's connection.
            #expect(await waitUntil { paired.client.isClosed })
            let client = try TestClient(path: path)
            let reply = await client.request(.helloPhone(deviceID: paired.deviceID, key: paired.key, minVersion: 2, maxVersion: 2))
            #expect(reply == .refused("This phone isn't paired."))
            #expect(await waitUntil { client.isClosed })
            #expect(client.log.count == 1)
        }
    }

    @Test func requestBeforeHelloClosesPhone() async throws {
        try await withPhoneServer { _, _, path, _ in
            let client = try TestClient(path: path)
            let reply = await client.request(.stopChat(chatID: UUID()))
            #expect(reply == .refused(ControlServer.pairFirst))
            #expect(await waitUntil { client.isClosed })
        }
    }

    @Test func versionGapRefusedWithWhoUpdates() async throws {
        try await withPhoneServer { _, _, path, rig in
            let paired = try await pair(path, rig)
            let tooNew = try TestClient(path: path)
            #expect(await tooNew.request(.helloPhone(deviceID: paired.deviceID, key: paired.key, minVersion: 9, maxVersion: 9))
                    == .versionMismatch(updatePhone: false))
            let tooOld = try TestClient(path: path)
            #expect(await tooOld.request(.helloPhone(deviceID: paired.deviceID, key: paired.key, minVersion: 1, maxVersion: 1))
                    == .versionMismatch(updatePhone: true))
            // A pairing that cannot connect leaves its code unspent.
            let code = rig.pairing.newCode()
            let pairing = try TestClient(path: path)
            #expect(await pairing.request(.pair(code: code, device: PhoneDeviceInfo(name: "x", topic: "t"), minVersion: 1, maxVersion: 1))
                    == .versionMismatch(updatePhone: true))
            #expect(rig.pairing.redeem(code))
        }
    }

    @Test func phoneOpenDoesNotMoveWindow() async throws {
        try await withPhoneServer { f, _, path, rig in
            let other = try await savedChat(f)
            let windowChat = try #require(f.app.current).id
            let phone = try await pair(path, rig).client
            #expect(await phone.request(.open(chatID: other)) == .ok)
            #expect(f.app.current?.id == windowChat)
            #expect(await snapshot(phone)?.chatID == other)
            #expect(await phone.request(.newChat) == .ok)
            #expect(f.app.current?.id == windowChat)
            #expect(await phone.request(.open(chatID: UUID())) == .refused("No such chat."))
        }
    }

    @Test func windowOpenDoesNotMovePhone() async throws {
        try await withPhoneServer { f, _, path, rig in
            let mine = try await savedChat(f, title: "Mine")
            let theirs = try await savedChat(f, title: "Theirs")
            let phone = try await pair(path, rig).client
            _ = await phone.request(.open(chatID: mine))
            await f.app.open(theirs)
            #expect(f.app.current?.id == theirs)
            #expect(await snapshot(phone)?.chatID == mine)
        }
    }

    @Test func twoDevicesShareOneSession() async throws {
        try await withPhoneServer(script: ["tokens": ["a ", "b ", "c "], "delayMs": 20]) { f, _, path, rig in
            let id = try await savedChat(f)
            await f.app.open(id)
            let phone = try await pair(path, rig).client
            _ = await phone.request(.open(chatID: id))
            let terminal = try TestClient(path: path)
            _ = await terminal.hello()
            guard let phoneSnapshot = await snapshot(phone), let terminalSnapshot = await snapshot(terminal) else {
                Issue.record("no snapshots"); return
            }
            #expect(phoneSnapshot.chatID == id && terminalSnapshot.chatID == id)
            let session = try #require(f.app.sessionFor(id))
            #expect(session === f.app.current)
            #expect(await phone.request(.send(text: "hi", imagePaths: [])) == .ok)
            if case .connection = session.startedBy {} else { Issue.record("started by \(session.startedBy)") }
            #expect(await phone.waitForEvent(isTextAppended) != nil)
            #expect(await terminal.waitForEvent(isTextAppended) != nil)
            #expect(await waitUntil { !session.isGenerating })
            let tail = { (client: TestClient) in
                client.events.compactMap { event -> String? in if case .textAppended(_, let text) = event { text } else { nil } }.joined()
            }
            #expect(await waitUntil { tail(phone) == tail(terminal) && tail(phone).contains("c") })
        }
    }

    @Test func sendWhileRunningRefused() async throws {
        try await withPhoneServer(script: ["tokens": Array(repeating: "x", count: 100), "delayMs": 30]) { f, _, path, rig in
            let phone = try await pair(path, rig).client
            _ = await phone.request(.newChat)
            guard let snap = await snapshot(phone) else { Issue.record("no snapshot"); return }
            #expect(await phone.request(.send(text: "one", imagePaths: [])) == .ok)
            let still = RemoteReply.refused("A reply is still running \u{2014} /stop first.")
            #expect(await phone.request(.send(text: "two", imagePaths: [])) == still)
            #expect(await phone.request(.sendImages(text: "two", images: [])) == still)
            #expect(await phone.request(.sendImages(text: "pic", images: [ImageUpload(data: Data([1]))])) == still)
            #expect(await phone.request(.stopChat(chatID: snap.chatID)) == .ok)
            let session = try #require(f.app.sessionFor(snap.chatID))
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    @Test func phoneDisconnectMidReplyKeepsRunningAndReattachCatchesUp() async throws {
        try await withPhoneServer(script: ["tokens": ["a ", "b ", "c ", "d ", "e "], "delayMs": 40]) { f, _, path, rig in
            let paired = try await pair(path, rig)
            _ = await paired.client.request(.newChat)
            guard let snap = await snapshot(paired.client) else { Issue.record("no snapshot"); return }
            #expect(await paired.client.request(.send(text: "go", imagePaths: [])) == .ok)
            paired.client.close()
            let session = try #require(f.app.sessionFor(snap.chatID))
            // The phone's hold is gone, the running reply keeps the chat alive.
            try await Task.sleep(for: .milliseconds(30))
            #expect(session.isGenerating)
            #expect(f.app.runningChatIDs.contains(snap.chatID))
            #expect(await waitUntil { !session.isGenerating })
            let back = try await connect(path, paired)
            #expect(await back.request(.open(chatID: snap.chatID)) == .ok)
            guard let after = await snapshot(back) else { Issue.record("no snapshot"); return }
            let reply = after.blocks.compactMap { block -> String? in
                if case .assistant(_, let text, _) = block.block { text } else { nil }
            }.last
            #expect(reply == "a b c d e ")
        }
    }

    @Test func lateApprovalFromPhoneIsAlreadyAnswered() async throws {
        let stub = StubTool(name: "run_shell", group: .shell, readOnly: false)
        let script: [String: Any] = ["replies": [[callText("run_shell", ["command": "ls"])], ["done"]], "delayMs": 1]
        try await withPhoneServer(script: script, tools: ToolRegistry(tools: [stub])) { f, _, path, rig in
            let phone = try await pair(path, rig).client
            _ = await phone.request(.newChat)
            guard let snap = await snapshot(phone) else { Issue.record("no snapshot"); return }
            let session = try #require(f.app.sessionFor(snap.chatID))
            session.permissionLevel = .askFirst
            _ = await phone.request(.send(text: "go", imagePaths: []))
            let event = await phone.waitForEvent { if case .approvalNeeded = $0 { true } else { false } }
            guard case .approvalNeeded(let blockID, _, _)? = event else { Issue.record("no approval"); return }
            #expect(await phone.request(.approve(blockID: blockID, always: false)) == .ok)
            #expect(await phone.request(.approve(blockID: blockID, always: false)) == .line("Already answered."))
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    @Test func switchModelWouldStopThenStops() async throws {
        try await withPhoneServer(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 30]) { f, _, path, rig in
            let phone = try await pair(path, rig).client
            _ = await phone.request(.newChat)
            guard let snap = await snapshot(phone) else { Issue.record("no snapshot"); return }
            _ = await phone.request(.send(text: "go", imagePaths: []))
            let session = try #require(f.app.sessionFor(snap.chatID))
            #expect(await waitUntil { session.isGenerating })
            // A changed setting makes picking the same model a reload, which stops replies.
            let small = try f.model(AppFixture.small)
            var settings = f.app.modelSettings(for: small)
            settings.contextLength = settings.contextLength == 4096 ? 2048 : 4096
            f.app.updateByHand(settings, for: small)
            #expect(await phone.request(.switchModel(name: "Small", stopRunning: false)) == .wouldStop(count: 1))
            #expect(session.isGenerating)
            #expect(await phone.request(.switchModel(name: "Small", stopRunning: true)) == .ok)
            #expect(await waitUntil { !session.isGenerating })
            #expect(await phone.request(.switchModel(name: "no such model xyz", stopRunning: true))
                    == .refused("No model matches \u{201C}no such model xyz\u{201D}."))
        }
    }

    @Test func modelPicksFromThePhoneAskFirstWhenRepliesRun() async throws {
        try await withPhoneServer(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 30]) { f, _, path, rig in
            let phone = try await pair(path, rig).client
            _ = await phone.request(.newChat)
            guard let snap = await snapshot(phone) else { Issue.record("no snapshot"); return }
            _ = await phone.request(.send(text: "go", imagePaths: []))
            let session = try #require(f.app.sessionFor(snap.chatID))
            #expect(await waitUntil { session.isGenerating })
            let small = try f.model(AppFixture.small)
            var settings = f.app.modelSettings(for: small)
            settings.contextLength = settings.contextLength == 4096 ? 2048 : 4096
            f.app.updateByHand(settings, for: small)
            #expect(await phone.request(.model("Small")) == .wouldStop(count: 1))
            #expect(session.isGenerating)
            #expect(await phone.request(.send(text: "/model Small", imagePaths: []))
                    == .refused("This stops 1 running reply. Switch from the model picker."))
            #expect(session.isGenerating)
            #expect(await phone.request(.switchModel(name: "Small", stopRunning: true)) == .ok)
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    @Test func aGreetedPhoneCannotHandshakeAgain() async throws {
        try await withPhoneServer { _, _, path, rig in
            let paired = try await pair(path, rig)
            let again = await paired.client.request(.helloPhone(deviceID: UUID(), key: "x", minVersion: 2, maxVersion: 2))
            #expect(again == .refused("Already connected."))
            let code = rig.pairing.newCode()
            #expect(await paired.client.request(.pair(code: code, device: PhoneDeviceInfo(name: "y", topic: "t"), minVersion: 2, maxVersion: 2))
                    == .refused("Already connected."))
            #expect(rig.pairing.redeem(code))
            guard case .chats? = await paired.client.request(.chats) else { Issue.record("connection changed"); return }
        }
    }

    @Test func unpairClosesAndReleasesThePhonesChats() async throws {
        try await withPhoneServer { f, _, path, rig in
            let id = try await savedChat(f)
            let paired = try await pair(path, rig)
            _ = await paired.client.request(.open(chatID: id))
            #expect(f.app.sessionFor(id) != nil)
            try rig.phones.remove(paired.deviceID)
            #expect(await waitUntil { paired.client.isClosed })
            #expect(await paired.client.request(.chats) == nil)
            #expect(await waitUntil { f.app.sessionFor(id) == nil })
        }
    }

    @Test func pairingOnAServerWithoutPhonesIsRefused() async throws {
        try await withServer { _, _, path in
            let client = try TestClient(path: path)
            #expect(await client.request(.pair(code: "ABCDEFGH", device: PhoneDeviceInfo(name: "x", topic: "t"), minVersion: 2, maxVersion: 2))
                    == .refused("Phone access is off."))
            #expect(await waitUntil { client.isClosed })
        }
    }

    @Test func listStateChangesReachPhones() async throws {
        try await withPhoneServer(script: ["tokens": ["a ", "b ", "c "], "delayMs": 30]) { f, _, path, rig in
            let phone = try await pair(path, rig).client
            _ = await phone.request(.chats)
            let session = try #require(f.app.current)
            let before = phone.events.filter(isListChanged).count
            session.send("go")
            #expect(await waitUntil { phone.events.filter(isListChanged).count > before })
            let running = phone.events.filter(isListChanged).count
            #expect(await waitUntil { !session.isGenerating })
            #expect(await waitUntil { phone.events.filter(isListChanged).count > running })
        }
    }

    @Test func slashNewOnPhoneKeepsWindow() async throws {
        try await withPhoneServer { f, _, path, rig in
            let id = try await savedChat(f)
            let windowChat = try #require(f.app.current).id
            let phone = try await pair(path, rig).client
            _ = await phone.request(.open(chatID: id))
            #expect(await phone.request(.send(text: "/new", imagePaths: [])) == .ok)
            #expect(f.app.current?.id == windowChat)
            // The phone is told it moved.
            let switched = await phone.waitForEvent { if case .chatSwitched = $0 { true } else { false } }
            guard case .chatSwitched(let newID, let title)? = switched else { Issue.record("no chatSwitched"); return }
            #expect(title == ChatRecord.title(from: []))
            guard let snap = await snapshot(phone) else { Issue.record("no snapshot"); return }
            #expect(snap.chatID == newID)
            #expect(snap.chatID != id)
            #expect(snap.blocks.isEmpty)
            #expect(f.app.current?.id == windowChat)
        }
    }

    @Test func severalConnectionsOfOneDeviceAreSeparateClients() async throws {
        try await withPhoneServer { f, server, path, rig in
            let one = try await pair(path, rig)
            let two = try await connect(path, one)
            let a = try await savedChat(f, title: "A")
            let b = try await savedChat(f, title: "B")
            _ = await one.client.request(.open(chatID: a))
            _ = await two.request(.open(chatID: b))
            #expect(await snapshot(one.client)?.chatID == a)
            #expect(await snapshot(two)?.chatID == b)
            #expect(server.foregroundPhones.isEmpty)
            _ = await one.client.request(.foreground(true))
            #expect(server.foregroundPhones == [one.deviceID: a])
            _ = await two.request(.foreground(true))
            #expect(server.foregroundPhones.count == 1)
            _ = await one.client.request(.foreground(false))
            #expect(server.foregroundPhones == [one.deviceID: b])
            _ = await two.request(.detach)
            #expect(server.foregroundPhones == [one.deviceID: nil as UUID?])
            // One connection going away leaves the other's chat open.
            one.client.close()
            #expect(await waitUntil { f.app.sessionFor(a) == nil })
            #expect(f.app.sessionFor(b) != nil)
        }
    }

    @Test func registerPushIsStored() async throws {
        try await withPhoneServer { _, _, path, rig in
            let paired = try await pair(path, rig)
            #expect(await paired.client.request(.registerPush(token: "abc123", environment: .development, topic: "app.bismuth.phone")) == .ok)
            #expect(rig.phones.phones.first?.pushToken == "abc123")
            #expect(rig.phones.phones.first?.pushEnvironment == .development)
        }
    }

    @Test func forgetThisPhoneRemovesTheDeviceAndClosesItsConnections() async throws {
        try await withPhoneServer { _, _, path, rig in
            let paired = try await pair(path, rig)
            let other = try await pair(path, rig, name: "Other iPhone")
            let second = try await connect(path, paired)
            #expect(await paired.client.request(.forgetThisPhone) == .ok)
            #expect(await waitUntil { rig.phones.phones.map(\.id) == [other.deviceID] })
            #expect(await waitUntil { paired.client.isClosed && second.isClosed })
            #expect(!rig.phones.verify(deviceID: paired.deviceID, key: paired.key))
            #expect(rig.phones.verify(deviceID: other.deviceID, key: other.key))
            #expect(!other.client.isClosed)
        }
    }

    @Test func forgetThisPhoneNeedsAPairedPhone() async throws {
        try await withPhoneServer { _, _, path, _ in
            let client = try TestClient(path: path)
            _ = await client.request(.forgetThisPhone)
            #expect(await waitUntil { client.isClosed })
        }
    }

    @Test func stoppedListenersArePrunedOnAttach() async throws {
        try await withPhoneServer { _, server, _, _ in
            for _ in 0..<3 {
                let listener = TCPListener(addresses: ["127.0.0.1"], port: 0, allowLoopbackForTests: true)
                try server.attachListener(listener)
                #expect(server.attachedListenerCount == 1)
                listener.stop()
            }
        }
    }

    @Test func deletedChatLeavesThePhoneWithNoChat() async throws {
        try await withPhoneServer { f, _, path, rig in
            let id = try await savedChat(f)
            let phone = try await pair(path, rig).client
            _ = await phone.request(.open(chatID: id))
            #expect(await snapshot(phone)?.chatID == id)
            let before = phone.events.filter(isListChanged).count
            await f.app.delete(id)
            #expect(await waitUntil { phone.events.filter(isListChanged).count > before })
            #expect(await phone.request(.send(text: "hi", imagePaths: [])) == .refused("No chat is open."))
            #expect(await phone.request(.attach(lastBlocks: 10)) == .refused("No chat is open."))
            #expect(await phone.request(.open(chatID: id)) == .refused("No such chat."))
            #expect(f.app.sessionFor(id) == nil)
        }
    }

    @Test func holdInFlightDuringDeleteDoesNotResurrectTheChat() async throws {
        try await withPhoneServer { f, _, _, _ in
            let id = try await savedChat(f)
            let hold = Task { await f.app.holdSession(id, by: .connection(99)) }
            await Task.yield()
            await f.app.delete(id)
            // Usually nil; on a busy Mac the hold can finish before the delete starts. Either way the chat must be gone.
            _ = await hold.value
            #expect(f.app.sessionFor(id) == nil)
        }
    }

    @Test func terminalBehaviourUnchanged() async throws {
        try await withPhoneServer { _, _, path, _ in
            let terminal = try TestClient(path: path)
            _ = await terminal.hello()
            #expect(await terminal.request(.foreground(true)) == .refused("Not supported yet."))
            #expect(await terminal.request(.stopChat(chatID: UUID())) == .refused("Not supported yet."))
            guard case .chats? = await terminal.request(.chats) else { Issue.record("terminal broken"); return }
        }
    }
}
