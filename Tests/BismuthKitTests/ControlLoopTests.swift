@testable import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
import Testing

private func callText() -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": "stub_tool", "arguments": [String: Any]()])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

/// Four identical calls: the fourth pauses the reply. Then a closing answer.
@MainActor private let pausingScript: [String: Any] = [
    "replies": Array(repeating: [callText()], count: 4) + [["Done."]], "delayMs": 1,
]

private func flagEvents(_ client: TestClient) -> [RemoteFlags] {
    client.events.compactMap { if case .flagsChanged(let flags) = $0 { flags } else { nil } }
}

@MainActor
private func withPausedChat(_ body: (AppFixture, ChatSession, URL, PairedPhones, PairingCodes) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("control-loop-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let phones = PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: MemorySecretStore())
    let pairing = PairingCodes()
    let tool = StubTool(name: "stub_tool", group: .files, readOnly: true)
    try await withServer(script: pausingScript, tools: ToolRegistry(tools: [tool]), phones: phones, pairing: pairing) { f, _, path in
        let session = try #require(f.app.current)
        session.permissionLevel = .fullAccess
        try await body(f, session, path, phones, pairing)
        session.stop()
        _ = await waitUntil { !session.isGenerating }
    }
}

@MainActor
private func pausedTerminal(_ f: AppFixture, _ session: ChatSession, _ path: URL) async throws -> TestClient {
    let client = try TestClient(path: path)
    _ = await client.hello()
    guard case .snapshot? = await client.request(.attach(lastBlocks: 50)) else { throw ControlLoopRigFailed() }
    session.send("go")
    #expect(await waitUntil { session.pausedNoticeID != nil })
    return client
}

private struct ControlLoopRigFailed: Error {}

@MainActor
@Suite struct ControlLoopTests {
    @Test func pauseFlagsReachFollowers() async throws {
        try await withPausedChat { f, session, path, _, _ in
            let client = try await pausedTerminal(f, session, path)
            let notice = try #require(session.pausedNoticeID)
            #expect(await waitUntil { flagEvents(client).last?.pausedNoticeID == notice })
            // A paused reply keeps generating (R8).
            #expect(flagEvents(client).last?.generating == true)
            #expect(await client.request(.continueReply) == .ok)
            #expect(await waitUntil { flagEvents(client).last?.pausedNoticeID == nil })
            #expect(flagEvents(client).contains { $0.pausedNoticeID == notice })
        }
    }

    @Test func continueRequestResumes() async throws {
        try await withPausedChat { f, session, path, _, _ in
            let client = try await pausedTerminal(f, session, path)
            #expect(await client.request(.continueReply) == .ok)
            #expect(await waitUntil { !session.isGenerating })
            #expect(session.pausedNoticeID == nil)
            #expect(session.log.blocks.contains { if case .assistantText(_, "Done.", _) = $0 { true } else { false } })
        }
    }

    @Test func continueWhenNotPausedSaysSo() async throws {
        try await withServer { f, _, path in
            let client = try TestClient(path: path)
            _ = await client.hello()
            _ = await client.request(.attach(lastBlocks: 20))
            #expect(f.app.current?.pausedNoticeID == nil)
            #expect(await client.request(.continueReply) == .line("Nothing to continue."))
        }
    }

    @Test func continueWithNoChatIsRefused() async throws {
        try await withPausedChat { _, _, path, _, pairing in
            // A freshly paired phone has no chat of its own yet.
            let phone = try TestClient(path: path)
            let paired = await phone.request(.pair(code: pairing.newCode(), device: PhoneDeviceInfo(name: "Test iPhone", topic: "app.bismuth.phone"),
                                                   minVersion: 2, maxVersion: 3))
            guard case .paired = paired else { Issue.record("not paired"); return }
            #expect(await phone.request(.continueReply) == .refused("No chat is open."))
        }
    }

    @Test func phoneContinueResumesItsOwnChat() async throws {
        try await withPausedChat { f, session, path, phones, pairing in
            let phone = try TestClient(path: path)
            let paired = await phone.request(.pair(code: pairing.newCode(), device: PhoneDeviceInfo(name: "Test iPhone", topic: "app.bismuth.phone"),
                                                   minVersion: 2, maxVersion: 3))
            guard case .paired = paired else { Issue.record("not paired"); return }
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            guard case .snapshot? = await phone.request(.attach(lastBlocks: 50)) else { Issue.record("no snapshot"); return }
            session.send("go")
            #expect(await waitUntil { session.pausedNoticeID != nil })
            // The window moves to another chat; the phone keeps its own, paused one.
            f.app.newChat()
            #expect(f.app.current !== session)
            let notice = try #require(session.pausedNoticeID)
            #expect(await waitUntil { flagEvents(phone).last?.pausedNoticeID == notice })
            #expect(await phone.request(.continueReply) == .ok)
            #expect(await waitUntil { !session.isGenerating })
            #expect(await waitUntil { flagEvents(phone).last?.pausedNoticeID == nil })
        }
    }

    @Test func pausedChatListsAsAwaitingApproval() async throws {
        try await withPausedChat { f, session, path, _, _ in
            let client = try await pausedTerminal(f, session, path)
            guard case .chats(let rows)? = await client.request(.chats) else { Issue.record("no chats"); return }
            #expect(rows.first { $0.id == session.id }?.state == .awaitingApproval)
            #expect(await client.request(.continueReply) == .ok)
            #expect(await waitUntil { !session.isGenerating })
            guard case .chats(let after)? = await client.request(.chats) else { Issue.record("no chats"); return }
            #expect(after.first { $0.id == session.id }?.state == .idle)
        }
    }

    @Test func messageWhilePausedSteers() async throws {
        try await withPausedChat { f, session, path, _, _ in
            let client = try await pausedTerminal(f, session, path)
            guard case .queued(let itemID)? = await client.request(.send(text: "try something else", imagePaths: [])) else {
                Issue.record("not queued"); return
            }
            #expect(!itemID.isEmpty)
            #expect(await waitUntil { session.pausedNoticeID == nil })
            #expect(await waitUntil {
                session.log.blocks.contains {
                    if case .user(let id, "try something else", _) = $0 { session.log.steeredUserIDs.contains(id) } else { false }
                }
            })
            #expect(await waitUntil { !session.isGenerating })
        }
    }
}
