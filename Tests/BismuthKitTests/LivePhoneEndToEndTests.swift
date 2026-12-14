import BismuthCore
@testable import BismuthKit
import CryptoKit
import Foundation
import Testing

/// The Mac half of the phone end-to-end run: a real app on the real engine and a small real model, the Phone switch on with
/// the listener on this Mac's real Tailscale address (port 11536), and a phone (the `LiveMacTests` of the BismuthMobile kit,
/// a separate process) that pairs over that address. Nothing touches the Keychain (memory stores) or Apple's push service
/// (a capturing transport). Gated by `BISMUTH_LIVE=1` and `BISMUTH_E2E_DIR`; takes the GPU, so run it under the shared lock:
/// `swift build --product bismuth-engine && BISMUTH_LIVE=1 BISMUTH_E2E_DIR=<empty folder> swift test --filter LivePhoneEndToEnd`.
///
/// Files in the folder: `link.txt` (this test, the pairing link), `attached.txt` (the phone is paired and has the window's chat
/// open), `measured.txt` (this test, the with-phone runs are done), `phone.json` and `done.txt` (the phone, finished), and
/// `mac.json` (this test, what it measured and checked).
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"
        && ProcessInfo.processInfo.environment["BISMUTH_E2E_DIR"] != nil))
struct LivePhoneEndToEndTests {
    /// Records what would have gone to APNs.
    private final class CapturingTransport: PushTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var captured: [URLRequest] = []
        var requests: [URLRequest] { lock.withLock { captured } }
        func send(_ request: URLRequest) async throws -> (Int, Data) {
            lock.withLock { captured.append(request) }
            return (200, Data())
        }
    }

    /// When a chat's streamed text (assistant and thinking, in characters) first reached each length.
    @MainActor private final class Timeline {
        var samples: [(t: Double, length: Int)] = []
        func note(_ length: Int) {
            if let last = samples.last, last.length == length { return }
            samples.append((Date().timeIntervalSince1970, length))
        }
        func firstTime(reaching length: Int) -> Double? { samples.first { $0.length >= length }?.t }
        var json: [[Double]] { samples.map { [$0.t, Double($0.length)] } }
    }

    private static func textLength(_ session: ChatSession) -> Int {
        var total = 0
        for block in session.log.blocks {
            switch block {
            case .assistantText(_, let text, _), .thinking(_, let text): total += text.count
            default: break
            }
        }
        return total
    }

    private static func engineURL(filePath: String = #filePath) -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for flavour in ["release", "debug"] {
            let url = root.appendingPathComponent(".build/\(flavour)/bismuth-engine")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return root.appendingPathComponent(".build/release/bismuth-engine")
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }

    private static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
    }

    private static func listeners(on port: UInt16) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "lsof failed: \(error)" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// One measured reply in `session`: send, then watch the text until the reply ends.
    private func measureRun(_ session: ChatSession, prompt: String, timeline: Timeline? = nil) async -> [String: Double]? {
        let before = Self.textLength(session)
        let sent = ContinuousClock.now
        session.send(prompt)
        var firstToken: Double?
        var firstAt: ContinuousClock.Instant?
        var lastLength = before
        let deadline = ContinuousClock.now + .seconds(300)
        while ContinuousClock.now < deadline {
            let length = Self.textLength(session)
            timeline?.note(length)
            if firstToken == nil, length > before {
                firstAt = ContinuousClock.now
                firstToken = Self.seconds(firstAt! - sent)
            }
            lastLength = length
            if !session.isGenerating, ContinuousClock.now - sent > .milliseconds(50) { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        timeline?.note(Self.textLength(session))
        lastLength = Self.textLength(session)
        guard let firstToken, let firstAt else { return nil }
        let streamSeconds = Self.seconds(ContinuousClock.now - firstAt)
        let chars = Double(lastLength - before)
        // The app does not report the engine's token count, so tokens are estimated at 4 characters each.
        return ["firstTokenMs": firstToken * 1000, "chars": chars,
                "estTokPerSec": streamSeconds > 0.2 ? chars / 4 / streamSeconds : 0]
    }

    private static func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }

    @Test func phoneEndToEnd() async throws {
        let env = ProcessInfo.processInfo.environment
        let dir = URL(fileURLWithPath: try #require(env["BISMUTH_E2E_DIR"]), isDirectory: true)
        let modelMatch = (env["BISMUTH_E2E_MODEL"] ?? "nemotron").lowercased()
        let fm = FileManager.default
        func exists(_ name: String) -> Bool { fm.fileExists(atPath: dir.appendingPathComponent(name).path) }
        func touch(_ name: String) { fm.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data("1".utf8)) }

        // The switch is off: nothing listens on the phone port before the test turns it on.
        let listeningBefore = Self.listeners(on: PhoneHost.port)

        let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-e2e-\(UUID().uuidString)", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let chatStore = ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true))
        let catalog = ModelCatalog(roots: .standard(home: fm.homeDirectoryForCurrentUser), cacheFile: root.appendingPathComponent("catalog.json"))
        let app = AppModel(
            engine: EngineClient(executable: Self.engineURL()), catalog: catalog,
            chats: chatStore,
            settings: SettingsStore(file: root.appendingPathComponent("settings.json")), budget: makeMemoryBudget(),
            permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root),
            tools: ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool(), ShellTool()]),
            dataDirectory: data, toolHome: root, secrets: MemorySecretStore(),
            serveStore: ServeStore(file: root.appendingPathComponent("serve.json")), serveSecrets: MemorySecretStore(),
            phoneSecrets: MemorySecretStore())
        app.sleepGuard = SleepGuard(backend: FakeSleepBackend())
        let transport = CapturingTransport()
        // A Mac cannot reach its own Tailscale address (packets to it leave through the tunnel and are dropped), so on one
        // Mac the phone half cannot connect there. `BISMUTH_E2E_LOOPBACK=1` binds the same real listener to 127.0.0.1 instead.
        let loopback = env["BISMUTH_E2E_LOOPBACK"] == "1"
        let host = loopback
            ? PhoneHost(app: app, settingsFile: data.appendingPathComponent("phone-settings.json"), phones: app.pairedPhones,
                        pairing: app.phonePairing, secrets: app.phoneSecrets, addresses: { ["127.0.0.1"] },
                        makeListener: { TCPListener(addresses: $0, port: PhoneHost.port, allowLoopbackForTests: true) },
                        pushTransport: transport)
            : PhoneHost(app: app, settingsFile: data.appendingPathComponent("phone-settings.json"), phones: app.pairedPhones,
                        pairing: app.phonePairing, secrets: app.phoneSecrets, pushTransport: transport)
        app.phoneHost = host
        await app.start()
        await app.refreshModels()
        guard let model = app.models.first(where: { $0.id.lowercased().contains(modelMatch) || $0.displayName.lowercased().contains(modelMatch) }),
              !model.isOffline else {
            await app.shutdown()
            // A missing model is a skip, not a failure: say so and end the run without recording an issue.
            print("LIVE_E2E skipped: model \(modelMatch) not found or offline")
            return
        }
        var settings = app.modelSettings(for: model)
        settings.thinking = false
        app.updateSettings(settings, for: model)
        await app.select(model: model)
        #expect(app.loadedModelID == model.id)

        var report: [String: Any] = ["model": model.displayName, "loopback": loopback, "listeningBeforeOn": listeningBefore]
        var checks: [String: Any] = [:]

        // The window's chat; its `current` must stay put for the whole run.
        app.newChat()
        let window = try #require(app.current)
        window.permissionLevel = .askFirst
        let prompts = ["Describe a bismuth crystal in two sentences.", "Name three uses of bismuth in one sentence each.",
                       "Why is bismuth crystal growth stair-stepped? Two sentences.", "Give a short poem about bismuth, four lines.",
                       "List three facts about bismuth, one per line."]
        func runFive(_ label: String, timeline: Timeline?) async -> [[String: Double]] {
            var runs: [[String: Double]] = []
            for prompt in prompts {
                if let run = await measureRun(window, prompt: prompt, timeline: timeline) { runs.append(run) }
            }
            print("LIVE_E2E \(label): \(runs)")
            return runs
        }
        // One warm-up so the model's first-use cost is in neither side.
        _ = await measureRun(window, prompt: "Say hello in one sentence.")
        let alone = await runFive("alone", timeline: nil)

        // A throw from here on must not leave the listener or the engine process running.
        do {
            // The switch goes on: the real listener on the real Tailscale address.
            let key = P256.Signing.PrivateKey()
            try app.phoneSecrets.set(key.pemRepresentation, for: PhoneHost.apnsKeyAccount)
            host.setAPNs(keyID: "E2EKEY0001", teamID: "E2ETEAM001")
            host.setEnabled(true)
            guard case .listening(let bound) = host.status else {
                await app.shutdown()
                Issue.record("the phone listener did not start: \(host.status)")
                return
            }
            report["boundAddresses"] = bound
            let whileOn = Self.listeners(on: PhoneHost.port)
            report["listenersWhileOn"] = whileOn
            if loopback {
                #expect(whileOn.contains("127.0.0.1:") && !whileOn.contains("*:"), "the phone port is bound to loopback only")
            } else {
                #expect(whileOn.contains("100."), "the phone port should be bound to the Tailscale address")
                #expect(!whileOn.contains("*:") && !whileOn.contains("127.0.0.1"), "and to nothing else")
            }
            #expect(host.pushText == "Push ready")
            let invite = host.newInvite()
            try invite.link().write(to: dir.appendingPathComponent("link.txt"), atomically: true, encoding: .utf8)

            // Everything the phone's chats stream, sampled at 2 ms.
            var timelines: [UUID: Timeline] = [:]
            let windowTimeline = Timeline()
            func sample() {
                for chatID in app.runningChatIDs {
                    guard chatID != window.id, let session = app.sessionFor(chatID) else { continue }
                    timelines[chatID, default: Timeline()].note(Self.textLength(session))
                }
            }

            let phoneDeadline = ContinuousClock.now + .seconds(600)
            while !exists("attached.txt"), ContinuousClock.now < phoneDeadline { try? await Task.sleep(for: .milliseconds(100)) }
            guard exists("attached.txt") else {
                host.setEnabled(false)
                await app.shutdown()
                Issue.record("the phone never attached (10 minutes)")
                return
            }
            report["attachedPhones"] = app.pairedPhones.phones.count

            // The same five runs with a phone attached to the window's chat.
            windowTimeline.note(Self.textLength(window))
            let attached = await runFive("attached", timeline: windowTimeline)
            touch("measured.txt")

            while !exists("done.txt"), ContinuousClock.now < phoneDeadline {
                sample()
                try? await Task.sleep(for: .milliseconds(2))
            }
            #expect(exists("done.txt"), "the phone did not finish within 10 minutes")

            // What the phone saw.
            let phoneData = (try? Data(contentsOf: dir.appendingPathComponent("phone.json"))) ?? Data()
            let phone = (try? JSONSerialization.jsonObject(with: phoneData)) as? [String: Any] ?? [:]
            report["phoneSteps"] = phone["steps"] ?? [:]

            // Mac-side facts about the phone's chat.
            await app.refreshChatList()
            let others = app.chatList.filter { $0.id != window.id }
            report["chatsBesidesWindow"] = others.count
            let phoneChatID = (phone["chatID"] as? String).flatMap(UUID.init(uuidString:)) ?? others.first?.id
            // The live session while the chat is still held, else the saved chat.
            var phoneBlocks: [StoredBlock]?
            if let id = phoneChatID {
                if let live = app.sessionFor(id) { phoneBlocks = live.log.blocks.map(StoredBlock.init) } else {
                    phoneBlocks = (try? await chatStore.load(id))?.blocks
                }
            }
            if let phoneBlocks, let phoneChatID {
                var users = 0, imageBlocks = 0, tools: [String] = [], assistantTexts: [String: String] = [:]
                var imageFilesExist = false
                for block in phoneBlocks {
                    switch block {
                    case .user(_, _, let images):
                        users += 1
                        if !images.isEmpty {
                            imageBlocks += 1
                            for image in images {
                                let file = BismuthPaths.attachmentsDirectory(chatID: phoneChatID, environment: ["BISMUTH_DATA_DIR": data.path])
                                    .appendingPathComponent(image.file)
                                if fm.fileExists(atPath: file.path) { imageFilesExist = true }
                            }
                        }
                    case .tool(_, let record): tools.append("\(record.call.name):\(record.status)")
                    case .assistant(let id, let text, _): assistantTexts[id] = text
                    default: break
                    }
                }
                checks["userBlocks"] = users
                checks["userBlocksWithImage"] = imageBlocks
                checks["imageFileInAttachments"] = imageFilesExist
                checks["toolBlocks"] = tools
                #expect(users >= 3)
                #expect(imageBlocks == 1 && imageFilesExist, "the photo is in the chat's attachments")
                #expect(tools.contains { $0.hasSuffix(":done") }, "an approved tool ran")
                // The phone's transcript after the reconnect equals the Mac's.
                if let phoneTexts = phone["assistantTexts"] as? [String: String] {
                    var mismatches: [String] = []
                    for (id, text) in phoneTexts where assistantTexts[id] != text { mismatches.append(id) }
                    checks["reconnectTranscriptMismatches"] = mismatches
                    #expect(!phoneTexts.isEmpty && mismatches.isEmpty, "the phone's final transcript matches the Mac's")
                }
            } else {
                Issue.record("the phone's chat was not found on the Mac")
            }
            #expect(app.current?.id == window.id, "the window's current chat never moved")
            checks["windowCurrentUnmoved"] = app.current?.id == window.id
            #expect(window.permissionLevel == .askFirst)

            // Pushes: the approval is there, and nothing carries chat text.
            let requests = transport.requests
            var approvals = 0
            var leaked = false
            var pushBodies: [String] = []
            let sent = (phone["sentTexts"] as? [String]) ?? []
            for request in requests {
                var everything = request.url?.absoluteString ?? ""
                for (name, value) in request.allHTTPHeaderFields ?? [:] { everything += " \(name): \(value)" }
                let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                everything += " " + body
                if let root = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any],
                   (root["aps"] as? [String: Any])?["category"] != nil { approvals += 1 }
                pushBodies.append(body)
                for text in sent where everything.contains(text) { leaked = true }
                for word in ["crystal", "shell", "glass", "circle", "story"] where body.lowercased().contains(word) { leaked = true }
            }
            report["pushesCaptured"] = requests.count
            report["pushBodies"] = pushBodies
            checks["approvalPushes"] = approvals
            checks["pushLeakedChatText"] = leaked
            #expect(approvals >= 1, "a push was captured for the approval")
            #expect(!leaked, "no push carries chat text")

            // Delay from the Mac's text to the phone's, per phone sample.
            var lags: [Double] = []
            var lagLabels: [String: Int] = [:]
            func addLags(from phoneSamples: [[Double]], mac: Timeline, label: String) {
                var n = 0
                for pair in phoneSamples where pair.count == 2 {
                    if let macTime = mac.firstTime(reaching: Int(pair[1])), pair[1] > 0 {
                        lags.append((pair[0] - macTime) * 1000)
                        n += 1
                    }
                }
                lagLabels[label] = n
            }
            if let phoneWindow = (phone["windowTimeline"] as? [[Double]]) { addLags(from: phoneWindow, mac: windowTimeline, label: "window chat runs") }
            if let phoneStream = (phone["streamTimeline"] as? [[Double]]), let id = phoneChatID, let mac = timelines[id] {
                addLags(from: phoneStream, mac: mac, label: "phone chat stream")
            }

            // The switch goes off: the listener and the poll are gone.
            host.setEnabled(false)
            try? await Task.sleep(for: .milliseconds(300))
            let after = Self.listeners(on: PhoneHost.port)
            report["listenersAfterOff"] = after
            checks["pollingAfterOff"] = host.isPolling
            #expect(after.isEmpty, "nothing listens on the phone port with the switch off")
            #expect(!host.isListening && !host.isPolling)

            func summary(_ runs: [[String: Double]]) -> [String: Any] {
                ["runs": runs.count, "firstTokenMsMedian": Self.median(runs.compactMap { $0["firstTokenMs"] }) as Any,
                 "firstTokenMsRuns": runs.compactMap { $0["firstTokenMs"] },
                 "estTokPerSecMedian": Self.median(runs.compactMap { $0["estTokPerSec"] }) as Any,
                 "estTokPerSecRuns": runs.compactMap { $0["estTokPerSec"] }]
            }
            report["alone"] = summary(alone)
            report["withPhoneAttached"] = summary(attached)
            report["tokenToPhoneLagMs"] = ["samples": lags.count, "perChat": lagLabels, "p50": Self.median(lags) as Any,
                                           "p95": Self.percentile(lags, 0.95) as Any, "max": lags.max() as Any]
            report["checks"] = checks
            let out = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try out.write(to: dir.appendingPathComponent("mac.json"))
        } catch {
            host.setEnabled(false)
            await app.shutdown()
            throw error
        }
        await app.shutdown()
        print("LIVE_E2E mac.json written")
    }
}
