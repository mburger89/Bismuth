@testable import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
import Testing

private struct StatusRigFailed: Error {}

/// A control server whose small model has a 10_000-token window and whose fake engine reports 4250 prompt tokens at 38 tok/s.
@MainActor
private func withStatusRig(_ body: (AppFixture, URL, PairedPhones, PairingCodes) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("control-status-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let phones = PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: MemorySecretStore())
    let pairing = PairingCodes()
    let script: [String: Any] = ["replies": [["Hi"], ["Hi"]], "delayMs": 1,
                                 "reportPromptTokens": [4250], "reportTokensPerSecond": [38]]
    try await withServer(script: script, selectModel: false, phones: phones, pairing: pairing) { f, _, path in
        await f.app.refreshModels()
        let small = try f.model(AppFixture.small)
        var settings = f.app.modelSettings(for: small)
        settings.contextLength = 10_000
        f.app.updateSettings(settings, for: small)
        await f.app.select(model: small)
        try await body(f, path, phones, pairing)
    }
}

@MainActor
private func replyDone(_ session: ChatSession, _ text: String = "hi") async {
    session.send(text)
    _ = await waitUntil(timeout: .seconds(20)) { !session.isGenerating }
}

private func attachedTerminal(_ path: URL) async throws -> (TestClient, RemoteSnapshot) {
    let client = try TestClient(path: path)
    _ = await client.hello()
    guard case .snapshot(let snapshot)? = await client.request(.attach(lastBlocks: 20)) else { throw StatusRigFailed() }
    return (client, snapshot)
}

private func flagEvents(_ client: TestClient) -> [RemoteFlags] {
    client.events.compactMap { if case .flagsChanged(let flags) = $0 { flags } else { nil } }
}

@MainActor
@Suite struct ControlStatusTests {
    @Test func snapshotFlagsCarryStatus() async throws {
        try await withStatusRig { f, path, _, _ in
            let session = try #require(f.app.current)
            await replyDone(session)
            let (_, snapshot) = try await attachedTerminal(path)
            #expect(snapshot.flags.contextPercent == 42)
            #expect(snapshot.flags.tokensPerSecond == 38)
            #expect(snapshot.flags.modelName == (try f.model(AppFixture.small)).displayName)
        }
    }

    @Test func replyEndFlagsCarryFigures() async throws {
        try await withStatusRig { f, path, _, _ in
            let session = try #require(f.app.current)
            let (client, _) = try await attachedTerminal(path)
            session.send("hi")
            let end = await client.waitForEvent { event in
                if case .flagsChanged(let flags) = event { return flags.generating == false && flags.contextPercent != nil }
                return false
            }
            guard case .flagsChanged(let flags)? = end else { Issue.record("no flags at reply end"); return }
            #expect(flags.contextPercent == 42)
            #expect(flags.tokensPerSecond == 38)
        }
    }

    @Test func phoneFollowerGetsStatus() async throws {
        try await withStatusRig { f, path, phones, pairing in
            let phone = try TestClient(path: path)
            let paired = await phone.request(.pair(code: pairing.newCode(), device: PhoneDeviceInfo(name: "Test iPhone", topic: "app.bismuth.phone"),
                                                   minVersion: 2, maxVersion: 3))
            guard case .paired? = paired else { throw StatusRigFailed() }
            _ = await phone.request(.newChat)
            guard case .snapshot(let snapshot)? = await phone.request(.attach(lastBlocks: 50)) else { throw StatusRigFailed() }
            #expect(snapshot.flags.modelName == (try f.model(AppFixture.small)).displayName)
            #expect(snapshot.flags.contextPercent == nil)
            #expect(await phone.request(.send(text: "hi", imagePaths: [])) == .ok)
            let end = await phone.waitForEvent { event in
                if case .flagsChanged(let flags) = event { return flags.generating == false && flags.contextPercent != nil }
                return false
            }
            guard case .flagsChanged(let flags)? = end else { Issue.record("no flags at reply end"); return }
            #expect(flags.contextPercent == 42)
            #expect(flags.tokensPerSecond == 38)
            #expect(phones.phones.count == 1)
        }
    }

    @Test func modelSwitchSendsFlagsWithoutFigures() async throws {
        try await withStatusRig { f, path, _, _ in
            let session = try #require(f.app.current)
            await replyDone(session)
            let (client, snapshot) = try await attachedTerminal(path)
            #expect(snapshot.flags.contextPercent == 42)
            let medium = try f.model(AppFixture.medium)
            await f.app.select(model: medium)
            let sent = await client.waitForEvent { event in
                if case .flagsChanged(let flags) = event { return flags.modelName == medium.displayName }
                return false
            }
            guard case .flagsChanged(let flags)? = sent else { Issue.record("no flags after switch"); return }
            #expect(flags.contextPercent == nil)
            #expect(flags.tokensPerSecond == nil)
        }
    }

    @Test func modelSwitchSendsFlags() async throws {
        try await withStatusRig { f, path, _, _ in
            let (client, _) = try await attachedTerminal(path)
            let medium = try f.model(AppFixture.medium)
            await f.app.select(model: medium)
            let sent = await client.waitForEvent { event in
                if case .flagsChanged(let flags) = event { return flags.modelName == medium.displayName }
                return false
            }
            #expect(sent != nil)
            #expect(!flagEvents(client).isEmpty)
        }
    }
}
