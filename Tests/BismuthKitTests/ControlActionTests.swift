@testable import BismuthCore
@testable import BismuthKit
import Darwin
import Foundation
import Testing

private func toolCall(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

private func isUser(_ block: ChatBlock, _ text: String) -> Bool {
    if case .user(_, let t, _) = block { t == text } else { false }
}

@MainActor
@Suite struct ControlActionTests {
    private func attached(_ path: URL) async throws -> TestClient {
        let client = try TestClient(path: path)
        _ = await client.hello()
        guard case .snapshot? = await client.request(.attach(lastBlocks: 20)) else { throw Failed("no snapshot") }
        return client
    }

    struct Failed: Error { let message: String; init(_ message: String) { self.message = message } }

    @Test func sendStreamsAndWindowSeesIt() async throws {
        try await withServer { f, _, path in
            let session = try #require(f.app.current)
            let client = try await attached(path)
            #expect(await client.request(.send(text: "hi", imagePaths: [])) == .ok)
            #expect(session.log.blocks.contains { isUser($0, "hi") })
            #expect(await waitUntil { !session.isGenerating })
            let streamed = await client.waitForEvent { if case .textAppended = $0 { true } else { false } }
            #expect(streamed != nil)
            let reply = session.log.blocks.compactMap { block -> String? in
                if case .assistantText(_, let text, _) = block { text } else { nil }
            }
            #expect(reply == ["Hello world"])
        }
    }

    @Test func slashCommandsMatchComposer() async throws {
        try await withServer { f, _, path in
            let client = try await attached(path)
            #expect(await client.request(.send(text: "/compact", imagePaths: [])) == .line("Nothing to compact yet."))
            #expect(await client.request(.send(text: "/task", imagePaths: [])) == .card(TaskCard()))
            guard case .models(let models)? = await client.request(.send(text: "/model", imagePaths: [])) else {
                Issue.record("expected models")
                return
            }
            #expect(!models.rows.isEmpty)
            #expect(!f.app.pickerOpen)
            #expect(await client.request(.send(text: "/model nosuch", imagePaths: [])) == .line("No model matches \u{201C}nosuch\u{201D}."))
            #expect(await client.request(.model("nosuch")) == .line("No model matches \u{201C}nosuch\u{201D}."))
            for (typed, sent) in [("//hi", "/hi"), ("/nosuch", "/nosuch")] {
                let session = try #require(f.app.current)
                #expect(await client.request(.send(text: typed, imagePaths: [])) == .ok)
                #expect(session.log.blocks.contains { isUser($0, sent) })
                #expect(await waitUntil { !session.isGenerating })
            }
        }
    }

    @Test func newCommandMakesANewChat() async throws {
        try await withServer { f, _, path in
            let first = try #require(f.app.current)
            let client = try await attached(path)
            #expect(await client.request(.send(text: "hello", imagePaths: [])) == .ok)
            #expect(await waitUntil { !first.isGenerating })
            #expect(await client.request(.send(text: "/new", imagePaths: [])) == .ok)
            #expect(f.app.current?.id != first.id)
        }
    }

    @Test func sendWhileGeneratingIsQueued() async throws {
        // Alternating pieces: 200 identical ones would be cut as a loop and pause the reply.
        try await withServer(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 20]) { f, _, path in
            let session = try #require(f.app.current)
            let client = try await attached(path)
            #expect(await client.request(.send(text: "one", imagePaths: [])) == .ok)
            // The terminal speaks v3: a send into a running reply is queued, not refused.
            #expect(await client.request(.send(text: "two", imagePaths: [])) == .queued(itemID: "q1"))
            #expect(!session.log.blocks.contains { isUser($0, "two") })
            #expect(await client.request(.stop) == .ok)
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    private func askFirstServer(_ body: @escaping (AppFixture, ChatSession, StubTool, TestClient) async throws -> Void) async throws {
        let stub = StubTool(name: "run_shell", group: .shell, readOnly: false)
        let script: [String: Any] = ["replies": [[toolCall("run_shell", ["command": "ls"])], ["done"]], "delayMs": 1]
        try await withServer(script: script, tools: ToolRegistry(tools: [stub])) { f, _, path in
            let session = try #require(f.app.current)
            session.permissionLevel = .askFirst
            let client = try await attached(path)
            try await body(f, session, stub, client)
        }
    }

    @Test func approvalIsFirstWins() async throws {
        try await askFirstServer { _, session, stub, client in
            #expect(await client.request(.send(text: "go", imagePaths: [])) == .ok)
            let event = await client.waitForEvent { if case .approvalNeeded = $0 { true } else { false } }
            guard case .approvalNeeded(let blockID, _, _)? = event else { Issue.record("no approvalNeeded"); return }
            session.approve(blockID, always: false)
            #expect(await client.request(.approve(blockID: blockID, always: false)) == .line("Already answered."))
            #expect(await client.request(.deny(blockID: blockID)) == .line("Already answered."))
            #expect(await waitUntil { !session.isGenerating })
            #expect(stub.calls.count == 1)
        }
    }

    @Test func terminalApprovalUnblocksWindowRun() async throws {
        try await askFirstServer { _, session, stub, client in
            session.send("go")
            let event = await client.waitForEvent { if case .approvalNeeded = $0 { true } else { false } }
            guard case .approvalNeeded(let blockID, _, _)? = event else { Issue.record("no approvalNeeded"); return }
            #expect(stub.calls.isEmpty)
            #expect(await client.request(.approve(blockID: blockID, always: false)) == .ok)
            #expect(await waitUntil { !session.isGenerating })
            #expect(stub.calls.count == 1)
        }
    }

    @Test func terminalDenyStopsTheCall() async throws {
        try await askFirstServer { _, session, stub, client in
            session.send("go")
            let event = await client.waitForEvent { if case .approvalNeeded = $0 { true } else { false } }
            guard case .approvalNeeded(let blockID, _, _)? = event else { Issue.record("no approvalNeeded"); return }
            #expect(await client.request(.deny(blockID: blockID)) == .ok)
            #expect(await waitUntil { !session.isGenerating })
            #expect(stub.calls.isEmpty)
        }
    }

    /// A client that never reads, so its backlog overflows.
    private func silentClient(path: URL) throws -> Int32 {
        var address = try SocketAddress.make(path.path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw Failed("connect") }
        var small: Int32 = 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &small, socklen_t(MemoryLayout<Int32>.size))
        for (id, request) in [(1, RemoteRequest.hello(version: RemoteProtocol.version)), (2, .attach(lastBlocks: 20))] {
            let line = try ClientMessage(id: id, request: request).encodedLine()
            _ = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, line.count) }
        }
        return fd
    }

    @Test func fellBehindResnapshots() async throws {
        // Each reply (and so the snapshot of the last turn) fits the 4 KiB bound; a dozen of them, sent to a client that
        // never reads, do not. The count of events does not matter: the app may send a reply's pieces as one event.
        let pieces = (0..<400).map { "w\($0 % 10) " }
        try await withServer(script: ["tokens": pieces, "delayMs": 0], maxBuffered: 4096) { f, server, path in
            let session = try #require(f.app.current)
            let fd = try silentClient(path: path)
            defer { Darwin.close(fd) }
            #expect(await waitUntil { server.attachedCount == 1 })
            for turn in 1...16 where server.attachedCount == 1 {
                session.send("long \(turn)")
                #expect(await waitUntil { !session.isGenerating })
            }
            #expect(await waitUntil { server.attachedCount == 0 })
            // The server answers a new connection, whose attach carries the current state.
            let client = try TestClient(path: path)
            let hello = await client.hello()
            let attach = await client.request(.attach(lastBlocks: 2))
            guard case .snapshot(let snapshot)? = attach else {
                Issue.record("no snapshot: \(String(describing: hello)) \(String(describing: attach)) closed=\(client.isClosed)")
                return
            }
            #expect(snapshot.blocks.map(\.block) == session.log.blocks.suffix(2).map(StoredBlock.init))
            #expect(snapshot.blocks.count == 2)
        }
    }

    @Test func attachImageByPath() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-img-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("pic.png")
        try ComposerImageTests.png().write(to: file)
        try await withServer { f, _, path in
            let session = try #require(f.app.current)
            let client = try await attached(path)
            #expect(await client.request(.send(text: "look", imagePaths: [file.path])) == .ok)
            let counts = session.log.blocks.compactMap { block -> Int? in
                if case .user(_, _, let images) = block { images.count } else { nil }
            }
            #expect(counts == [1])
            #expect(await waitUntil { !session.isGenerating })
            let missing = folder.appendingPathComponent("gone.png").path
            let reply = await client.request(.send(text: "again", imagePaths: [missing]))
            guard case .refused(let line)? = reply else { Issue.record("expected a refusal"); return }
            #expect(line.hasPrefix("Couldn't attach \(missing): "))
            #expect(!session.log.blocks.contains { isUser($0, "again") })
            let notImage = folder.appendingPathComponent("a.txt").path
            if case .refused(let line)? = await client.request(.send(text: "x", imagePaths: [notImage])) {
                #expect(line == "Couldn't attach \(notImage): not an image or video file")
            } else {
                Issue.record("expected a refusal")
            }
        }
    }

    @Test func attachVideoByPath() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-vid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("clip.mp4")
        try await LiveVideoTests.writeClip([(220, 30, 30), (30, 200, 40)], seconds: 2, width: 160, height: 90, to: file)
        let sound = folder.appendingPathComponent("silent.mov")
        try Data(repeating: 0, count: 80).write(to: sound)
        try await withServer { f, _, path in
            let session = try #require(f.app.current)
            let client = try await attached(path)
            // Only the path crosses the wire; the app reads the file itself.
            #expect(await client.request(.send(text: "watch", imagePaths: [file.path])) == .ok)
            let videos = session.log.blocks.compactMap { block -> ImageAttachment? in
                if case .user(_, _, let images) = block { images.first } else { nil }
            }
            #expect(videos.count == 1 && videos[0].name == "clip.mp4")
            let clip = try #require(videos[0].clip)
            #expect(clip.sourcePath == file.resolvingSymlinksInPath().path && !clip.moments.isEmpty)
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(await waitUntil { !session.isGenerating })
            // A file with a video name and no picture is refused with the video message, and nothing is kept.
            let reply = await client.request(.send(text: "again", imagePaths: [sound.path]))
            guard case .refused(let line)? = reply else { Issue.record("expected a refusal"); return }
            #expect(line == "Couldn't attach \(sound.path): \(VideoError.unreadable.userMessage)")
            let kept = (try? FileManager.default.contentsOfDirectory(atPath: f.app.attachmentStore.root.appendingPathComponent(session.id.uuidString).path)) ?? []
            #expect(kept.filter { $0.hasPrefix("frame-") }.count == clip.frameFiles.count)
        }
    }

    @Test func editCardMarksUser() async throws {
        try await withServer { f, _, path in
            let session = try #require(f.app.current)
            let client = try await attached(path)
            #expect(await client.request(.editCard(.goal("X"))) == .ok)
            #expect(session.cardState.current.goal == CardLine(text: "X", by: .user))
            #expect(session.cardState.current.updatedBy == .user)
            #expect(await client.request(.editCard(.plan(["a", "b"]))) == .ok)
            #expect(session.cardState.current.plan.map(\.text) == ["a", "b"])
            #expect(session.cardState.current.planBy == .user)
            let event = await client.waitForEvent { if case .cardChanged(let c) = $0 { c.goal?.text == "X" } else { false } }
            #expect(event != nil)
        }
    }

    @Test func clearAndUndoClearTask() async throws {
        try await withServer { f, _, path in
            let session = try #require(f.app.current)
            let client = try await attached(path)
            #expect(await client.request(.undoClearTask) == .line("Nothing to undo."))
            _ = await client.request(.editCard(.goal("X")))
            #expect(await client.request(.clearTask) == .ok)
            #expect(session.cardState.current.isEmpty)
            #expect(await client.request(.undoClearTask) == .ok)
            #expect(session.cardState.current.goal?.text == "X")
            #expect(await client.request(.undoClearTask) == .line("Nothing to undo."))
        }
    }

    @Test func thinkingAndEditAndRerun() async throws {
        try await withServer { f, _, path in
            let session = try #require(f.app.current)
            let client = try await attached(path)
            #expect(await client.request(.thinking(true)) == .ok)
            #expect(session.thinking)
            #expect(await client.request(.send(text: "first", imagePaths: [])) == .ok)
            #expect(await waitUntil { !session.isGenerating })
            let userID = try #require(session.log.blocks.first { isUser($0, "first") }?.id)
            #expect(await client.request(.edit(blockID: userID, text: "second")) == .ok)
            #expect(await waitUntil { !session.isGenerating && session.log.blocks.count == 2 })
            #expect(session.log.blocks.contains { isUser($0, "second") })
            #expect(await client.request(.rerun) == .ok)
            #expect(await waitUntil { !session.isGenerating && session.log.blocks.count == 2 })
        }
    }

    @Test func terminalModelNeedingLimitDoesNotOpenSheet() async throws {
        try await withServer { f, _, path in
            let medium = try f.model(AppFixture.medium)
            let mb = try #require(f.app.row(for: medium).requiredMB)
            let loaded = f.app.loadedModelID
            let client = try await attached(path)
            let expected = RemoteReply.line("\(medium.displayName) needs a higher GPU limit. On the Mac, run: "
                + "sudo sysctl iogpu.wired_limit_mb=\(mb)")
            #expect(await client.request(.model("med")) == expected)
            #expect(await client.request(.send(text: "/model med", imagePaths: [])) == expected)
            try await Task.sleep(for: .milliseconds(100))
            #expect(f.app.limitPrompt == nil)
            #expect(f.app.loadedModelID == loaded)
            if let huge = try? f.model(AppFixture.huge), let reason = f.app.row(for: huge).disabledReason {
                #expect(await client.request(.model("huge")) == .refused("\(huge.displayName): \(reason)"))
            }
        }
    }

    @Test func terminalModelLeavesPickerAlone() async throws {
        try await withServer { f, _, path in
            let client = try await attached(path)
            f.app.pickerOpen = true
            guard case .models? = await client.request(.model("")) else { Issue.record("expected models"); return }
            #expect(f.app.pickerOpen)
            #expect(await client.request(.model("small")) == .ok)
            #expect(f.app.pickerOpen)
            f.app.pickerOpen = false
            _ = await client.request(.model(""))
            #expect(!f.app.pickerOpen)
        }
    }

    @Test func terminalTaskLeavesCardPanelClosed() async throws {
        try await withServer { f, _, path in
            let session = try #require(f.app.current)
            let client = try await attached(path)
            guard case .card? = await client.request(.send(text: "/task", imagePaths: [])) else { Issue.record("expected card"); return }
            #expect(!session.ui.cardExpanded)
        }
    }

    @Test func fifoIsNotAttached() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-fifo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fifo = folder.appendingPathComponent("pipe.png").path
        #expect(mkfifo(fifo, 0o600) == 0)
        let link = folder.appendingPathComponent("link.png").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/dev/zero")
        try await withServer { f, _, path in
            let session = try #require(f.app.current)
            let client = try await attached(path)
            for bad in [fifo, link] {
                guard case .refused(let line)? = await client.request(.send(text: "x", imagePaths: [bad])) else {
                    Issue.record("expected a refusal for \(bad)")
                    continue
                }
                #expect(line.hasPrefix("Couldn't attach \(bad): "))
            }
            #expect(session.log.blocks.isEmpty)
        }
    }

    @Test func rerunWhileGeneratingIsRefusedAndPlanItemsAreTrimmed() async throws {
        try await withServer(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 20]) { f, _, path in
            let session = try #require(f.app.current)
            let client = try await attached(path)
            #expect(await client.request(.editCard(.plan([" a ", "", "  "]))) == .ok)
            #expect(session.cardState.current.plan.map(\.text) == ["a"])
            _ = await client.request(.send(text: "one", imagePaths: []))
            #expect(await client.request(.rerun) == .refused("A reply is still running \u{2014} /stop first."))
            _ = await client.request(.stop)
            #expect(await waitUntil { !session.isGenerating })
        }
    }
}
