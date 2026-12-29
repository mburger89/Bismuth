@testable import BismuthAgents
import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private let opus = ChatAgent(kind: .claude, model: "opus", modelName: "Opus")
private let sonnet = ChatAgent(kind: .claude, model: "sonnet", modelName: "Sonnet")
private let codex = ChatAgent(kind: .codex, model: "", modelName: "")
private let opusName = "Claude Opus \u{00B7} Leaves this Mac"
private let claudeRefusal = RemoteReply.refused("This chat belongs to Claude. Start a new chat to use a local model.")

/// One pixel.
private let png = Data(base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhWpkTQAAAABJRU5ErkJggg==")!

/// The app's conversations replaced by scripted ones: what was asked for, and the script they all follow.
@MainActor
private final class Agents {
    let script = AgentScript()
    private(set) var made = 0

    init(_ f: AppFixture) async {
        f.app.makeConversation = { [self] _, _ in
            made += 1
            return ScriptedConversation(script)
        }
        f.app.setAgentsOn(true)
        await f.app.refreshAgents()
    }
}

/// A control server with phones enabled and scripted agents.
@MainActor
private struct Rig {
    let f: AppFixture
    let server: ControlServer
    let path: URL
    let pairing: PairingCodes
    let agents: Agents

    func terminal() async throws -> TestClient {
        let client = try TestClient(path: path)
        _ = await client.hello()
        return client
    }

    func phone() async throws -> TestClient {
        let client = try TestClient(path: path)
        let reply = await client.request(.pair(code: pairing.newCode(), device: PhoneDeviceInfo(name: "Phone", topic: "app.bismuth.phone"),
                                               minVersion: RemoteProtocol.phoneVersions.lowerBound,
                                               maxVersion: RemoteProtocol.phoneVersions.upperBound))
        guard case .paired = reply else { throw PairFailed() }
        return client
    }

    /// The window's chat, given to `agent`.
    func window(_ agent: ChatAgent) throws -> ChatSession {
        f.app.choose(agent)
        let session = try #require(f.app.current)
        #expect(session.agent?.kind == agent.kind)
        return session
    }
}

private struct PairFailed: Error {}

@MainActor
private func withRig(script: [String: Any] = ["tokens": ["Hello", " world"], "delayMs": 1],
                     _ body: (Rig) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-remote-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let phones = PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: MemorySecretStore())
    let pairing = PairingCodes()
    try await withServer(script: script, phones: phones, pairing: pairing) { f, server, path in
        let agents = await Agents(f)
        try await body(Rig(f: f, server: server, path: path, pairing: pairing, agents: agents))
    }
}

private func snapshot(_ client: TestClient) async -> RemoteSnapshot? {
    if case .snapshot(let snapshot)? = await client.request(.attach(lastBlocks: 50)) { return snapshot }
    return nil
}

private func flags(_ client: TestClient, where matches: @escaping @Sendable (RemoteFlags) -> Bool) async -> RemoteFlags? {
    let event = await client.waitForEvent { if case .flagsChanged(let flags) = $0 { matches(flags) } else { false } }
    if case .flagsChanged(let flags)? = event { return flags }
    return nil
}

@MainActor
private func blocks(_ session: ChatSession) -> [String] {
    session.log.blocks.compactMap { block in
        switch block {
        case .user(_, let text, _): "user \(text)"
        case .assistantText(_, let text, _): "answer \(text)"
        case .thinking(_, let text): "thinking \(text)"
        case .tool(_, let record): "tool \(record.call.name)"
        default: nil
        }
    }
}

/// The answer text a client was sent: what its appended and changed blocks hold, with the pieces added to them.
private func answerText(_ client: TestClient) -> String {
    var texts: [String: String] = [:]
    var order: [String] = []
    for event in client.events {
        switch event {
        case .blockAppended(let sent), .blockChanged(let sent):
            guard case .assistant(let id, let text, _) = sent.block else { continue }
            if texts[id] == nil { order.append(id) }
            texts[id] = text
        case .textAppended(let id, let piece): texts[id]? += piece
        default: break
        }
    }
    return order.compactMap { texts[$0] }.joined(separator: "|")
}

@Suite(.serialized) @MainActor struct AgentRemoteTests {
    // MARK: - The name

    @Test func clientSeesTheAgentsName() async throws {
        try await withRig { rig in
            let model = try rig.f.model(AppFixture.small)
            rig.f.app.setByHand(model) { $0.thinking = true }
            let terminal = try await rig.terminal()
            let local = try #require(await snapshot(terminal))
            #expect(local.modelName == model.displayName)
            #expect(local.flags.thinking)

            // Chosen on the Mac while the terminal is attached.
            let session = try rig.window(opus)
            // Figures a local reply would have left, so that the checks for none of them can fail.
            session.contextPercent = 42
            session.replySpeed = 38
            let changed = try #require(await flags(terminal) { $0.modelName == opusName })
            #expect(changed.contextPercent == nil && changed.tokensPerSecond == nil && !changed.thinking)
            let taken = try #require(await snapshot(terminal))
            #expect(taken.modelName == opusName && taken.flags == changed)

            let phone = try await rig.phone()
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            let seen = try #require(await snapshot(phone))
            #expect(seen.modelName == opusName && seen.flags.modelName == opusName)
            #expect(seen.flags.contextPercent == nil && seen.flags.tokensPerSecond == nil && !seen.flags.thinking)

            // A change of the model on the Mac reaches both.
            rig.f.app.choose(sonnet)
            let newName = "Claude Sonnet \u{00B7} Leaves this Mac"
            #expect(await flags(terminal) { $0.modelName == newName } != nil)
            #expect(await flags(phone) { $0.modelName == newName } != nil)

            // And back to a local chat: the local model's name again.
            session.setAgent(nil)
            #expect(await flags(terminal) { $0.modelName == model.displayName && $0.thinking } != nil)
            #expect(await flags(phone) { $0.modelName == model.displayName && $0.thinking } != nil)
        }
    }

    @Test func clientsGetNoAgentModels() async throws {
        try await withRig { rig in
            _ = try rig.window(opus)
            for client in [try await rig.terminal(), try await rig.phone()] {
                guard case .models(let models)? = await client.request(.models) else { Issue.record("no models"); continue }
                #expect(!models.rows.isEmpty)
                #expect(models.rows.allSatisfy { row in rig.f.app.models.contains { $0.id == row.id } })
            }
        }
    }

    // MARK: - Reading and continuing

    @Test func clientCanContinue() async throws {
        try await withRig { rig in
            let session = try rig.window(opus)
            rig.agents.script.answer([.session("s"), .text("first answer"), .finished])
            session.send("first")
            #expect(await waitUntil { !session.isGenerating })

            let phone = try await rig.phone()
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            let read = try #require(await snapshot(phone))
            #expect(read.blocks.count == session.log.blocks.count)
            let terminal = try await rig.terminal()
            _ = await snapshot(terminal)

            // A picture, then live text, thinking and a tool row.
            #expect(await phone.request(.sendImages(text: "look", images: [ImageUpload(data: png)])) == .ok)
            #expect(await waitUntil { rig.agents.script.sent.count == 2 })
            #expect(rig.agents.script.sent[1].pictures.count == 1)
            rig.agents.script.emit(.thinking("hm"), .toolStarted(id: "t1", name: "WebSearch", input: ["query": .string("q")]),
                                   .toolFinished(id: "t1", result: "found", failed: false), .text("seen"))
            #expect(await phone.waitForEvent { if case .blockAppended(let b) = $0, case .thinking = b.block { true } else { false } } != nil)
            #expect(await phone.waitForEvent { if case .blockAppended(let b) = $0, case .tool = b.block { true } else { false } } != nil)
            #expect(await waitUntil { answerText(phone) == "seen" && answerText(terminal) == "seen" })

            // Queued while the reply runs, then steered into it.
            guard case .queued(let itemID)? = await phone.request(.send(text: "also", imagePaths: [])) else {
                Issue.record("not queued"); return
            }
            #expect(await phone.request(.steerQueued(itemID: itemID)) == .ok)
            #expect(await waitUntil { rig.agents.script.steered.map(\.text) == ["also"] })
            rig.agents.script.emit(.session("s"), .text("and that"), .finished)
            #expect(await waitUntil { !session.isGenerating })
            #expect(blocks(session).contains("user also"))

            // Run again, stop, edit.
            #expect(await phone.request(.rerun) == .ok)
            #expect(await waitUntil { rig.agents.script.sent.count == 3 })
            #expect(await phone.request(.stop) == .ok)
            #expect(await waitUntil { !session.isGenerating })
            #expect(rig.agents.script.stops == 1)
            let first = try #require(session.log.blocks.first)
            rig.agents.script.answer([.session("s2"), .text("new answer"), .finished])
            #expect(await phone.request(.edit(blockID: first.id, text: "changed")) == .ok)
            #expect(await waitUntil { !session.isGenerating })
            #expect(blocks(session) == ["user changed", "answer new answer"])

            // Stopped from the list, then deleted.
            #expect(await phone.request(.send(text: "again", imagePaths: [])) == .ok)
            #expect(await waitUntil { rig.agents.script.sent.count == 5 })
            #expect(await phone.request(.stopChat(chatID: session.id)) == .ok)
            #expect(await waitUntil { !session.isGenerating })
            #expect(await phone.request(.delete(chatID: session.id)) == .ok)
            #expect(await waitUntil { rig.f.app.sessionFor(session.id) == nil })
            #expect(rig.f.app.loadHistory.count == 1)
        }
    }

    @Test func aVideoFromTheTerminalIsRefused() async throws {
        try await withRig { rig in
            let clip = rig.f.root.appendingPathComponent("clip.mp4")
            try await LiveVideoTests.writeClip([(255, 0, 0)], seconds: 1, width: 64, height: 64, to: clip)
            let session = try rig.window(opus)
            let terminal = try await rig.terminal()
            _ = await snapshot(terminal)
            #expect(await terminal.request(.send(text: "watch", imagePaths: [clip.path])) == .refused("Claude can't watch videos."))
            #expect(rig.agents.script.sent.isEmpty)
            #expect(session.log.blocks.isEmpty)
        }
    }

    // MARK: - Local models

    @Test func pickingALocalModelIsRefused() async throws {
        try await withRig(script: ["tokens": (0..<2000).map { "w\($0) " }, "delayMs": 25]) { rig in
            let app = rig.f.app
            // A second model that fits, so a pick that got through would really switch.
            try GGUFWriter.write(to: rig.f.modelsDirectory.appendingPathComponent("other.gguf"), name: "Other Model")
            await app.refreshModels()
            let other = try rig.f.model("Other Model")
            // A local reply is running elsewhere: the refusal comes before any question about stopping it.
            let local = try #require(app.current)
            local.send("long")
            app.newChat()
            let session = try rig.window(opus)
            let chosen = app.selectedModelID, loaded = app.loadedModelID, loads = app.loadHistory.count

            let terminal = try await rig.terminal()
            _ = await snapshot(terminal)
            #expect(await terminal.request(.model(other.id)) == claudeRefusal)
            #expect(await terminal.request(.send(text: "/model \(other.displayName)", imagePaths: [])) == claudeRefusal)
            #expect(await terminal.request(.model("nothing like it")) == claudeRefusal)

            let phone = try await rig.phone()
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            for stopRunning in [false, true] {
                #expect(await phone.request(.switchModel(name: other.displayName, stopRunning: stopRunning)) == claudeRefusal)
            }
            #expect(await phone.request(.model(other.id)) == claudeRefusal)
            #expect(await phone.request(.send(text: "/model \(other.displayName)", imagePaths: [])) == claudeRefusal)
            #expect(await phone.request(.sendImages(text: "/model \(other.displayName)", images: [])) == claudeRefusal)

            // Without a name the models are still listed.
            for client in [terminal, phone] {
                for reply in [await client.request(.model("")), await client.request(.send(text: "/model", imagePaths: []))] {
                    guard case .models? = reply else { Issue.record("got \(String(describing: reply))"); continue }
                }
            }
            #expect(app.selectedModelID == chosen && app.loadedModelID == loaded && app.loadHistory.count == loads)
            #expect(session.agent == opus)
            #expect(local.isGenerating)
            local.stop()
            #expect(await waitUntil { !local.isGenerating })

            // By name for Codex.
            session.setAgent(codex)
            let codexRefusal = RemoteReply.refused("This chat belongs to Codex. Start a new chat to use a local model.")
            #expect(await terminal.request(.model(other.id)) == codexRefusal)
            #expect(await phone.request(.switchModel(name: other.displayName, stopRunning: false)) == codexRefusal)

            // A local chat picks as before.
            #expect(await phone.request(.newChat) == .ok)
            #expect(await phone.request(.switchModel(name: other.displayName, stopRunning: false)) == .ok)
            #expect(await waitUntil { app.loadedModelID == other.id })
        }
    }

    /// The window can give the phone's empty chat to an agent while the pick waits.
    @Test func aPickIsRefusedWhenTheChatChangesSidesMeanwhile() async throws {
        try await withRig { rig in
            let app = rig.f.app
            try GGUFWriter.write(to: rig.f.modelsDirectory.appendingPathComponent("other.gguf"), name: "Other Model")
            await app.refreshModels()
            let other = try rig.f.model("Other Model")
            let session = try #require(app.current)
            let phone = try await rig.phone()
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            rig.server.beforePickGuard = { session.setAgent(opus) }
            let chosen = app.selectedModelID, loads = app.loadHistory.count
            #expect(await phone.request(.switchModel(name: other.displayName, stopRunning: false)) == claudeRefusal)
            #expect(app.selectedModelID == chosen && app.loadHistory.count == loads)
        }
    }

    /// A load's notice is about the local model: it must not be written into the agent chat the window shows.
    @Test func aPhonesPickWritesNothingIntoTheWindowsAgentChat() async throws {
        try await withRig(script: ["tokens": ["x"], "templateFallback": true]) { rig in
            let app = rig.f.app
            try GGUFWriter.write(to: rig.f.modelsDirectory.appendingPathComponent("other.gguf"), name: "Other Model")
            await app.refreshModels()
            let other = try rig.f.model("Other Model")
            let session = try rig.window(opus)
            // The load of the fixture's own model may have left its notice before the chat became Claude's.
            let before = session.log.blocks
            let phone = try await rig.phone()
            #expect(await phone.request(.newChat) == .ok)
            #expect(await phone.request(.switchModel(name: other.displayName, stopRunning: false)) == .ok)
            #expect(await waitUntil { app.loadedModelID == other.id })
            #expect(session.log.blocks == before)
        }
    }

    // MARK: - Starting

    @Test func terminalMaySendTheFirstMessage() async throws {
        try await withRig { rig in
            let terminal = try await rig.terminal()
            _ = await snapshot(terminal)
            let session = try rig.window(opus)
            #expect(await flags(terminal) { $0.modelName == opusName } != nil)
            rig.agents.script.answer([.session("s"), .text("hello back"), .finished])
            #expect(await terminal.request(.send(text: "hello", imagePaths: [])) == .ok)
            #expect(await waitUntil { !session.isGenerating && blocks(session) == ["user hello", "answer hello back"] })
            #expect(await waitUntil { answerText(terminal) == "hello back" })
            // A new chat from the terminal is a local one.
            #expect(await terminal.request(.newChat) == .ok)
            #expect(rig.f.app.current?.agent == nil)
        }
    }

    @Test func phoneNewChatIsLocal() async throws {
        try await withRig { rig in
            let session = try rig.window(opus)
            let phone = try await rig.phone()
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            #expect(await phone.request(.newChat) == .ok)
            let mine = try #require(await snapshot(phone))
            #expect(mine.chatID != session.id)
            #expect(rig.f.app.sessionFor(mine.chatID)?.agent == nil)
            #expect(mine.modelName == rig.f.app.currentModel?.displayName)
            #expect(session.agent == opus)
        }
    }

    /// The released phone app flips its thinking switch unless the Mac refuses, and shows only refusals.
    @Test func aPhoneIsRefusedWhatAnAgentChatDoesNotHave() async throws {
        try await withRig { rig in
            let session = try rig.window(opus)
            let phone = try await rig.phone()
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            let line = RemoteReply.refused("Not available in chats with Claude.")
            #expect(await phone.request(.thinking(true)) == line)
            #expect(await phone.request(.editCard(.goal("X"))) == line)
            #expect(await phone.request(.clearTask) == line)
        }
    }

    /// The phone and the terminal show what the Mac sends: for a Codex chat, its name everywhere.
    @Test func clientsSeeCodex() async throws {
        try await withRig { rig in
            let clip = rig.f.root.appendingPathComponent("clip.mp4")
            try await LiveVideoTests.writeClip([(255, 0, 0)], seconds: 1, width: 64, height: 64, to: clip)
            let terminal = try await rig.terminal()
            _ = await snapshot(terminal)
            let session = try rig.window(ChatAgent(kind: .codex, model: "gpt-x", modelName: "X"))
            #expect(await flags(terminal) { $0.modelName == "Codex X \u{00B7} Leaves this Mac" } != nil)
            _ = await snapshot(terminal)

            #expect(await terminal.request(.send(text: "watch", imagePaths: [clip.path])) == .refused("Codex can't watch videos."))
            #expect(await terminal.request(.thinking(true)) == .line("Not available in chats with Codex."))

            let phone = try await rig.phone()
            #expect(await phone.request(.open(chatID: session.id)) == .ok)
            let line = RemoteReply.refused("Not available in chats with Codex.")
            #expect(await phone.request(.thinking(true)) == line)
            #expect(await phone.request(.editCard(.goal("X"))) == line)
            #expect(await phone.request(.clearTask) == line)
            _ = await snapshot(phone)

            #expect(await phone.request(.send(text: "hello", imagePaths: [])) == .ok)
            #expect(await waitUntil { rig.agents.script.sent.count == 1 })
            // A search is sent when it starts, and changed when its query is known.
            rig.agents.script.emit(.session("th"), .toolStarted(id: "w1", name: "web_search", input: ["query": .string("")]))
            #expect(await phone.waitForEvent { if case .blockAppended(let b) = $0, case .tool = b.block { true } else { false } } != nil)
            rig.agents.script.emit(.toolStarted(id: "w1", name: "web_search", input: ["query": .string("swift")]))
            for client in [phone, terminal] {
                #expect(await client.waitForEvent {
                    if case .blockChanged(let b) = $0, case .tool(_, let record) = b.block {
                        record.call.arguments["query"] == .string("swift") && record.status == .running
                    } else { false }
                } != nil)
            }
            rig.agents.script.emit(.toolFinished(id: "w1", result: "found", failed: false), .text("hello back"), .finished)
            #expect(await waitUntil {
                !session.isGenerating && blocks(session) == ["user hello", "tool web_search", "answer hello back"]
            })
            #expect(await waitUntil { answerText(phone) == "hello back" })
        }
    }

    // MARK: - The local model server

    @Test func serverListsNoAgents() async throws {
        try await withRig { rig in
            _ = try rig.window(opus)
            let host = ServeHost(app: rig.f.app, port: 0, requiredKey: nil)
            let port = try await host.start()
            defer { host.stop() }

            let list = try #require(ServeTestClient(port: port))
            list.send(ServeTestClient.http("GET", "/v1/models", port: port))
            let listed = try #require(await list.response())
            #expect(listed.status == 200)
            for word in ["claude", "codex", "opus", "sonnet"] { #expect(!listed.body.lowercased().contains(word), "\(word)") }

            for path in ["/v1/chat/completions", "/v1/responses"] {
                for name in ["Claude Opus", "claude", "opus", "codex"] {
                    let client = try #require(ServeTestClient(port: port))
                    let body = path.hasSuffix("responses")
                        ? #"{"model":"\#(name)","input":"hi"}"#
                        : #"{"model":"\#(name)","messages":[{"role":"user","content":"hi"}]}"#
                    client.send(ServeTestClient.http("POST", path, port: port, body: body))
                    let response = try #require(await client.response())
                    #expect(response.status == 404, "\(path) \(name)")
                }
            }
            // "current" is the local model, though the window's chat is an agent's.
            let client = try #require(ServeTestClient(port: port))
            client.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port,
                                             body: #"{"model":"current","messages":[{"role":"user","content":"hi"}]}"#))
            let answered = try #require(await client.response())
            #expect(answered.status == 200 && answered.body.contains("Hello"))
            #expect(rig.agents.made == 0 && rig.agents.script.sent.isEmpty)
        }
    }
}
