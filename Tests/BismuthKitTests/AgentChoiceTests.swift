@testable import BismuthAgents
import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// A conversation that starts no program: it records what was done to it.
private actor FakeConversation: AgentConversation {
    private(set) var closed = false
    private let closing: Duration

    init(closing: Duration = .zero) { self.closing = closing }

    func send(_ message: AgentMessage) -> AsyncStream<AgentEvent> {
        AsyncStream {
            $0.yield(.finished)
            $0.finish()
        }
    }
    func steer(_ message: AgentMessage) async -> Bool { false }
    func stop() async {}
    func close() async {
        try? await Task.sleep(for: closing)
        closed = true
    }
}

@MainActor
private final class Conversations {
    var made: [(agent: ChatAgent, resume: Bool, conversation: FakeConversation)] = []
    var closing: Duration = .zero

    func inject(into app: AppModel) {
        app.makeConversation = { [self] agent, resume in
            let conversation = FakeConversation(closing: closing)
            made.append((agent, resume, conversation))
            return conversation
        }
    }
}

/// A launcher that finds only what a test put into the fixture's own `bin`, never a program installed on this Mac.
@MainActor
private final class Programs {
    private(set) var launchersMade = 0
    let bin: URL
    let calls: URL

    init(_ f: AppFixture) throws {
        bin = f.root.appendingPathComponent("agent-bin", isDirectory: true)
        calls = f.root.appendingPathComponent("agent-calls")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let data = f.app.dataDirectory, home = f.root, path = bin.path
        f.app.makeLauncher = { [weak self] in
            if let self { launchersMade += 1 } else { Issue.record("the stand-in programs are gone") }
            return AgentLauncher(dataDirectory: data, home: home, loginPath: { path }, extraFolders: [])
        }
    }

    /// A stand-in for `claude auth status`.
    func installClaude(loggedIn: Bool = true, seconds: Double = 0, answer: String? = nil) throws {
        // Its version, which a status check asks too, is not counted.
        try install("claude", """
        [ "$1" = --version ] && exit 0
        echo run >> '\(calls.path)'
        /bin/sleep \(seconds)
        echo '\(answer ?? "{\"loggedIn\":\(loggedIn)}")'
        """)
    }

    /// A stand-in for `codex login status`.
    func installCodex(loggedIn: Bool = true) throws {
        try install("codex", "[ \"$*\" = 'login status' ] && exit \(loggedIn ? 0 : 1)\nexit 2")
    }

    func install(_ name: String, _ body: String) throws {
        let file = bin.appendingPathComponent(name)
        try "#!/bin/sh\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    var runs: Int { ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").count }
}

/// One pixel.
private let png = Data(base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhWpkTQAAAABJRU5ErkJggg==")!

private let opus = ChatAgent(kind: .claude, model: "opus", modelName: "Opus")
private let sonnet = ChatAgent(kind: .claude, model: "sonnet", modelName: "Sonnet")
private let codex = ChatAgent(kind: .codex, model: "", modelName: "")

@MainActor
private func on(_ f: AppFixture) async -> Conversations {
    let conversations = Conversations()
    conversations.inject(into: f.app)
    f.app.setAgentsOn(true)
    await f.app.refreshAgents()
    return conversations
}

/// Puts a sent message into the open chat without any reply.
@MainActor
@discardableResult
private func said(_ f: AppFixture, _ text: String = "hello") -> ChatSession {
    let session = f.app.current!
    session.log.appendUser(text)
    f.app.persist(session)
    return session
}

@MainActor
private func draftPicture(_ f: AppFixture, in session: ChatSession) throws -> ImageAttachment {
    let file = try f.app.attachmentStore.save(png, ext: "png", chatID: session.id)
    let image = ImageAttachment(name: "p.png", file: file, pixelWidth: 1, pixelHeight: 1, byteCount: png.count)
    session.ui.composer.attachments = [image]
    return image
}

private func exists(_ store: AttachmentStore, _ chat: UUID, _ file: String) -> Bool {
    FileManager.default.fileExists(atPath: store.url(chatID: chat, file: file).path)
}

@MainActor
private func notices(_ session: ChatSession) -> [String] {
    session.log.blocks.compactMap { if case .notice(_, _, let text) = $0 { text } else { nil } }
}

@Suite(.serialized) @MainActor struct AgentChoiceTests {
    @Test func offMeansNothingRuns() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            try programs.installClaude()
            var stored = ChatRecord(blocks: [.user(id: "u1", text: "hello")])
            stored.agent = opus
            try await f.chats.save(stored)

            await f.app.start()
            f.app.pickerOpen = true
            await f.app.refreshAgents()   // what Settings calls
            await f.app.open(stored.id)
            f.app.current?.send("again")
            _ = await waitUntil { f.app.current?.isGenerating == false }
            f.app.choose(opus)

            #expect(!f.app.agentsOn)
            #expect(f.app.agentWebSearch)
            #expect(f.app.agentRows.isEmpty)
            #expect(f.app.agentStatus.isEmpty)
            #expect(f.app.current?.openConversation() == nil)
            #expect(f.app.current?.agent == opus)
            #expect(programs.launchersMade == 0)
            #expect(programs.runs == 0)
        }
    }

    @Test func theSwitchesAreRemembered() async throws {
        try await withFixture { f in
            f.app.setAgentsOn(true)
            f.app.setAgentWebSearch(false)
            f.app.noteCodexModels([AgentModel(id: "gpt-x", name: "X")])
            await f.app.flushSaves()
            let next = f.relaunch()
            await next.start()
            #expect(next.agentsOn)
            #expect(!next.agentWebSearch)
            #expect(next.codexModels == [AgentModel(id: "gpt-x", name: "X")])
            await next.shutdown()
        }
    }

    @Test func rowsNeedTheProgram() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            _ = await on(f)
            #expect(f.app.agentStatus == [.claude: .notInstalled, .codex: .notInstalled])
            #expect(f.app.agentRows.isEmpty)

            try programs.installClaude(loggedIn: false)
            await f.app.refreshAgents()
            #expect(f.app.agentStatus == [.claude: .notSignedIn, .codex: .notInstalled])
            #expect(f.app.agentRows.map(\.title) == ["Claude Opus", "Claude Sonnet", "Claude Haiku", "Claude Fable"])
            #expect(f.app.agentRows.map(\.model) == ["opus", "sonnet", "haiku", "fable"])

            try programs.installClaude()
            await f.app.refreshAgents()
            #expect(f.app.agentStatus[.claude] == .ready)

            try programs.installCodex(loggedIn: false)
            await f.app.refreshAgents()
            #expect(f.app.agentStatus[.codex] == .notSignedIn)
            try programs.installCodex()
            await f.app.refreshAgents()
            #expect(f.app.agentStatus[.codex] == .ready)
            #expect(f.app.agentRows.dropFirst(4).map(\.title) == ["Codex"])
            f.app.noteCodexModels([AgentModel(id: "gpt-x", name: "X")])
            #expect(f.app.agentRows.dropFirst(4).map(\.title) == ["Codex X"])
            #expect(f.app.agentRows.last?.model == "gpt-x")

            f.app.setAgentsOn(false)
            #expect(f.app.agentRows.isEmpty)
            #expect(f.app.agentStatus.isEmpty)
        }
    }

    @Test func anUnclearSignInCountsAsReady() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            try programs.installClaude(answer: "nonsense")
            _ = await on(f)
            #expect(f.app.agentStatus[.claude] == .ready)
        }
    }

    @Test func refreshesShareOneRun() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            try programs.installClaude(seconds: 0.2)
            f.app.setAgentsOn(true)   // starts a run of its own
            async let one: Void = f.app.refreshAgents()
            async let two: Void = f.app.refreshAgents()
            _ = await (one, two)
            #expect(programs.runs == 1)
            #expect(programs.launchersMade == 1)
            #expect(f.app.agentStatus[.claude] == .ready)
        }
    }

    /// Neither program's answer waits for the other's.
    @Test func aSlowClaudeDoesNotHoldCodexBack() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            try programs.installClaude(seconds: 2)
            try programs.installCodex()
            f.app.setAgentsOn(true)
            let run = Task { await f.app.refreshAgents() }
            #expect(await waitUntil { f.app.agentStatus[.codex] == .ready })
            #expect(f.app.agentStatus[.claude] == .checking)
            await run.value
            #expect(f.app.agentStatus[.claude] == .ready)
        }
    }

    /// Both are asked at once, so both have to be ended.
    @Test func switchingOffEndsBothChecks() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            try programs.installClaude(seconds: 30)
            try programs.install("codex", "echo run >> '\(programs.calls.path)'\n/bin/sleep 30")
            f.app.setAgentsOn(true)
            #expect(await waitUntil { programs.runs == 2 })
            let start = ContinuousClock.now
            f.app.setAgentsOn(false)
            await f.app.waitForClosedConversations()
            #expect(ContinuousClock.now - start < .seconds(5))
            #expect(f.app.agentStatus.isEmpty)
        }
    }

    @Test func switchingOffDuringARunLeavesNothing() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            try programs.installClaude(seconds: 0.5)
            f.app.setAgentsOn(true)
            let run = Task { await f.app.refreshAgents() }
            #expect(await waitUntil { programs.runs == 1 })
            f.app.setAgentsOn(false)
            await run.value
            #expect(f.app.agentStatus.isEmpty)
            #expect(f.app.agentRows.isEmpty)
        }
    }

    /// Between the two agents, either way: a new chat with the draft, and the old one keeps its agent and its words.
    @Test func crossingFromClaudeToCodexStartsANewChat() async throws {
        try await withFixture { f in
            _ = await on(f)
            let gpt = ChatAgent(kind: .codex, model: "gpt-x", modelName: "X")
            f.app.choose(opus)
            var from = opus
            for (to, draft) in [(gpt, "one"), (opus, "two")] {
                let old = said(f)
                old.agent?.session = "theirs"
                let blocks = old.log.blocks
                old.ui.composer.draft = draft
                let picture = try draftPicture(f, in: old)
                f.app.choose(to)
                let new = try #require(f.app.current)
                #expect(new !== old)
                // Nothing of the other agent's conversation comes along.
                #expect(new.agent == to)
                #expect(new.log.blocks.isEmpty)
                #expect(new.ui.composer.draft == draft)
                #expect(new.ui.composer.attachments == [picture])
                #expect(old.agent?.kind == from.kind)
                #expect(old.agent?.session == "theirs")
                #expect(old.log.blocks == blocks)
                #expect(old.ui.composer.draft.isEmpty)
                new.ui.composer.attachments = []
                from = to
            }
        }
    }

    /// The programs' own conversations: each agent gets its kind.
    @Test func eachAgentGetsItsOwnConnection() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            // The launcher it gives out is made on first need, so it has to live that long.
            defer { withExtendedLifetime(programs) {} }
            f.app.setAgentsOn(true)
            #expect(f.app.programConversation(codex, resume: false) is CodexConversation)
            #expect(f.app.programConversation(opus, resume: false) is ClaudeConversation)
        }
    }

    /// What the program is started with and asked for: the chat's model, its saved thread, and the web search switch.
    @Test func codexGetsItsOwnConnection() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            defer { withExtendedLifetime(programs) {} }
            let arguments = f.root.appendingPathComponent("codex-arguments")
            let requests = f.root.appendingPathComponent("codex-requests")
            try programs.install("codex", """
            case "$*" in
            'features list') for name in shell_tool unified_exec hooks plugins; do echo "$name stable true"; done ;;
            *'mcp list'*) echo '[]' ;;
            'login status') exit 0 ;;
            app-server*)
              echo "$*" > '\(arguments.path)'
              while read -r line; do
                echo "$line" >> '\(requests.path)'
                case "$line" in
                *'"initialize"'*) echo '{"id":1,"result":{}}' ;;
                *'"model/list"'*) echo '{"id":2,"result":{"data":[],"nextCursor":null}}' ;;
                *'"skills/list"'*) echo '{"id":3,"result":{"data":[{"skills":[]}]}}' ;;
                *'"thread/resume"'*) echo '{"id":4,"result":{"thread":{"id":"th-9"}}}' ;;
                *'"turn/start"'*)
                  echo '{"id":5,"result":{"turn":{"id":"u1"}}}'
                  echo '{"method":"turn/completed","params":{"threadId":"th-9","turn":{"id":"u1","status":"completed"}}}' ;;
                esac
              done ;;
            *) exit 9 ;;
            esac
            """)
            f.app.setAgentsOn(true)
            f.app.setAgentWebSearch(false)
            await f.app.refreshAgents()
            f.app.choose(ChatAgent(kind: .codex, model: "gpt-x", modelName: "X"))
            let session = try #require(f.app.current)
            session.agent?.session = "th-9"
            session.send("hi")
            #expect(await waitUntil { !session.isGenerating })
            #expect(notices(session).isEmpty)

            let started = try String(contentsOf: arguments, encoding: .utf8)
            #expect(started.hasPrefix("app-server "))
            #expect(started.contains("web_search=\"disabled\""))
            let asked = try String(contentsOf: requests, encoding: .utf8).split(separator: "\n")
                .compactMap { JSONValue.parse(Data($0.utf8)) }
            #expect(!asked.contains { $0["method"]?.stringValue == "thread/start" })
            let resumed = try #require(asked.first { $0["method"]?.stringValue == "thread/resume" })
            #expect(resumed["params"]?["threadId"]?.stringValue == "th-9")
            #expect(resumed["params"]?["model"]?.stringValue == "gpt-x")
            await f.app.shutdown()
        }
    }

    @Test func codexThatCannotBeLimitedSaysSoInTheChat() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            defer { withExtendedLifetime(programs) {} }
            try programs.install("codex", """
            case "$*" in
            'features list') echo 'web_search stable true' ;;
            *'mcp list'*) echo '[]' ;;
            'login status') exit 0 ;;
            *) exit 9 ;;
            esac
            """)
            f.app.setAgentsOn(true)
            await f.app.refreshAgents()
            f.app.choose(codex)
            let session = try #require(f.app.current)
            session.send("hi")
            #expect(await waitUntil { !session.isGenerating })
            #expect(notices(session) == ["This version of Codex can't be limited to chatting, so it wasn't started."])
            await f.app.shutdown()
        }
    }

    /// Codex's own choice keeps its row only in the open chat that uses it; no model is guessed for that chat.
    @Test func thePlainCodexRowStaysInItsOwnChat() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            try programs.installCodex()
            _ = await on(f)
            f.app.choose(codex)
            let session = said(f)
            #expect(f.app.agentRows.map(\.model) == [""])
            f.app.noteCodexModels([AgentModel(id: "a", name: "A"), AgentModel(id: "b", name: "B")])
            #expect(f.app.agentRows.map(\.model) == ["", "a", "b"])
            #expect(f.app.agentRows.first?.title == "Codex")

            // Tapping it changes nothing; a model row takes its place.
            f.app.choose(codex)
            #expect(f.app.current === session && session.agent == codex)
            f.app.choose(ChatAgent(kind: .codex, model: "b", modelName: "B"))
            #expect(f.app.current === session)
            #expect(f.app.agentRows.map(\.model) == ["a", "b"])
            f.app.newChat()
            #expect(f.app.agentRows.map(\.model) == ["a", "b"])
        }
    }

    @Test func emptyChatSwitchesInPlace() async throws {
        try await withFixture { f in
            _ = await on(f)
            await f.app.refreshModels()
            let session = try #require(f.app.current)
            session.ui.composer.draft = "typed"
            f.app.pickerOpen = true
            f.app.choose(opus)
            #expect(f.app.current === session)
            #expect(session.agent == opus)
            #expect(!f.app.pickerOpen)
            f.app.choose(codex)
            #expect(session.agent == codex)
            await f.app.choose(try f.model(AppFixture.small))
            #expect(f.app.current === session)
            #expect(session.agent == nil)
            #expect(session.ui.composer.draft == "typed")
            #expect(f.app.selectedModelID == (try f.model(AppFixture.small)).id)
        }
    }

    @Test func crossingStartsANewChatAndKeepsTheDraft() async throws {
        try await withFixture { f in
            _ = await on(f)
            await f.app.refreshModels()
            let local = said(f)
            let blocks = local.log.blocks
            let picture = try draftPicture(f, in: local)
            local.ui.composer.draft = "unsent"

            f.app.choose(opus)
            let claude = try #require(f.app.current)
            #expect(claude !== local)
            #expect(claude.agent == opus)
            #expect(claude.log.blocks.isEmpty)
            #expect(claude.ui.composer.draft == "unsent")
            #expect(claude.ui.composer.attachments == [picture])
            #expect(local.ui.composer.draft.isEmpty)
            #expect(local.ui.composer.attachments.isEmpty)
            #expect(local.agent == nil)
            #expect(local.log.blocks == blocks)
            #expect(exists(f.app.attachmentStore, claude.id, picture.file))
            // The launch sweep must not take the draft's file.
            await f.app.sweepOrphanAttachments(recentWindow: 0)
            #expect(exists(f.app.attachmentStore, claude.id, picture.file))

            // Between the two agents.
            said(f)
            claude.ui.composer.draft = "two"
            f.app.choose(codex)
            let other = try #require(f.app.current)
            #expect(other !== claude)
            #expect(other.agent == codex)
            #expect(other.ui.composer.draft == "two")
            #expect(claude.agent == opus)

            // And back to a local model.
            said(f)
            other.ui.composer.draft = "three"
            let second = try draftPicture(f, in: other)
            await f.app.choose(try f.model(AppFixture.small))
            let back = try #require(f.app.current)
            #expect(back !== other)
            #expect(back.agent == nil)
            #expect(back.ui.composer.draft == "three")
            #expect(back.ui.composer.attachments == [second])
            #expect(exists(f.app.attachmentStore, back.id, second.file))
            #expect(other.agent == codex)
            #expect(f.app.selectedModelID == (try f.model(AppFixture.small)).id)
        }
    }

    @Test func aPictureStillComingInGoesAlong() async throws {
        try await withFixture { f in
            _ = await on(f)
            let local = said(f)
            local.ui.composer.host = local
            local.ui.composer.recognizer = { _ in "words" }
            local.ui.composer.attach(data: png, typeHint: "public.png", name: "p")
            #expect(local.ui.composer.pending == 1)
            f.app.choose(opus)
            let claude = try #require(f.app.current)
            #expect(await waitUntil { claude.ui.composer.attachments.count == 1 && !claude.ui.composer.isBusy })
            let picture = try #require(claude.ui.composer.attachments.first)
            #expect(exists(f.app.attachmentStore, claude.id, picture.file))
            #expect(!exists(f.app.attachmentStore, local.id, picture.file))
            #expect(local.ui.composer.attachments.isEmpty)
        }
    }

    /// Send pressed while a picture is still being read, then another side chosen: nothing goes there by itself.
    @Test func aWaitingSendDoesNotCrossOver() async throws {
        try await withFixture { f in
            _ = await on(f)
            let session = try #require(f.app.current)
            let composer = session.ui.composer
            composer.host = session
            composer.recognizer = { _ in
                try? await Task.sleep(for: .milliseconds(200))
                return "words"
            }
            composer.draft = "for this side only"
            composer.attach(data: png, typeHint: "public.png", name: "p")
            composer.send()
            f.app.choose(opus)
            try await Task.sleep(for: .milliseconds(500))
            #expect(session.log.blocks.isEmpty)
            #expect(composer.draft == "for this side only")
            #expect(composer.attachments.count == 1)
        }
    }

    @Test func sameAgentKeepsTheChat() async throws {
        try await withFixture { f in
            let conversations = await on(f)
            let session = said(f)
            session.agent = opus
            session.agent?.session = "kept"
            _ = session.openConversation()
            #expect(conversations.made.count == 1)
            #expect(conversations.made[0].resume)

            f.app.choose(opus)   // the same model: nothing changes
            #expect(await conversations.made[0].conversation.closed == false)

            session.ui.composer.draft = "stays"
            f.app.choose(sonnet)
            #expect(f.app.current === session)
            #expect(session.agent == ChatAgent(kind: .claude, model: "sonnet", modelName: "Sonnet", session: "kept"))
            #expect(session.ui.composer.draft == "stays")
            await f.app.waitForClosedConversations()
            #expect(await conversations.made[0].conversation.closed)
            _ = session.openConversation()
            #expect(conversations.made.count == 2)
            #expect(conversations.made[1].agent.model == "sonnet")
            await f.app.flushSaves()
            let saved = try await f.chats.load(session.id)
            #expect(saved.agent?.model == "sonnet")
        }
    }

    @Test func newChatIsLocal() async throws {
        try await withFixture { f in
            let conversations = await on(f)
            f.app.choose(opus)
            let session = try #require(f.app.current)
            _ = session.openConversation()
            f.app.newChat()   // the empty chat is reused
            #expect(f.app.current === session)
            #expect(session.agent == nil)
            await f.app.waitForClosedConversations()
            #expect(await conversations.made[0].conversation.closed)

            f.app.choose(opus)
            said(f)
            f.app.newChat()
            #expect(f.app.current !== session)
            #expect(f.app.current?.agent == nil)
            #expect(session.agent == opus)
        }
    }

    @Test func agentSurvivesReopen() async throws {
        try await withFixture { f in
            var stored = ChatRecord(blocks: [.user(id: "u1", text: "hello")])
            stored.agent = ChatAgent(kind: .claude, model: "opus", modelName: "Opus", session: "abc")
            try await f.chats.save(stored)

            await f.app.open(stored.id)
            let session = try #require(f.app.current)
            #expect(session.agent == stored.agent)
            f.app.persist(session)
            await f.app.flushSaves()
            let saved = try await f.chats.load(stored.id)
            #expect(saved.agent == stored.agent)

            let next = f.relaunch()
            await next.open(stored.id)
            #expect(next.current?.agent == stored.agent)
            await next.shutdown()
        }
    }

    @Test func turningOffClosesConversations() async throws {
        try await withFixture { f in
            let conversations = await on(f)
            f.app.choose(opus)
            let session = said(f)
            let first = try #require(session.openConversation())
            #expect(session.openConversation() === first)
            session.startRun { _ in
                while !session.stopRequested { try? await Task.sleep(for: .milliseconds(5)) }
                session.finishReply()
            }
            f.app.setAgentsOn(false)
            #expect(await waitUntil { !session.isGenerating })
            await f.app.waitForClosedConversations()
            #expect(await conversations.made[0].conversation.closed)
            #expect(session.openConversation() == nil)
            #expect(session.agent == opus)
            #expect(session.log.blocks.count >= 1)

            f.app.setAgentsOn(true)
            _ = session.openConversation()
            #expect(conversations.made.count == 2)
        }
    }

    @Test func deletingAndLeavingAChatCloseItsConversation() async throws {
        try await withFixture { f in
            let conversations = await on(f)
            f.app.choose(opus)
            let first = said(f)
            _ = first.openConversation()
            f.app.newChat()   // nobody holds the first chat now
            await f.app.waitForClosedConversations()
            #expect(await conversations.made[0].conversation.closed)

            f.app.choose(opus)
            let second = said(f)
            _ = second.openConversation()
            await f.app.delete(second.id)
            #expect(await conversations.made[1].conversation.closed)
        }
    }

    @Test func shutdownClosesConversations() async throws {
        try await withFixture { f in
            let conversations = await on(f)
            f.app.choose(opus)
            let session = said(f)
            _ = session.openConversation()
            await f.app.shutdown()
            #expect(await conversations.made[0].conversation.closed)
            #expect(session.openConversation() == nil)
        }
    }

    @Test func webSearchChangeMakesANewConversation() async throws {
        try await withFixture { f in
            let conversations = await on(f)
            f.app.choose(opus)
            let session = said(f)
            _ = session.openConversation()
            f.app.setAgentWebSearch(false)
            _ = session.openConversation()
            #expect(conversations.made.count == 2)
            await f.app.waitForClosedConversations()
            #expect(await conversations.made[0].conversation.closed)
        }
    }

    @Test func localSwitchLeavesAgentRepliesAlone() async throws {
        try await withFixture { f in
            let conversations = await on(f)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            f.app.choose(opus)
            let session = said(f)
            _ = session.openConversation()
            var release = false
            session.startRun { _ in
                while !release, !session.stopRequested { try? await Task.sleep(for: .milliseconds(5)) }
                session.finishReply()
            }
            await f.app.select(model: try f.model(AppFixture.medium))
            #expect(session.isGenerating)
            #expect(!session.stopRequested)
            #expect(session.switchModel(matching: "Small Model") == nil)   // not counted as a reply that stops
            #expect(await conversations.made[0].conversation.closed == false)
            release = true
            #expect(await waitUntil { !session.isGenerating })
            #expect(!notices(session).contains(AppModel.modelChangedNotice))
        }
    }

    /// No way of asking for a reply in an agent chat reaches a local model.
    @Test func anAgentChatNeverReachesALocalModel() async throws {
        try await withFixture { f in
            _ = await on(f)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            f.app.choose(opus)
            let session = try #require(f.app.current)
            var generates = 0
            session.beforeGenerate = { generates += 1 }
            let loads = f.app.loadHistory.count
            func ended() async { _ = await waitUntil { !session.isGenerating } }

            session.send("one")
            #expect(session.working?.wait == .reading)   // no model is waited for
            await ended()
            #expect(session.send("two", images: []) == nil)
            await ended()
            #expect(session.submit("three", images: []) == .sent)
            await ended()
            #expect(session.submit("four", images: [], by: .connection(1)) == .sent)
            await ended()
            session.rerunLast()
            await ended()
            let last = session.log.blocks.reversed().compactMap { if case .user(let id, _, _) = $0 { id } else { nil } }.first
            session.edit(try #require(last), newText: "five")
            await ended()
            session.startRun { _ in
                _ = session.submit("queued", images: [])
                _ = session.steerQueued(session.queue.items[0].id)
                session.finishReply()
            }
            await ended()
            #expect(await waitUntil { !session.isGenerating && session.queue.isEmpty })
            #expect(session.compact(hint: nil) == "Not available in chats with Claude.")
            session.continueReply()
            await ended()

            let texts = session.log.blocks.compactMap { if case .user(_, let text, _) = $0 { text } else { nil } }
            #expect(texts == ["one", "two", "three", "five", "queued"])
            #expect(notices(session).isEmpty)
            #expect(generates == 0)
            #expect(f.app.loadHistory.count == loads)
        }
    }

    /// The local model's limits say nothing about what an agent takes.
    @Test func picturesAreNotJudgedByTheLocalModel() async throws {
        try await withFixture { f in
            _ = await on(f)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            f.app.choose(opus)
            #expect(f.app.current?.imageNotice() == nil)
        }
    }

    // MARK: - A message and its side

    /// A terminal's picture takes a while to come in; meanwhile the window changes what the empty chat is.
    @Test func aWaitingClientSendDoesNotChangeSides() async throws {
        enum Change: CaseIterable { case toAgent, toLocal, newChat }
        for change in Change.allCases {
            try await withServer { f, server, path in
                _ = await on(f)
                if change != .toAgent { f.app.choose(opus) }
                let session = try #require(f.app.current)
                let file = f.root.appendingPathComponent("p.png")
                try png.write(to: file)
                server.beforeSendGuard = {
                    switch change {
                    case .toAgent: f.app.choose(opus)
                    case .toLocal:
                        do { await f.app.choose(try f.model(AppFixture.small)) } catch { Issue.record(error) }
                    case .newChat: f.app.newChat()
                    }
                }
                let client = try TestClient(path: path)
                _ = await client.hello()
                let reply = await client.request(.send(text: "look", imagePaths: [file.path]))
                #expect(reply == .refused("The chat changed; send again."), "\(change)")
                #expect(session.log.blocks.isEmpty, "\(change)")
                let folder = f.app.attachmentStore.url(chatID: session.id, file: "x").deletingLastPathComponent().path
                #expect(await waitUntil { ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).isEmpty })
            }
        }
    }

    @Test func editingAnAgentChatThatCannotBeAnsweredLosesNothing() async throws {
        try await withFixture { f in
            _ = await on(f)
            // No program to be had, as for Codex in this version.
            f.app.makeConversation = { _, _ in UnavailableConversation() }
            f.app.choose(opus)
            let session = try #require(f.app.current)
            var pictures: [ImageAttachment] = []
            for text in ["one", "two", "three"] {
                let image = try draftPicture(f, in: session)
                session.ui.composer.attachments = []
                pictures.append(image)
                #expect(session.send(text, images: [image]) == nil)
                _ = await waitUntil { !session.isGenerating }
            }
            @MainActor func messages() -> [String] {
                session.log.blocks.compactMap { if case .user(_, let text, _) = $0 { text } else { nil } }
            }
            let first = try #require(session.log.blocks.first?.id)
            session.edit(first, newText: "one, edited")
            _ = await waitUntil { !session.isGenerating }
            session.rerunLast()
            _ = await waitUntil { !session.isGenerating }
            await f.app.flushSaves()
            try await Task.sleep(for: .milliseconds(100))   // files are deleted off the main actor
            #expect(messages() == ["one, edited", "two", "three"])
            #expect(pictures.allSatisfy { exists(f.app.attachmentStore, session.id, $0.file) })
            #expect(notices(session).last == AgentFailure.notInstalled.line(.claude))
            let saved = try await f.chats.load(session.id)
            #expect(saved.blocks.compactMap(\.searchableText) == ["one, edited", "two", "three"])
        }
    }

    @Test func agentRepliesAreNotCountedAsStopped() async throws {
        try await withServer(selectModel: false) { f, server, _ in
            _ = await on(f)
            await f.app.refreshModels()
            f.app.choose(opus)
            let session = said(f)
            var release = false
            @MainActor func run(_ chat: ChatSession) {
                chat.startRun { chat in
                    while !release, !chat.stopRequested { try? await Task.sleep(for: .milliseconds(5)) }
                    chat.finishReply()
                }
            }
            run(session)
            #expect(await server.runningRepliesStopped(by: AppFixture.small) == 0)
            let local = f.app.newSession(by: .connection(7))
            run(local)
            #expect(await server.runningRepliesStopped(by: AppFixture.small) == 1)
            release = true
            #expect(await waitUntil { !session.isGenerating && !local.isGenerating })

            release = false
            run(session)
            // Nor is it stopped by a `/model` typed into its chat: that pick is refused, and nothing is loaded.
            let host = RemoteCommandHost(session: session)
            #expect(host.switchModel(matching: AppFixture.small) == nil)
            #expect(host.refusal == "This chat belongs to Claude. Start a new chat to use a local model.")
            #expect(session.isGenerating && !session.stopRequested)
            release = true
            #expect(await waitUntil { !session.isGenerating })
            #expect(f.app.loadedModelID == nil)
        }
    }

    @Test func aPhonesNewChatDoesNotReuseAnAgentChat() async throws {
        let pairing = PairingCodes()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-phone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let phones = PairedPhones(file: folder.appendingPathComponent("phones.json"), secrets: MemorySecretStore())
        try await withServer(phones: phones, pairing: pairing) { f, _, path in
            _ = await on(f)
            f.app.choose(opus)
            let shared = try #require(f.app.current)
            let phone = try TestClient(path: path)
            let paired = await phone.request(.pair(code: pairing.newCode(),
                                                   device: PhoneDeviceInfo(name: "Test iPhone", topic: "app.bismuth.phone"),
                                                   minVersion: 2, maxVersion: 4))
            guard case .paired? = paired else { Issue.record("not paired"); return }
            #expect(await phone.request(.open(chatID: shared.id)) == .ok)
            #expect(await phone.request(.newChat) == .ok)
            _ = await phone.request(.send(text: "hello", imagePaths: []))
            #expect(await waitUntil { f.app.liveSessions.contains { !$0.log.blocks.isEmpty && !$0.isGenerating } })
            #expect(shared.log.blocks.isEmpty)
            #expect(shared.agent == opus)
            #expect(f.app.liveSessions.first { !$0.log.blocks.isEmpty }?.agent == nil)
        }
    }

    // MARK: - Files and quitting

    @Test func aPictureThatCannotMoveLeavesNoFileBehind() async throws {
        try await withFixture { f in
            let old = try #require(f.app.current)
            let image = try draftPicture(f, in: old)
            let other = f.app.newSession(by: .connection(1))
            // A file where the new chat's folder would go.
            try Data().write(to: f.app.attachmentStore.url(chatID: other.id, file: "x").deletingLastPathComponent())
            let composer = old.ui.composer
            composer.host = other
            composer.moveFiles(from: old.id)
            #expect(composer.attachments.isEmpty)
            #expect(composer.error == ImageIntakeError.unreadable.userMessage)
            #expect(!exists(f.app.attachmentStore, old.id, image.file))
        }
    }

    @Test func quitDoesNotWaitForASlowClose() async throws {
        #expect(AppModel.agentCloseLimit <= .seconds(3))
        try await withFixture { f in
            let conversations = await on(f)
            // Far longer than any quit, so "still closing" after it tells the two apart on a busy Mac too.
            conversations.closing = .seconds(40)
            f.app.choose(opus)
            _ = said(f).openConversation()
            let start = ContinuousClock.now
            await f.app.shutdown()
            let took = ContinuousClock.now - start
            #expect(took >= .seconds(2))
            // Only that the limit is used at all: the length is checked above, and a busy Mac adds seconds.
            #expect(took < .seconds(12))
            let conversation = try #require(conversations.made.last?.conversation)
            #expect(await conversation.closed == false, "the quit waited for the close")
        }
    }

    @Test func aDroppedSignInCheckIsEndedBeforeWaitingIsOver() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            let pidFile = f.root.appendingPathComponent("agent-pid")
            try programs.install("claude", "echo $$ > '\(pidFile.path)'\nexec /bin/sleep 20")
            f.app.setAgentsOn(true)
            func pid() -> Int32? {
                let text = (try? String(contentsOf: pidFile, encoding: .utf8)) ?? ""
                return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            #expect(await waitUntil { pid() != nil })
            let program = try #require(pid())
            f.app.endAgentCheck()
            await f.app.waitForClosedConversations(until: .now + .seconds(3))
            #expect(kill(program, 0) != 0)
        }
    }
}
