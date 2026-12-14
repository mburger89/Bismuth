@testable import BismuthCore
@testable import BismuthKit
import CryptoKit
import Foundation
import Testing

/// Records what would have gone to APNs and answers with a chosen status.
private final class CapturingTransport: PushTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var captured: [URLRequest] = []
    var status = 200
    var body = Data()
    /// Runs on each send (tests that change state mid-send).
    var onSend: (@Sendable @MainActor () -> Void)?

    var requests: [URLRequest] { lock.withLock { captured } }

    func send(_ request: URLRequest) async throws -> (Int, Data) {
        lock.withLock { captured.append(request) }
        if let onSend { await onSend() }
        return (status, body)
    }
}

private func decodeSegment(_ text: Substring) -> Data {
    var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while base.count % 4 != 0 { base += "=" }
    return Data(base64Encoded: base) ?? Data()
}

@MainActor
private struct Rig {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("push-\(UUID().uuidString)", isDirectory: true)
    let secrets = MemorySecretStore()
    let transport = CapturingTransport()
    let phones: PairedPhones
    let key = P256.Signing.PrivateKey()
    var settings = PhoneSettings(enabled: true, apnsKeyID: "KEY1234567", apnsTeamID: "TEAM123456")

    init(withKey: Bool = true) {
        phones = PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: secrets)
        if withKey { try? secrets.set(key.pemRepresentation, for: PhoneHost.apnsKeyAccount) }
    }

    func sender(idle: TimeInterval = 0) -> PushSender {
        let current = settings
        return PushSender(phones: phones, settings: { current }, secrets: secrets, transport: transport, idleSeconds: { idle })
    }

    @discardableResult
    func pairPhone(token: String? = "aabbcc", environment: PushEnvironment? = .production) throws -> PairedPhone {
        try pairPhoneWithKey(token: token, environment: environment).0
    }

    func pairPhoneWithKey(token: String?, environment: PushEnvironment?) throws -> (PairedPhone, key: String) {
        try phones.add(PhoneDeviceInfo(name: "Phone", topic: "app.bismuth.phone", pushToken: token, pushEnvironment: environment))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }
}

@MainActor
@Suite struct PushTests {
    @Test func tokenVerifiesWithPublicKey() throws {
        let key = P256.Signing.PrivateKey()
        var token = try APNsToken(keyPEM: key.pemRepresentation, keyID: "KEYID", teamID: "TEAMID", now: { Date(timeIntervalSince1970: 1_000) })
        let parts = token.bearer().split(separator: ".", omittingEmptySubsequences: false)
        #expect(parts.count == 3)
        let header = try #require(JSONSerialization.jsonObject(with: decodeSegment(parts[0])) as? [String: Any])
        let claims = try #require(JSONSerialization.jsonObject(with: decodeSegment(parts[1])) as? [String: Any])
        #expect(header["alg"] as? String == "ES256" && header["kid"] as? String == "KEYID")
        #expect(claims["iss"] as? String == "TEAMID" && claims["iat"] as? Int == 1_000)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: decodeSegment(parts[2]))
        #expect(key.publicKey.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)))
    }

    @Test func tokenReusedFor50Minutes() throws {
        var clock = Date(timeIntervalSince1970: 5_000)
        let key = P256.Signing.PrivateKey()
        var token = try APNsToken(keyPEM: key.pemRepresentation, keyID: "K", teamID: "T", now: { clock })
        let first = token.bearer()
        clock = clock.addingTimeInterval(49 * 60)
        #expect(token.bearer() == first)
        clock = clock.addingTimeInterval(2 * 60)
        let renewed = token.bearer()
        #expect(renewed != first)
        let claims = try #require(JSONSerialization.jsonObject(
            with: decodeSegment(renewed.split(separator: ".")[1])) as? [String: Any])
        #expect(claims["iat"] as? Int == Int(clock.timeIntervalSince1970))
    }

    @Test func approvalPayloadHasCategoryAndBlock() throws {
        let chat = UUID()
        let root = try #require(JSONSerialization.jsonObject(
            with: PushSender.payload(for: .approval(chatID: chat, blockID: "t7"))) as? [String: Any])
        let aps = try #require(root["aps"] as? [String: Any])
        #expect(aps["category"] as? String == "APPROVAL" && aps["alert"] as? String == "Bismuth needs your OK")
        #expect(root["block"] as? String == "t7")
        let done = try #require(JSONSerialization.jsonObject(with: PushSender.payload(for: .finished(chat))) as? [String: Any])
        let doneAps = try #require(done["aps"] as? [String: Any])
        #expect(doneAps["alert"] as? String == "Run finished" && doneAps["category"] == nil)
        #expect(PushKind.stopped(chat).text == "Run stopped" && PushKind.failed(chat).text == "Something went wrong")
    }

    @Test func rulesTable() {
        let chat = UUID(), other = UUID(), phone = UUID()
        func send(_ kind: PushKind, fromPhone: Bool = false, idle: TimeInterval = 0, fg: [UUID: UUID?] = [:]) -> Bool {
            PushRules.shouldSend(kind, startedFromPhone: fromPhone, macIdleSeconds: idle, foregroundPhones: fg)
        }
        let approval = PushKind.approval(chatID: chat, blockID: "t1")
        // Approvals: always, unless a phone has that chat open in the foreground.
        #expect(send(approval))
        #expect(send(approval, fg: [phone: nil]))
        #expect(send(approval, fg: [phone: other]))
        #expect(!send(approval, fg: [phone: chat]))
        for kind in [PushKind.finished(chat), .stopped(chat), .failed(chat)] {
            #expect(!send(kind))                                   // at the Mac, started there
            #expect(!send(kind, idle: 119))
            #expect(send(kind, idle: 120))                         // Mac idle
            #expect(send(kind, fromPhone: true))                   // started from a phone
            #expect(!send(kind, fromPhone: true, fg: [phone: nil]))  // a phone app is in the foreground
            #expect(!send(kind, idle: 600, fg: [phone: chat]))
        }
        // A user Stop never pushes, and a shutdown stop does not either.
        #expect(ReplyOutcome.stoppedByUser.pushKind(chatID: chat) == nil)
        #expect(ReplyOutcome.map(stopOrigin: .shutdown, hitLimit: false, endedWithError: false) == nil)
    }

    @Test func outcomeMapping() {
        func map(_ origin: ChatSession.StopOrigin? = nil, limit: Bool = false, error: Bool = false) -> ReplyOutcome? {
            ReplyOutcome.map(stopOrigin: origin, hitLimit: limit, endedWithError: error)
        }
        #expect(map() == .finished)
        #expect(map(.user) == .stoppedByUser)
        #expect(map(.modelSwitch) == .stoppedOther)
        #expect(map(limit: true) == .stoppedOther)
        #expect(map(error: true) == .failed)
        #expect(map(.user, error: true) == .stoppedByUser)
        #expect(map(.shutdown) == nil)
        #expect(ReplyOutcome.finished.pushKind(chatID: UUID()) != nil && ReplyOutcome.failed.pushKind(chatID: UUID()) != nil)
    }

    @Test func requestShape() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.pairPhone(token: "aa11", environment: .production)
        try rig.pairPhone(token: "bb22", environment: .development)
        let chat = UUID()
        await rig.sender().notify(.finished(chat), startedFromPhone: true, foregroundPhones: [:])
        let requests = rig.transport.requests
        #expect(requests.count == 2)
        let production = try #require(requests.first { $0.url?.path == "/3/device/aa11" })
        let development = try #require(requests.first { $0.url?.path == "/3/device/bb22" })
        #expect(production.url?.host == "api.push.apple.com" && development.url?.host == "api.sandbox.push.apple.com")
        #expect(production.url?.scheme == "https" && production.httpMethod == "POST")
        #expect(production.value(forHTTPHeaderField: "authorization")?.hasPrefix("bearer ") == true)
        #expect(production.value(forHTTPHeaderField: "apns-topic") == "app.bismuth.phone")
        #expect(production.value(forHTTPHeaderField: "apns-push-type") == "alert")
        #expect(production.value(forHTTPHeaderField: "apns-priority") == "10")
        #expect(production.httpBody == PushSender.payload(for: .finished(chat)))
    }

    @Test func goneTokenCleared() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        let gone = try rig.pairPhone(token: "dead01")
        rig.transport.status = 410
        await rig.sender().notify(.finished(UUID()), startedFromPhone: true, foregroundPhones: [:])
        #expect(rig.phones.phones.first { $0.id == gone.id }?.pushToken == nil)

        let bad = try rig.pairPhone(token: "dead02")
        rig.transport.status = 400
        rig.transport.body = Data(#"{"reason":"BadDeviceToken"}"#.utf8)
        await rig.sender().notify(.finished(UUID()), startedFromPhone: true, foregroundPhones: [:])
        #expect(rig.phones.phones.first { $0.id == bad.id }?.pushToken == nil)

        // Another 400 reason keeps the token.
        let kept = try rig.pairPhone(token: "alive3")
        rig.transport.body = Data(#"{"reason":"PayloadEmpty"}"#.utf8)
        await rig.sender().notify(.finished(UUID()), startedFromPhone: true, foregroundPhones: [:])
        #expect(rig.phones.phones.first { $0.id == kept.id }?.pushToken == "alive3")
    }

    @Test func noKeyMeansNoSend() async throws {
        let noFile = Rig(withKey: false)
        defer { noFile.cleanUp() }
        try noFile.pairPhone()
        await noFile.sender().notify(.finished(UUID()), startedFromPhone: true, foregroundPhones: [:])
        #expect(noFile.transport.requests.isEmpty)

        var noIDs = Rig()
        defer { noIDs.cleanUp() }
        try noIDs.pairPhone()
        noIDs.settings = PhoneSettings()
        await noIDs.sender().notify(.finished(UUID()), startedFromPhone: true, foregroundPhones: [:])
        #expect(noIDs.transport.requests.isEmpty)

        // A key that isn't a key does not crash either.
        let garbage = Rig(withKey: false)
        defer { garbage.cleanUp() }
        try garbage.secrets.set("not a key", for: PhoneHost.apnsKeyAccount)
        try garbage.pairPhone()
        await garbage.sender().notify(.finished(UUID()), startedFromPhone: true, foregroundPhones: [:])
        #expect(garbage.transport.requests.isEmpty)
    }

    @Test func phoneWithoutTokenGetsNothing() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.pairPhone(token: nil, environment: nil)
        await rig.sender().notify(.finished(UUID()), startedFromPhone: true, foregroundPhones: [:])
        #expect(rig.transport.requests.isEmpty)
    }

    /// Runs a phone-started chat to an approval with a host that sends to the double. `body` gets the client and session.
    private func withPhoneChat(_ rig: Rig, title: String? = nil, tool: String = "run_shell", enabled: Bool = true, idle: TimeInterval = 0,
                               _ body: (AppFixture, TestClient, ChatSession, UUID) async throws -> Void) async throws {
        let stub = StubTool(name: tool, group: .shell, readOnly: false)
        let script: [String: Any] = ["replies": [[callText(tool, ["command": "ls"])], ["done"]], "delayMs": 1]
        try await withServer(script: script, tools: ToolRegistry(tools: [stub]), phones: rig.phones, pairing: PairingCodes()) { f, _, path in
            let settingsFile = rig.dir.appendingPathComponent("phone-settings.json")
            try FileManager.default.createDirectory(at: rig.dir, withIntermediateDirectories: true)
            try JSONEncoder().encode(PhoneSettings(enabled: enabled, apnsKeyID: "KEY1234567", apnsTeamID: "TEAM123456")).write(to: settingsFile)
            f.app.phoneHost = PhoneHost(app: f.app, settingsFile: settingsFile, phones: rig.phones, secrets: rig.secrets,
                                        pushTransport: rig.transport, idleSeconds: { idle })
            let (record, key) = try rig.pairPhoneWithKey(token: "feed01", environment: .development)
            let client = try TestClient(path: path)
            let hello = await client.request(.helloPhone(deviceID: record.id, key: key, minVersion: 2, maxVersion: 2))
            guard case .helloPhone? = hello else { Issue.record("not greeted"); return }
            _ = await client.request(.newChat)
            guard case .snapshot(let snap)? = await client.request(.attach(lastBlocks: 50)) else { Issue.record("no snapshot"); return }
            let session = try #require(f.app.sessionFor(snap.chatID))
            session.permissionLevel = .askFirst
            try await body(f, client, session, snap.chatID)
        }
    }

    @Test func endToEndApprovalPush() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try await withPhoneChat(rig) { _, client, session, chatID in
            _ = await client.request(.send(text: "go", imagePaths: []))
            #expect(await waitUntil { rig.transport.requests.count == 1 })
            let request = try #require(rig.transport.requests.first)
            #expect(request.url?.absoluteString == "https://api.sandbox.push.apple.com/3/device/feed01")
            let root = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            #expect(root["chat"] as? String == chatID.uuidString)
            let event = await client.waitForEvent { if case .approvalNeeded = $0 { true } else { false } }
            guard case .approvalNeeded(let blockID, _, _)? = event else { Issue.record("no approval"); return }
            #expect(root["block"] as? String == blockID)
            _ = await client.request(.approve(blockID: blockID, always: false))
            // The phone started the run, so its end is pushed too: two requests in all, and nothing more.
            #expect(await waitUntil { !session.isGenerating })
            #expect(await waitUntil { rig.transport.requests.count == 2 })
            try await Task.sleep(for: .milliseconds(200))
            #expect(rig.transport.requests.count == 2)
        }
    }

    @Test func payloadHasNoChatContent() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try await withPhoneChat(rig, tool: "marker_tool") { f, client, session, _ in
            _ = await client.request(.send(text: "MARKER-9431 please", imagePaths: []))
            let event = await client.waitForEvent { if case .approvalNeeded = $0 { true } else { false } }
            guard case .approvalNeeded(let blockID, _, _)? = event else { Issue.record("no approval"); return }
            _ = await client.request(.approve(blockID: blockID, always: false))
            #expect(await waitUntil { !session.isGenerating })
            #expect(await waitUntil { rig.transport.requests.count == 2 })
            for request in rig.transport.requests {
                var everything = request.url?.absoluteString ?? ""
                for (name, value) in request.allHTTPHeaderFields ?? [:] { everything += " \(name): \(value)" }
                everything += " " + String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                #expect(!everything.contains("MARKER-9431") && !everything.contains("marker_tool"))
                let root = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
                let isApproval = (root["aps"] as? [String: Any])?["category"] != nil
                #expect(Set(root.keys) == (isApproval ? ["aps", "chat", "block"] : ["aps", "chat"]))
            }
        }
    }

    @Test func droppedPhoneConnectionStillCountsAsStartedFromPhone() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        // The Mac is not idle: only "started from a phone" can let the finish through.
        try await withPhoneChat(rig, idle: 0) { _, client, session, _ in
            _ = await client.request(.send(text: "go", imagePaths: []))
            let event = await client.waitForEvent { if case .approvalNeeded = $0 { true } else { false } }
            guard case .approvalNeeded(let blockID, _, _)? = event else { Issue.record("no approval"); return }
            #expect(await waitUntil { rig.transport.requests.count == 1 })
            // The app went to the background: iOS drops the connection. The Mac answers the approval itself.
            client.close()
            try await Task.sleep(for: .milliseconds(100))
            session.approve(blockID, always: false)
            #expect(await waitUntil { !session.isGenerating })
            #expect(await waitUntil { rig.transport.requests.count == 2 })
            let last = try #require(rig.transport.requests.last)
            #expect(String(decoding: last.httpBody ?? Data(), as: UTF8.self).contains("Run finished"))
        }
    }

    @Test func phoneSwitchOffMeansNothingSent() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try await withPhoneChat(rig, enabled: false) { _, client, session, _ in
            _ = await client.request(.send(text: "go", imagePaths: []))
            let event = await client.waitForEvent { if case .approvalNeeded = $0 { true } else { false } }
            guard case .approvalNeeded(let blockID, _, _)? = event else { Issue.record("no approval"); return }
            session.approve(blockID, always: false)
            #expect(await waitUntil { !session.isGenerating })
            try await Task.sleep(for: .milliseconds(200))
            #expect(rig.transport.requests.isEmpty)
        }
        var off = Rig()
        defer { off.cleanUp() }
        off.settings.enabled = false
        try off.pairPhone()
        await off.sender().notify(.finished(UUID()), startedFromPhone: true, foregroundPhones: [:])
        #expect(off.transport.requests.isEmpty)
    }

    @Test func tokenReplacedMeanwhileIsNotCleared() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        let phone = try rig.pairPhone(token: "old001")
        rig.transport.status = 410
        let sender = rig.sender()
        rig.transport.onSend = { rig.phones.updatePush(deviceID: phone.id, token: "new002", environment: .production, topic: phone.topic) }
        await sender.notify(.finished(UUID()), startedFromPhone: true, foregroundPhones: [:])
        #expect(rig.phones.phones.first?.pushToken == "new002")
    }
}

private func callText(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}
