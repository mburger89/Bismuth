@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// A real socket client that keeps every reply and event it receives.
final class TestClient: @unchecked Sendable {
    private let client: SocketClient
    private let lock = NSLock()
    private var replies: [Int: RemoteReply] = [:]
    private var received: [RemoteEvent] = []
    private var arrivals: [ServerMessage] = []
    private var ended = false
    private var nextID = 1

    init(path: URL) throws {
        client = try SocketClient.connect(path: path, timeout: .seconds(2))
        let lines = client.lines
        Task.detached { [self] in
            do {
                for try await line in lines {
                    guard let message = try? RemoteProtocol.makeDecoder().decode(ServerMessage.self, from: line) else { continue }
                    lock.withLock {
                        arrivals.append(message)
                        switch message {
                        case .reply(let id, let reply): replies[id] = reply
                        case .event(let event): received.append(event)
                        }
                    }
                }
            } catch {}
            lock.withLock { ended = true }
        }
    }

    var events: [RemoteEvent] { lock.withLock { received } }
    /// Replies and events in the order they arrived (a reply shows as `.reply`).
    var log: [ServerMessage] { lock.withLock { arrivals } }
    var isClosed: Bool { lock.withLock { ended } }
    func close() { client.close() }

    /// Sends a request and waits for its reply (nil after 10 s).
    func request(_ request: RemoteRequest) async -> RemoteReply? {
        let id = lock.withLock { () -> Int in defer { nextID += 1 }; return nextID }
        guard let line = try? ClientMessage(id: id, request: request).encodedLine() else { return nil }
        do { try client.send(Data(line.dropLast())) } catch { return nil }
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let reply = lock.withLock({ replies[id] }) { return reply }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    func hello() async -> RemoteReply? { await request(.hello(version: RemoteProtocol.version)) }

    /// The first event matching, looking only at events after the first `skipping` received.
    func waitForEvent(skipping: Int = 0, timeout: Duration = .seconds(10),
                      _ matches: @Sendable (RemoteEvent) -> Bool) async -> RemoteEvent? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let found = events.dropFirst(skipping).first(where: matches) { return found }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }
}

private func callText(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

/// An app fixture with a control server on its own socket (a temp path), small model chosen.
@MainActor
func withServer(script: [String: Any] = ["tokens": ["Hello", " world"], "delayMs": 1],
                        tools: ToolRegistry? = nil, maxBuffered: Int = 8 << 20, selectModel: Bool = true,
                        phones: PairedPhones? = nil, pairing: PairingCodes? = nil,
                        _ body: (AppFixture, ControlServer, URL) async throws -> Void) async throws {
    try await withFixture(script: script, tools: tools) { f in
        let path = RemoteSocketPath.url(dataDirectory: f.root.appendingPathComponent("data", isDirectory: true),
                                        temporaryDirectory: URL(fileURLWithPath: NSTemporaryDirectory()))
        let server = ControlServer(app: f.app, path: path, phones: phones, pairing: pairing, maxBuffered: maxBuffered, onQuit: {})
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: path)
            try? FileManager.default.removeItem(atPath: path.path + ".lock")
        }
        if selectModel {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
        }
        try await body(f, server, path)
    }
}

func seedBlocks(_ count: Int) -> [StoredBlock] {
    (0..<count).map { i in
        i % 2 == 0 ? .user(id: "u\(i)", text: "question \(i)") : .assistant(id: "a\(i)", text: "answer \(i)", modelName: "m")
    }
}

@MainActor
@Suite struct ControlServerTests {
    @Test func helloVersionMismatchIsRefused() async throws {
        try await withServer { _, _, path in
            let client = try TestClient(path: path)
            let reply = await client.request(.hello(version: 99))
            #expect(reply == .refused("This bismuth command is from a different Bismuth version; reinstall it from Settings."))
            #expect(await waitUntil { client.isClosed })
        }
    }

    @Test func requestBeforeHelloIsRefused() async throws {
        try await withServer { _, _, path in
            let client = try TestClient(path: path)
            if case .refused? = await client.request(.chats) {} else { Issue.record("expected a refusal") }
            #expect(await waitUntil { client.isClosed })
        }
    }

    @Test func helloAnswersWithTheVersion() async throws {
        try await withServer { _, _, path in
            let client = try TestClient(path: path)
            guard case .hello(let version, _, let commands)? = await client.hello() else { Issue.record("no hello"); return }
            #expect(version == RemoteProtocol.version)
            let names = Set(commands.map(\.name))
            #expect(names.isSuperset(of: ["compact", "new", "model", "task", "clear-task"]))
            #expect(commands.first { $0.name == "compact" }?.takesArgument == true)
        }
    }

    @Test func repliesNeverOvertakeAnEarlierEvent() async throws {
        try await withServer { f, _, path in
            let session = try #require(f.app.current)
            let client = try TestClient(path: path)
            _ = await client.hello()
            _ = await client.request(.attach(lastBlocks: 20))
            for round in 1...20 {
                let before = client.log.count
                session.log.appendNotice(.info, "note \(round)")
                guard await client.request(.chats) != nil else { Issue.record("no reply"); return }
                let seen = client.log.dropFirst(before)
                let eventAt = seen.firstIndex { if case .event(.blockAppended(let b)) = $0, case .notice(_, _, "note \(round)") = b.block { true } else { false } }
                let replyAt = seen.firstIndex { if case .reply = $0 { true } else { false } }
                #expect(eventAt != nil && replyAt != nil && eventAt! < replyAt!, "round \(round)")
            }
        }
    }

    @Test func chatsListsCurrentAndState() async throws {
        try await withServer(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 50]) { f, _, path in
            let other = ChatRecord(title: "Other", blocks: seedBlocks(2))
            try await f.chats.save(other)
            await f.app.refreshChatList()
            let session = try #require(f.app.current)
            session.send("slow one")
            #expect(await waitUntil { f.app.chatList.count == 2 && session.isGenerating })
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .chats(let rows)? = await client.request(.chats) else { Issue.record("no chats"); return }
            #expect(rows.count == 2)
            let mine = try #require(rows.first { $0.id == session.id })
            #expect(mine.state == .generating)
            #expect(mine.isCurrent)
            let theirs = try #require(rows.first { $0.id == other.id })
            #expect(theirs.state == .idle)
            #expect(!theirs.isCurrent)
        }
    }

    @Test func modelsListsRowsAndLoadedOne() async throws {
        try await withServer { _, _, path in
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .models(let models)? = await client.request(.models) else { Issue.record("no models"); return }
            #expect(models.rows.count == 3)
            let small = try #require(models.rows.first { $0.name == AppFixture.small })
            #expect(small.isLoaded)
            #expect(small.badge == "Fits")
            let huge = try #require(models.rows.first { $0.name == AppFixture.huge })
            #expect(huge.disabledReason == AppModel.tooBigReason)
            #expect(models.loadLine == nil)
        }
    }

    @Test func attachSnapshotHasLastTwentyBlocks() async throws {
        try await withServer { f, _, path in
            let record = ChatRecord(blocks: seedBlocks(30))
            try await f.chats.save(record)
            await f.app.refreshChatList()
            await f.app.open(record.id)
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .snapshot(let snapshot)? = await client.request(.attach(lastBlocks: 20)) else {
                Issue.record("no snapshot"); return
            }
            #expect(snapshot.chatID == record.id)
            #expect(snapshot.blocks.count == 20)
            #expect(snapshot.hasMoreBefore)
            #expect(snapshot.blocks.first?.block.chatBlock.id == "u10")
            guard case .blocks(let older, let more)? = await client.request(.olderBlocks(before: "u10", count: 20)) else {
                Issue.record("no older blocks"); return
            }
            #expect(older.count == 10)
            #expect(older.first?.block.chatBlock.id == "u0")
            #expect(!more)
        }
    }

    @Test func fullBlockIsNotClipped() async throws {
        try await withServer { f, _, path in
            let long = (1...30).map { "line \($0)" }.joined(separator: "\n")
            let call = ToolCall(id: "c1", name: "read_file", arguments: [:])
            let tool = StoredBlock.tool(id: "k1", record: ToolBlockRecord(call: call, status: .done, result: long))
            let record = ChatRecord(blocks: [.user(id: "u1", text: "go"), tool])
            try await f.chats.save(record)
            await f.app.refreshChatList()
            await f.app.open(record.id)
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .snapshot(let snapshot)? = await client.request(.attach(lastBlocks: 20)) else { Issue.record("no snapshot"); return }
            #expect(snapshot.blocks.last?.resultClipped == true)
            guard case .blocks(let full, _)? = await client.request(.fullBlock(blockID: "k1")) else { Issue.record("no block"); return }
            #expect(full.first?.resultClipped == false)
            #expect(full.first?.block == tool)
        }
    }

    @Test func streamArrivesAsDeltas() async throws {
        try await withServer(script: ["tokens": ["a ", "b ", "c ", "d ", "e "], "delayMs": 20]) { f, _, path in
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .snapshot(let snapshot)? = await client.request(.attach(lastBlocks: 20)) else { Issue.record("no snapshot"); return }
            var mirror = RemoteMirror(blocks: snapshot.blocks)
            let session = try #require(f.app.current)
            session.send("hi")
            #expect(await waitUntil { !session.isGenerating })
            let expected = session.log.blocks.map { RemoteBlock.clipped(StoredBlock($0)) }
            #expect(await waitUntil(timeout: .seconds(5)) {
                var m = mirror
                for event in client.events { m.apply(event) }
                return m.blocks == expected
            })
            for event in client.events { mirror.apply(event) }
            #expect(mirror.blocks == expected)
            let events = client.events
            guard case .blockAppended(let first)? = events.first(where: { if case .blockAppended = $0 { true } else { false } }) else { Issue.record("no first event"); return }
            if case .user(_, let text, _) = first.block { #expect(text == "hi") } else { Issue.record("first block is not the user message") }
            #expect(events.contains { if case .textAppended = $0 { true } else { false } })
            #expect(events.contains { if case .flagsChanged(let f) = $0 { f.generating } else { false } })
        }
    }

    @Test func noClientMeansNoJournal() async throws {
        try await withServer(script: ["tokens": ["a ", "b ", "c ", "d ", "e "], "delayMs": 20]) { f, _, _ in
            let session = try #require(f.app.current)
            #expect(!session.log.journaling)
            session.send("hi")
            while session.isGenerating {
                #expect(!session.log.journaling)
                try? await Task.sleep(for: .milliseconds(5))
            }
            #expect(!session.log.journaling)
        }
    }

    @Test func detachTurnsJournalOff() async throws {
        try await withServer { f, server, path in
            let session = try #require(f.app.current)
            let first = try TestClient(path: path)
            let second = try TestClient(path: path)
            _ = await first.hello()
            _ = await second.hello()
            _ = await first.request(.attach(lastBlocks: 20))
            _ = await second.request(.attach(lastBlocks: 20))
            #expect(session.log.journaling)
            #expect(session.onLogChange != nil)
            #expect(server.attachedCount == 2)
            _ = await first.request(.detach)
            #expect(session.log.journaling, "one client is still attached")
            // A disconnect counts as a detach.
            second.close()
            #expect(await waitUntil { !session.log.journaling })
            #expect(session.onLogChange == nil)
            #expect(server.attachedCount == 0)
        }
    }

    @Test func windowSwitchSendsChatSwitched() async throws {
        try await withServer { f, _, path in
            let a = ChatRecord(title: "A", blocks: seedBlocks(2))
            let b = ChatRecord(title: "B", blocks: seedBlocks(2))
            try await f.chats.save(a)
            try await f.chats.save(b)
            await f.app.refreshChatList()
            await f.app.open(a.id)
            let sessionA = try #require(f.app.current)
            let client = try TestClient(path: path)
            _ = await client.hello()
            _ = await client.request(.attach(lastBlocks: 20))
            #expect(sessionA.log.journaling)
            await f.app.open(b.id)
            let event = await client.waitForEvent { if case .chatSwitched = $0 { true } else { false } }
            guard case .chatSwitched(let id, let title)? = event else { Issue.record("no chatSwitched"); return }
            #expect(id == b.id)
            #expect(title == ChatRecord.title(from: [.user(id: "u0", text: "question 0")]))
            // The client attaches again for the new chat's snapshot.
            #expect(!sessionA.log.journaling)
            guard case .snapshot(let snapshot)? = await client.request(.attach(lastBlocks: 20)) else { Issue.record("no snapshot"); return }
            #expect(snapshot.chatID == b.id)
            #expect(f.app.current?.log.journaling == true)
        }
    }

    @Test func openAndNewChatRequestsChangeTheWindowsChat() async throws {
        try await withServer { f, _, path in
            let record = ChatRecord(blocks: seedBlocks(2))
            try await f.chats.save(record)
            await f.app.refreshChatList()
            let client = try TestClient(path: path)
            _ = await client.hello()
            #expect(await client.request(.open(chatID: record.id)) == .ok)
            #expect(f.app.current?.id == record.id)
            #expect(await client.request(.open(chatID: UUID())) == .refused("No such chat."))
            #expect(await client.request(.newChat) == .ok)
            #expect(f.app.current?.id != record.id)
            #expect(f.app.current?.log.blocks.isEmpty == true)
            #expect(await client.request(.delete(chatID: record.id)) == .ok)
            #expect(await waitUntil { !f.app.chatList.contains { $0.id == record.id } })
        }
    }

    @Test func generatingFalseArrivesAfterLastText() async throws {
        let pieces = (0..<60).map { "w\($0) " }
        try await withServer(script: ["tokens": pieces, "delayMs": 1]) { f, _, path in
            let client = try TestClient(path: path)
            _ = await client.hello()
            for round in 0..<20 {
                let session = try #require(f.app.current)
                guard case .snapshot? = await client.request(.attach(lastBlocks: 20)) else { Issue.record("no snapshot"); return }
                let seen = client.events.count
                session.send("round \(round)")
                #expect(await waitUntil { !session.isGenerating })
                #expect(await waitUntil(timeout: .seconds(5)) {
                    client.events.dropFirst(seen).contains { if case .flagsChanged(let f) = $0 { !f.generating } else { false } }
                })
                let events = Array(client.events.dropFirst(seen))
                let lastText = events.lastIndex { if case .textAppended = $0 { true } else { false } }
                let lastBlock = events.lastIndex { switch $0 { case .blockChanged, .blockAppended: true; default: false } }
                let off = events.lastIndex { if case .flagsChanged(let f) = $0 { !f.generating } else { false } }
                if let off { #expect((lastText ?? -1) < off && (lastBlock ?? -1) < off, "round \(round)") }
                let before = client.events.count
                f.app.newChat()
                _ = await client.waitForEvent(skipping: before) { if case .chatSwitched = $0 { true } else { false } }
            }
        }
    }

    @Test func chatsIgnoresSidebarSearch() async throws {
        try await withServer { f, _, path in
            for title in ["alpha one", "beta two", "gamma three"] {
                try await f.chats.save(ChatRecord(title: title, blocks: seedBlocks(2)))
            }
            await f.app.refreshChatList()
            f.app.searchText = "beta"
            #expect(await waitUntil { f.app.chatList.count == 1 })
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .chats(let rows)? = await client.request(.chats) else { Issue.record("no chats"); return }
            #expect(rows.count == 3)
        }
    }

    @Test func chatListChangedDuringSidebarSearch() async throws {
        try await withServer { f, _, path in
            try await f.chats.save(ChatRecord(title: "beta one", blocks: seedBlocks(2)))
            await f.app.refreshChatList()
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .snapshot? = await client.request(.attach(lastBlocks: 20)) else { Issue.record("no snapshot"); return }
            f.app.searchText = "beta"
            #expect(await waitUntil { f.app.chatList.count == 1 })
            try await Task.sleep(for: .milliseconds(100))
            // Searching alone changes no chat.
            #expect(!client.events.contains { $0 == .chatListChanged })
            let before = client.events.count
            // A chat the search does not match is saved while the search is on.
            try await f.chats.save(ChatRecord(title: "other", blocks: seedBlocks(2)))
            await f.app.refreshChatList(chatsChanged: true)
            #expect(f.app.chatList.count == 1)
            #expect(await client.waitForEvent(skipping: before) { $0 == .chatListChanged } == .chatListChanged)
            // A save failure is also told during a search.
            let after = client.events.count
            f.app.noteSaveFailed(UUID(), CocoaError(.fileWriteUnknown))
            #expect(await client.waitForEvent(skipping: after) { $0 == .chatListChanged } == .chatListChanged)
        }
    }

    @Test func deleteOfUnknownChatIsRefused() async throws {
        try await withServer { _, _, path in
            let client = try TestClient(path: path)
            _ = await client.hello()
            #expect(await client.request(.delete(chatID: UUID())) == .refused("No such chat."))
        }
    }

    @Test func journalAndObservationOffAfterLastDetach() async throws {
        try await withServer { f, server, path in
            let session = try #require(f.app.current)
            let client = try TestClient(path: path)
            _ = await client.hello()
            _ = await client.request(.attach(lastBlocks: 20))
            #expect(session.log.journaling)
            #expect(server.isObserving)
            _ = await client.request(.detach)
            #expect(!session.log.journaling)
            #expect(session.onLogChange == nil)
            #expect(!server.isObserving)
        }
    }

    @Test func approvalNeededIsPushed() async throws {
        let stub = StubTool(name: "run_shell", group: .shell, readOnly: false)
        let script: [String: Any] = ["replies": [[callText("run_shell", ["command": "ls -la"])], ["done"]], "delayMs": 1]
        try await withServer(script: script, tools: ToolRegistry(tools: [stub])) { f, _, path in
            let session = try #require(f.app.current)
            session.permissionLevel = .askFirst
            let client = try TestClient(path: path)
            _ = await client.hello()
            _ = await client.request(.attach(lastBlocks: 20))
            session.send("go")
            let event = await client.waitForEvent { if case .approvalNeeded = $0 { true } else { false } }
            guard case .approvalNeeded(let blockID, let tool, let arguments)? = event else { Issue.record("no approvalNeeded"); return }
            #expect(tool == "run_shell")
            #expect(arguments == "ls -la")
            #expect(session.approvals[blockID] != nil)
            guard case .snapshot? = await client.request(.attach(lastBlocks: 20)) else { Issue.record("no snapshot"); return }
            #expect(await waitUntil { f.app.chatList.contains { $0.id == session.id } })
            guard case .chats(let rows)? = await client.request(.chats) else { Issue.record("no chats"); return }
            #expect(rows.first { $0.isCurrent }?.state == .awaitingApproval)
            session.deny(blockID)
            #expect(await waitUntil { !session.isGenerating })
            #expect(stub.calls.isEmpty)
        }
    }

    @Test func approvalNeededCarriesTheFullArguments() async throws {
        let stub = StubTool(name: "run_shell", group: .shell, readOnly: false)
        let command = (0..<150).map { "arg\($0)" }.joined(separator: " ") + " ; tail-end"
        #expect(command.count > 500)
        let script: [String: Any] = ["replies": [[callText("run_shell", ["command": command])], ["done"]], "delayMs": 1]
        try await withServer(script: script, tools: ToolRegistry(tools: [stub])) { f, _, path in
            let session = try #require(f.app.current)
            session.permissionLevel = .askFirst
            let client = try TestClient(path: path)
            _ = await client.hello()
            _ = await client.request(.attach(lastBlocks: 20))
            session.send("go")
            let event = await client.waitForEvent { if case .approvalNeeded = $0 { true } else { false } }
            guard case .approvalNeeded(let blockID, _, let arguments)? = event else { Issue.record("no approvalNeeded"); return }
            #expect(arguments == command)
            session.deny(blockID)
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    @Test func slowClientGetsFellBehindAndLeavesTheFeed() async throws {
        try await withServer(script: ["tokens": ["a"], "delayMs": 1], maxBuffered: 700) { f, server, path in
            let session = try #require(f.app.current)
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .snapshot? = await client.request(.attach(lastBlocks: 20)) else { Issue.record("no snapshot"); return }
            // One event bigger than the whole bound.
            session.send(String(repeating: "x", count: 2000))
            let event = await client.waitForEvent { $0 == .fellBehind }
            #expect(event == .fellBehind)
            #expect(await waitUntil { client.isClosed })
            #expect(await waitUntil { !session.log.journaling })
            #expect(server.attachedCount == 0)
        }
    }

    @Test func appStartOpensTheSocket() async throws {
        try await withFixture { f in
            f.app.controlServerEnabled = true
            await f.app.start()
            let path = RemoteSocketPath.url(dataDirectory: f.app.dataDirectory,
                                            temporaryDirectory: URL(fileURLWithPath: NSTemporaryDirectory()))
            defer {
                try? FileManager.default.removeItem(at: path)
                try? FileManager.default.removeItem(atPath: path.path + ".lock")
            }
            let client = try TestClient(path: path)
            guard case .hello? = await client.hello() else { Issue.record("no hello"); return }
        }
    }
}
