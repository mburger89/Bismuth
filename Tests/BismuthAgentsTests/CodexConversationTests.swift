import BismuthCore
import Foundation
import Testing
@testable import BismuthAgents

struct CodexConversationTests {
    private let fixture: AgentFixture

    init() throws { fixture = try AgentFixture() }

    // MARK: - The fake's lines

    private func send(_ json: String) -> String { #"{"send":\#(json)}"# }
    private func expect(_ text: String) -> String { #"{"expect":"\#(text)"}"# }
    private func method(_ name: String) -> String { #"{"expectMethod":"\#(name)"}"# }
    private func result(_ json: String) -> String { send(#"{"id":"$id","result":\#(json)}"#) }
    private func refusal(_ message: String) -> String { send(#"{"id":"$id","error":{"code":-32600,"message":"\#(message)"}}"#) }
    private func notify(_ name: String, _ params: String) -> String { send(#"{"method":"\#(name)","params":\#(params)}"#) }
    /// Reads on until stdin closes, as the real program waits for its next message.
    private var waiting: String { expect("never sent") }
    private let hang = #"{"hang":true}"#
    private func gate(_ name: String) -> String { #"{"waitFor":"\#(fixture.root.appendingPathComponent(name).path)"}"# }
    private func open(_ name: String) throws { try Data().write(to: fixture.root.appendingPathComponent(name)) }

    private func models(_ data: String = "", cursor: String = "null") -> String {
        result(#"{"data":[\#(data)],"nextCursor":\#(cursor)}"#)
    }

    /// Everything before the first turn.
    private func handshake(thread: String = "th-1", start: String = "thread/start", skills: [String] = []) -> [String] {
        [method("initialize"), result("{}"), method("initialized"), method("model/list"), models()] + listing(skills)
            + [method(start), result(#"{"thread":{"id":"\#(thread)"}}"#)]
    }

    /// The user's skills, as `skills/list` names them.
    private func listing(_ names: [String] = []) -> [String] {
        let skills = names.map { #"{"name":"\#($0)","path":"/x/SKILL.md","enabled":true}"# }.joined(separator: ",")
        return [method("skills/list"), result(#"{"data":[{"cwd":"/w","skills":[\#(skills)],"errors":[]}]}"#)]
    }

    /// The next message's turn.
    private func turn(_ id: String = "u1", thread: String = "th-1") -> [String] {
        [method("turn/start"), result(#"{"turn":{"id":"\#(id)","status":"inProgress"}}"#),
         notify("turn/started", #"{"threadId":"\#(thread)","turn":{"id":"\#(id)","status":"inProgress"}}"#),
         item("started", #"{"type":"userMessage","id":"um-\#(id)","content":[]}"#, turn: id, thread: thread)]
    }

    private func item(_ phase: String, _ json: String, turn: String = "u1", thread: String = "th-1") -> String {
        notify("item/\(phase)", #"{"threadId":"\#(thread)","turnId":"\#(turn)","item":\#(json)}"#)
    }

    private func delta(_ text: String, item: String = "m1", turn: String = "u1", kind: String = "agentMessage/delta",
                       thread: String = "th-1") -> String {
        notify("item/\(kind)", #"{"threadId":"\#(thread)","turnId":"\#(turn)","itemId":"\#(item)","delta":"\#(text)"}"#)
    }

    private func completed(_ status: String = "completed", turn: String = "u1", error: String = "null",
                           thread: String = "th-1") -> String {
        notify("turn/completed", #"{"threadId":"\#(thread)","turn":{"id":"\#(turn)","status":"\#(status)","error":\#(error)}}"#)
    }

    private func failed(_ message: String, _ info: String = "null") -> String {
        completed("failed", error: #"{"message":"\#(message)","codexErrorInfo":\#(info)}"#)
    }

    private func steerAccepted(_ id: String = "u1") -> [String] { [method("turn/steer"), result(#"{"turnId":"\#(id)"}"#)] }

    private func userMessage(_ turn: String = "u1") -> String {
        item("started", #"{"type":"userMessage","id":"um-more","content":[]}"#, turn: turn)
    }

    // MARK: - Helpers

    private var known: Set<String> { Set(AgentFixture.knownFeatures) }

    private func conversation(model: String? = "gpt-x", session: String? = nil, webSearch: Bool = true,
                              timing: AgentTiming = .init(), lineLimit: Int = NDJSONLineDecoder.maxLineBytes) -> CodexConversation {
        CodexConversation(model: model, session: session, webSearch: webSearch, launcher: fixture.launcher, timing: timing,
                          lineLimit: lineLimit)
    }

    /// The stream's events up to its end; a stream that doesn't end within 30 s fails the test.
    private func events(_ stream: AsyncStream<AgentEvent>) async -> [AgentEvent] {
        let reading = Task {
            var all: [AgentEvent] = []
            for await event in stream { all.append(event) }
            return all
        }
        let guardTask = Task {
            try await Task.sleep(for: .seconds(30))
            Issue.record("the reply did not end")
            reading.cancel()
        }
        defer { guardTask.cancel() }
        return await reading.value
    }

    private func answer(_ conversation: CodexConversation, _ text: String = "hi") async -> [AgentEvent] {
        await events(await conversation.send(AgentMessage(text: text)))
    }

    private func rest(_ reply: inout AsyncStream<AgentEvent>.Iterator) async -> [AgentEvent] {
        var all: [AgentEvent] = []
        while let event = await reply.next() { all.append(event) }
        return all
    }

    private func until(_ what: String, _ condition: () async -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while await !condition() {
            guard ContinuousClock.now < deadline else { Issue.record("never: \(what)"); return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    private func text(_ events: [AgentEvent]) -> String {
        events.map { if case .text(let piece) = $0 { piece } else { "" } }.joined()
    }

    /// The line the program read with this method, as an object.
    private func written(_ name: String) throws -> [String: JSONValue] {
        let lines = fixture.received().compactMap { try? JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8)) }
        let line = try #require(lines.last { $0["method"] == .string(name) })
        #expect(line["jsonrpc"] == nil)
        guard case .object(let params)? = line["params"] else { return [:] }
        return params
    }

    // MARK: - Starting

    @Test func answersInOrder() async throws {
        try fixture.writeScript(handshake() + turn() + [
            delta("hm", item: "r1", kind: "reasoning/summaryTextDelta"), delta("Hel"), delta("lo"), completed(), waiting,
        ])
        let codex = conversation()
        #expect(await answer(codex) == [.session("th-1"), .thinking("hm"), .text("Hel"), .text("lo"), .finished])
        let start = try #require(fixture.starts().first)
        #expect(start.arguments == CodexLimits.arguments(webSearch: true, servers: [], features: known))
        // macOS adds the last one by itself; /bin/sh may add others, which the wrapper drops.
        #expect(start.environment.filter { $0 != "__CF_USER_TEXT_ENCODING" }
            == ["BISMUTH_FAKE_LOG", "BISMUTH_FAKE_SCRIPT", "BISMUTH_RUN", "HOME", "LANG", "PATH", "TMPDIR", "USER"])
        let work = try fixture.launcher.workFolder(.codex).path
        #expect(try written("thread/start") == [
            "model": .string("gpt-x"), "cwd": .string(work), "approvalPolicy": .string("never"),
            "sandbox": .string("read-only"), "developerInstructions": .string(AgentText.systemPrompt),
        ])
        #expect(try written("turn/start") == [
            "threadId": .string("th-1"), "input": .array([.object(["type": .string("text"), "text": .string("hi")])]),
        ])
        await codex.close()
    }

    @Test func aPictureGoesAlong() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        let codex = conversation(model: nil)
        let picture = AgentPicture(mediaType: "image/png", data: Data([1, 2, 3]))
        _ = await events(await codex.send(AgentMessage(text: "look", pictures: [picture])))
        #expect(try written("turn/start")["input"] == .array([
            .object(["type": .string("text"), "text": .string("look")]),
            .object(["type": .string("image"), "url": .string("data:image/png;base64,AQID")]),
        ]))
        // Without a choice Codex picks the model.
        #expect(try written("thread/start")["model"] == nil)
        await codex.close()
    }

    @Test func secondMessageUsesTheSameProgram() async throws {
        try fixture.writeScript(handshake() + turn("u1") + [delta("1"), completed()] + turn("u2")
            + [delta("2", turn: "u2"), completed(turn: "u2"), waiting])
        let codex = conversation()
        #expect(text(await answer(codex, "one")) == "1")
        #expect(await answer(codex, "two") == [.session("th-1"), .text("2"), .finished])
        #expect(fixture.starts().count == 1)
        #expect(fixture.listCalls().count == 1)
        await codex.close()
    }

    @Test func theServersAreSwitchedOffByName() async throws {
        try fixture.writeMCPList(#"echo '[{"name":"docs","transport":{"env":{"TOKEN":"s3cret"}}},{"name":"a.b"}]'"#)
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        let codex = conversation()
        #expect(await answer(codex) == [.session("th-1"), .finished])
        #expect(fixture.starts().first?.arguments == CodexLimits.arguments(webSearch: true, servers: ["docs", "a.b"], features: known))
        #expect(fixture.listCalls()
            == [CodexLimits.listArguments(webSearch: true, disabling: ["plugins", "remote_plugin"]).joined(separator: " ")])
        #expect(!fixture.received().contains { $0.contains("s3cret") })
        await codex.close()
    }

    @Test func noListNoStart() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        for broken in ["echo 'not a list'", "echo '[]'; exit 1", "echo 'boom s3cret' >&2; exit 2"] {
            try fixture.writeMCPList(broken)
            let codex = conversation()
            #expect(await answer(codex) == [.failed(.crashed)], "\(broken)")
            #expect(await codex.programID == nil)
            await codex.close()
        }
        #expect(fixture.starts().isEmpty)
    }

    @Test func aListThatHangsIsNotStarting() async throws {
        let child = fixture.root.appendingPathComponent("list-child")
        try fixture.writeMCPList("echo $$ > '\(child.path)'; exec /bin/sleep 60")
        // Long enough for the list's program to start on a busy Mac.
        let codex = conversation(timing: AgentTiming(starting: .seconds(5)))
        #expect(await answer(codex) == [.failed(.notStarting)])
        let pid = try #require(Int32(String(contentsOf: child, encoding: .utf8).trimmingCharacters(in: .newlines)))
        await codex.close()
        #expect(!alive(pid))
        #expect(fixture.starts().isEmpty)
    }

    @Test func stopAndCloseWhileListing() async throws {
        let child = fixture.root.appendingPathComponent("list-child")
        try fixture.writeMCPList("echo $$ > '\(child.path)'; exec /bin/sleep 60")
        let codex = conversation()
        let reply = await codex.send(AgentMessage(text: "hi"))
        await until("the list is asked for") { (try? String(contentsOf: child, encoding: .utf8))?.hasSuffix("\n") == true }
        let pid = try #require(Int32(String(contentsOf: child, encoding: .utf8).trimmingCharacters(in: .newlines)))
        let before = ContinuousClock.now
        await codex.stop()
        #expect(await events(reply) == [.stopped])
        await codex.close()
        #expect(ContinuousClock.now - before < .seconds(5))
        await until("the list's program is gone") { !alive(pid) }
        #expect(fixture.starts().isEmpty)
    }

    @Test func modelsAreListed() async throws {
        let first = #"{"id":"a","model":"a","displayName":"A-1","hidden":false},"#
            + #"{"id":"h","model":"h","displayName":"Hidden","hidden":true}"#
        // The fake knows only the id of the line it read last, so it reads and answers in the order of the writes.
        let second = models(#"{"id":"b","model":"b","displayName":"B-2","hidden":false}"#)
        try fixture.writeScript([method("initialize"), result("{}"), method("model/list"), models(first, cursor: #""more""#),
                                 ] + listing() + [method("model/list"), second,
                                 method("thread/start"), result(#"{"thread":{"id":"th-1"}}"#), method("turn/start"),
                                 result(#"{"turn":{"id":"u1"}}"#), completed(), waiting])
        let codex = conversation()
        let all = await answer(codex)
        #expect(all.contains(.models([AgentModel(id: "a", name: "A-1"), AgentModel(id: "b", name: "B-2")])))
        #expect(all.filter { if case .models = $0 { true } else { false } }.count == 1)
        await codex.close()
    }

    @Test func resumesAThread() async throws {
        let old = #"{"thread":{"id":"th-9","turns":[{"items":[{"type":"agentMessage","id":"o","text":"old"}]}]}}"#
        try fixture.writeScript([method("initialize"), result("{}"), method("model/list"), models()] + listing()
            + [method("thread/resume"), result(old)] + turn(thread: "th-9") + [completed(thread: "th-9"), waiting])
        let codex = conversation(session: "th-9")
        #expect(await answer(codex) == [.session("th-9"), .finished])
        let work = try fixture.launcher.workFolder(.codex).path
        #expect(try written("thread/resume") == [
            "threadId": .string("th-9"), "excludeTurns": .bool(true), "model": .string("gpt-x"), "cwd": .string(work),
            "approvalPolicy": .string("never"), "sandbox": .string("read-only"),
            "developerInstructions": .string(AgentText.systemPrompt),
        ])
        await codex.close()
    }

    @Test func resumesAfterIdle() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        let codex = conversation(timing: AgentTiming(idle: .milliseconds(50)))
        #expect(await answer(codex).last == .finished)
        await until("the idle program closed") { await codex.programID == nil }
        try fixture.writeScript(handshake(start: "thread/resume") + turn() + [completed(), waiting])
        #expect(await answer(codex) == [.session("th-1"), .finished])
        #expect(try written("thread/resume")["threadId"] == .string("th-1"))
        #expect(fixture.starts().count == 2)
        #expect(fixture.listCalls().count == 2)
        await codex.close()
    }

    @Test func aProgramThatDiedBetweenMessagesIsStartedAgain() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), #"{"exit":0}"#])
        let codex = conversation()
        #expect(await answer(codex).last == .finished)
        await until("the program's end was seen") { await codex.programID == nil }
        try fixture.writeScript(handshake(start: "thread/resume") + turn() + [completed(), waiting])
        #expect(await answer(codex).last == .finished)
        #expect(fixture.starts().count == 2)
        await codex.close()
    }

    @Test func aMissingThreadIsSessionGone() async throws {
        for words in ["no rollout found for thread id th-9", "invalid session id: invalid character"] {
            try fixture.writeScript([method("initialize"), result("{}"), method("model/list"), models()] + listing()
                + [method("thread/resume"), refusal(words), waiting])
            let codex = conversation(session: "th-9")
            #expect(await answer(codex) == [.failed(.sessionGone)], "\(words)")
            #expect(await codex.programID == nil)
            await codex.close()
        }
    }

    @Test func slashArrivesAsText() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        let codex = conversation()
        #expect(await answer(codex, " /logout").last == .finished)
        // The app server takes the text as it is; it has no commands.
        #expect(try written("turn/start")["input"] == .array([.object(["type": .string("text"), "text": .string(" /logout")])]))
        await codex.close()
    }

    /// A thread that never ran a turn isn't kept by the program, so it is not resumed.
    @Test func aStopBeforeTheTurnStartsANewThread() async throws {
        try fixture.writeScript([method("initialize"), result("{}")] + listing() + [method("thread/start"), gate("never")])
        let codex = conversation()
        let reply = await codex.send(AgentMessage(text: "hi"))
        await until("the thread was asked for") { fixture.received().contains { $0.contains("thread/start") } }
        await codex.stop()
        #expect(await events(reply) == [.stopped])
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        #expect(await answer(codex) == [.session("th-1"), .finished])
        #expect(!fixture.received().contains { $0.contains("thread/resume") })
        await codex.close()
    }

    // MARK: - Answers

    @Test func textItemsAreParagraphs() async throws {
        try fixture.writeScript(handshake() + turn() + [
            delta("I'll look.", item: "m1"),
            item("completed", #"{"type":"agentMessage","id":"m1","phase":"commentary","text":"I'll look."}"#),
            item("completed", #"{"type":"agentMessage","id":"m2","phase":"final_answer","text":"Found it."}"#),
            completed(), waiting,
        ])
        let codex = conversation()
        #expect(text(await answer(codex)) == "I'll look.\n\nFound it.")
        await codex.close()
    }

    @Test func reasoningIsThinking() async throws {
        func part(_ text: String, _ index: Int) -> String {
            notify("item/reasoning/summaryTextDelta",
                   #"{"threadId":"th-1","turnId":"u1","itemId":"r1","summaryIndex":\#(index),"delta":"\#(text)"}"#)
        }
        try fixture.writeScript(handshake() + turn() + [
            part("a", 0), part("a", 0), part("b", 1),
            item("completed", #"{"type":"reasoning","id":"r1","summary":["aa","b"]}"#),
            item("completed", #"{"type":"reasoning","id":"r2","summary":["c"]}"#),
            completed(), waiting,
        ])
        let codex = conversation()
        #expect(await answer(codex) == [
            .session("th-1"), .thinking("a"), .thinking("a"), .thinking("\n\nb"), .thinking("\n\nc"), .finished,
        ])
        await codex.close()
    }

    @Test func otherThreadsAreNotShown() async throws {
        try fixture.writeScript(handshake() + turn() + [
            delta("other", item: "x", turn: "h1", thread: "helper"), completed(turn: "h1", thread: "helper"), delta("mine"),
            completed(), waiting,
        ])
        let codex = conversation()
        #expect(await answer(codex) == [.session("th-1"), .text("mine"), .finished])
        await codex.close()
    }

    @Test func webSearchIsShown() async throws {
        let empty = #"{"type":"webSearch","id":"w1","query":"","action":null,"results":null}"#
        let found = #"{"type":"webSearch","id":"w1","query":"swift","action":{"type":"search","query":"swift"},"#
            + #""results":[{"title":"Swift.org","url":"https://swift.org"}]}"#
        let atOnce = #"{"type":"webSearch","id":"w2","query":"q2","action":null,"results":null}"#
        let never = #"{"type":"webSearch","id":"w3","query":"","action":null,"results":null}"#
        try fixture.writeScript(handshake() + turn() + [
            item("started", empty), item("completed", found), item("started", atOnce), item("completed", atOnce),
            item("started", never), item("completed", never), completed(), waiting,
        ])
        let codex = conversation()
        #expect(await answer(codex) == [
            .session("th-1"),
            // At once, and again when what it looks for is known.
            .toolStarted(id: "w1", name: "web_search", input: ["query": .string("")]),
            .toolStarted(id: "w1", name: "web_search", input: ["query": .string("swift")]),
            .toolFinished(id: "w1", result: "Swift.org\nhttps://swift.org", failed: false),
            .toolStarted(id: "w2", name: "web_search", input: ["query": .string("q2")]),
            .toolFinished(id: "w2", result: "", failed: false),
            .toolStarted(id: "w3", name: "web_search", input: ["query": .string("")]),
            .toolFinished(id: "w3", result: "", failed: false),
            .finished,
        ])
        await codex.close()
    }

    @Test func withoutWebSearchASearchEndsTheReply() async throws {
        try fixture.writeScript(handshake() + turn() + [
            item("started", #"{"type":"webSearch","id":"w1","query":"q"}"#), hang,
        ])
        let codex = conversation(webSearch: false)
        #expect(await answer(codex).last == .failed(.forbiddenTool("webSearch")))
        #expect(fixture.starts().first?.arguments.contains(#"web_search="disabled""#) == true)
        await codex.close()
    }

    // MARK: - Tools

    @Test func aCommandEndsTheReply() async throws {
        try fixture.writeScript(handshake() + turn() + [
            #"{"ignoreSignals":true}"#, gate("go"),
            item("started", #"{"type":"commandExecution","id":"c1","command":"ls","status":"inProgress"}"#),
            delta("after"), hang,
        ])
        let codex = conversation()
        var reply = await codex.send(AgentMessage(text: "hi")).makeAsyncIterator()
        #expect(await reply.next() == .session("th-1"))
        let pid = try #require(await codex.programID)
        try open("go")
        #expect(await rest(&reply) == [.failed(.forbiddenTool("commandExecution"))])
        #expect(await codex.programID == nil)
        await until("the program is gone") { !alive(pid) }
        await codex.close()
    }

    @Test func otherItemsEndTheReply() async throws {
        for (type, thread) in [("mcpToolCall", "th-1"), ("subAgentActivity", "th-1"), ("commandExecution", "helper"),
                               ("somethingNew", "th-1")] {
            try fixture.writeScript(handshake() + turn() + [
                item("started", #"{"type":"\#(type)","id":"c1"}"#, thread: thread), hang,
            ])
            let codex = conversation()
            #expect(await answer(codex) == [.session("th-1"), .failed(.forbiddenTool(type))], "\(type)")
            await codex.close()
        }
    }

    @Test func anEditIsRefusedAndTheReplyGoesOn() async throws {
        let edit = #"{"type":"fileChange","id":"f1","changes":[],"status":"inProgress"}"#
        let declined = #"{"type":"fileChange","id":"f1","changes":[],"status":"declined"}"#
        try fixture.writeScript(handshake() + turn() + [
            item("started", edit), item("completed", declined), delta("on"), completed(), waiting,
        ])
        let codex = conversation()
        #expect(await answer(codex) == [.session("th-1"), .refused(tool: "Edit"), .text("on"), .finished])
        await codex.close()
    }

    @Test func anEditThatWentThroughEndsTheReply() async throws {
        try fixture.writeScript(handshake() + turn() + [
            item("completed", #"{"type":"fileChange","id":"f1","changes":[],"status":"completed"}"#), hang,
        ])
        let codex = conversation()
        #expect(await answer(codex).last == .failed(.forbiddenTool("fileChange")))
        await codex.close()
    }

    @Test func requestsAreRefused() async throws {
        let approval = send(#"{"id":7,"method":"item/commandExecution/requestApproval","params":{}}"#)
        let input = send(#"{"id":"q","method":"item/tool/requestUserInput","params":{}}"#)
        try fixture.writeScript(handshake() + turn() + [
            approval, expect("Not available in this chat."), input, expect("Not available in this chat."), completed(), waiting,
        ])
        let codex = conversation()
        #expect(await answer(codex) == [.session("th-1"), .finished])
        let answers = fixture.received().filter { $0.contains(#""error""#) }
        #expect(answers == [#"{"error":{"code":-32601,"message":"Not available in this chat."},"id":7}"#,
                            #"{"error":{"code":-32601,"message":"Not available in this chat."},"id":"q"}"#])
        await codex.close()
    }

    // MARK: - Stop

    @Test func stopBeforeAnythingStarted() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        let codex = conversation()
        let reply = await codex.sendAndStop(AgentMessage(text: "hi"))
        #expect(await events(reply) == [.stopped])
        #expect(await answer(codex).last == .finished)
        #expect(fixture.starts().count == 1)
        await codex.close()
    }

    @Test func stopWhileStarting() async throws {
        try fixture.writeScript([method("initialize"), hang])
        let codex = conversation()
        let reply = await codex.send(AgentMessage(text: "hi"))
        await until("the program was asked") { !fixture.received().isEmpty }
        let pid = try #require(await codex.programID)
        await codex.stop()
        #expect(await events(reply) == [.stopped])
        await until("the program is gone") { !alive(pid) }
        await codex.close()
    }

    private func stopWhileWriting(times: Int) async throws {
        try fixture.writeScript(handshake() + turn() + [
            delta("part"), method("turn/interrupt"), result("{}"), delta("late"), completed("interrupted"),
        ] + turn("u2") + [delta("next", turn: "u2"), completed(turn: "u2"), waiting])
        let codex = conversation()
        var reply = await codex.send(AgentMessage(text: "one")).makeAsyncIterator()
        #expect(await reply.next() == .session("th-1"))
        #expect(await reply.next() == .text("part"))
        for _ in 0..<times { await codex.stop() }
        #expect(await reply.next() == .stopped)
        #expect(await reply.next() == nil)
        await codex.stop() // nothing is running
        #expect(await answer(codex, "two") == [.session("th-1"), .text("next"), .finished])
        #expect(fixture.starts().count == 1)
        #expect(fixture.received().filter { $0.contains("turn/interrupt") }.count == 1)
        #expect(try written("turn/interrupt") == ["threadId": .string("th-1"), "turnId": .string("u1")])
        await codex.close()
    }

    @Test func stopWhileWriting() async throws { try await stopWhileWriting(times: 1) }

    @Test func stopTwice() async throws { try await stopWhileWriting(times: 2) }

    @Test func stopBeforeTheTurnHasAnId() async throws {
        try fixture.writeScript(handshake() + [
            method("turn/start"), gate("go"), result(#"{"turn":{"id":"u1"}}"#), method("turn/interrupt"),
            completed("interrupted"), waiting,
        ])
        let codex = conversation()
        let reply = await codex.send(AgentMessage(text: "hi"))
        await until("the turn was asked for") { fixture.received().contains { $0.contains("turn/start") } }
        await codex.stop()
        try open("go")
        #expect(await events(reply).last == .stopped)
        #expect(await codex.programID != nil)
        await codex.close()
    }

    @Test func aStopThatIsNotAnsweredEndsTheProgram() async throws {
        try fixture.writeScript(handshake() + turn() + [delta("part"), hang])
        let codex = conversation()
        var reply = await codex.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        _ = await reply.next()
        let pid = try #require(await codex.programID)
        await codex.stop()
        #expect(await rest(&reply) == [.stopped])
        #expect(await codex.programID == nil)
        await until("the program is gone") { !alive(pid) }
        await codex.close()
    }

    @Test func aDroppedConversationEndsItsReply() async throws {
        try fixture.writeScript(handshake() + turn() + [delta("part"), hang])
        var codex: CodexConversation? = conversation()
        let stream = try #require(await codex?.send(AgentMessage(text: "hi")))
        let (passed, passing) = AsyncStream<AgentEvent>.makeStream()
        let forwarding = Task {
            for await event in stream { passing.yield(event) }
            passing.finish()
        }
        var reply = passed.makeAsyncIterator()
        _ = await reply.next()
        #expect(await reply.next() == .text("part"))
        let pid = try #require(await codex?.programID)
        codex = nil
        #expect(await events(passed) == [.stopped])
        await until("the program is gone") { !alive(pid) }
        forwarding.cancel()
    }

    @Test func stopAsTheResultArrives() async throws {
        let rounds = (1...8).flatMap { turn("u\($0)") + [delta("x", turn: "u\($0)"), completed(turn: "u\($0)")] }
        try fixture.writeScript(handshake() + rounds + [waiting])
        let codex = conversation()
        for _ in 0..<8 {
            var reply = await codex.send(AgentMessage(text: "question")).makeAsyncIterator()
            _ = await reply.next()
            #expect(await reply.next() == .text("x"))
            await codex.stop()
            let end = await rest(&reply)
            #expect(end == [.finished] || end == [.stopped])
        }
        #expect(fixture.starts().count == 1)
        await codex.close()
    }

    /// The handshake for a program that may be asked to start or to resume: the third request is the thread's.
    private var eitherHandshake: [String] {
        [method("initialize"), result("{}"), method("model/list"), models()] + listing()
            + [send(#"{"id":4,"result":{"thread":{"id":"th-1"}}}"#)]
    }

    @Test func sendingAsTheIdleProgramClosesStillAnswers() async throws {
        let turns = (1...4).flatMap { turn("u\($0)") + [completed(turn: "u\($0)")] }
        try fixture.writeScript(eitherHandshake + turns + [waiting])
        let codex = conversation(timing: AgentTiming(idle: .milliseconds(1)))
        for _ in 0..<4 { #expect(await answer(codex).last == .finished) }
        await codex.close()
    }

    @Test func aReaderThatGoesAwayStopsTheReply() async throws {
        try fixture.writeScript(handshake() + turn() + [method("turn/interrupt"), completed("interrupted")] + turn("u2")
            + [completed(turn: "u2"), waiting])
        let codex = conversation()
        let stream = await codex.send(AgentMessage(text: "one"))
        let reading = Task { for await _ in stream {} }
        await until("the turn was asked for") { fixture.received().contains { $0.contains("turn/start") } }
        reading.cancel()
        await until("the reply was stopped") { await !codex.isReplying }
        #expect(await answer(codex, "two").last == .finished)
        await codex.close()
    }

    @Test func aSecondSendWhileAnsweringIsTurnedDown() async throws {
        try fixture.writeScript(handshake() + turn() + [method("turn/interrupt"), completed("interrupted"), waiting])
        let codex = conversation()
        let first = await codex.send(AgentMessage(text: "one"))
        #expect(await answer(codex, "two") == [.failed(.other("Codex is still answering."))])
        await until("the turn was asked for") { fixture.received().contains { $0.contains("turn/start") } }
        await codex.stop()
        #expect(await events(first).last == .stopped)
        await codex.close()
    }

    private var lateTurn: String {
        notify("turn/started", #"{"threadId":"th-1","turn":{"id":"u9","status":"inProgress"}}"#)
    }

    @Test func aLateTurnThatEndedIsForgotten() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), gate("late"), lateTurn, gate("over"),
                                                        completed(turn: "u9")] + turn("u2") + [completed(turn: "u2"), waiting])
        let codex = conversation()
        #expect(await answer(codex, "one").last == .finished)
        try open("late")
        await until("the late turn began") { await codex.hasLateTurn }
        try open("over")
        await until("the late turn ended") { await !codex.hasLateTurn }
        #expect(await answer(codex, "two") == [.session("th-1"), .finished])
        #expect(fixture.starts().count == 1)
        await codex.close()
    }

    @Test func stopWhileStartingAgainAfterALateTurn() async throws {
        // The search for the program is held while "hold" exists.
        let hold = fixture.root.appendingPathComponent("hold")
        let bin = fixture.bin.path
        let launcher = AgentLauncher(dataDirectory: fixture.data, home: fixture.home, loginPath: {
            for _ in 0..<3000 where FileManager.default.fileExists(atPath: hold.path) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return bin
        }, extraFolders: [])
        let codex = CodexConversation(model: nil, session: nil, webSearch: true, launcher: launcher)
        try fixture.writeScript(handshake() + turn() + [completed(), gate("late"), lateTurn, waiting])
        #expect(await answer(codex, "one").last == .finished)
        try open("late")
        await until("the late turn began") { await codex.hasLateTurn }
        let old = try #require(await codex.programID)
        try open("hold")
        let reply = await codex.send(AgentMessage(text: "two"))
        await until("the old program is gone") { await codex.programID == nil && !alive(old) }
        await codex.stop()
        #expect(await events(reply) == [.stopped])
        try FileManager.default.removeItem(at: hold)
        try fixture.writeScript(handshake(start: "thread/resume") + turn() + [completed(), waiting])
        #expect(await answer(codex, "three").last == .finished)
        #expect(fixture.starts().count == 2)
        #expect(!fixture.received().contains { $0.contains(#""two""#) })
        await codex.close()
    }

    @Test func aTurnNobodyWaitsForGetsANewProgram() async throws {
        try fixture.writeScript(handshake() + turn() + [
            completed(), gate("late"),
            notify("turn/started", #"{"threadId":"th-1","turn":{"id":"u9","status":"inProgress"}}"#), waiting,
        ])
        let codex = conversation()
        #expect(await answer(codex, "one").last == .finished)
        try open("late")
        await until("the late turn began") { await codex.hasLateTurn }
        try fixture.writeScript(handshake(start: "thread/resume") + turn("u2") + [completed(turn: "u2"), waiting])
        let old = try #require(await codex.programID)
        #expect(await answer(codex, "two") == [.session("th-1"), .finished])
        #expect(!alive(old))
        #expect(fixture.starts().count == 2)
        await codex.close()
    }

    // MARK: - Steer

    @Test func steerGoesOnInTheSameReply() async throws {
        try fixture.writeScript(handshake() + turn() + [delta("A")] + steerAccepted()
            + [userMessage(), delta("B", item: "m2"), completed(), waiting])
        let codex = conversation()
        #expect(await codex.steer(AgentMessage(text: "more")) == false) // nothing is running
        var reply = await codex.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        #expect(await reply.next() == .text("A"))
        #expect(await codex.steer(AgentMessage(text: "more")))
        // The second `session` is where the app puts the message; the text after it starts anew.
        #expect(await rest(&reply) == [.session("th-1"), .text("B"), .finished])
        #expect(try written("turn/steer") == [
            "threadId": .string("th-1"), "expectedTurnId": .string("u1"),
            "input": .array([.object(["type": .string("text"), "text": .string("more")])]),
        ])
        await codex.close()
    }

    @Test func twoSteersInOneReply() async throws {
        try fixture.writeScript(handshake() + turn() + [delta("A")] + steerAccepted() + [userMessage(), delta("B", item: "m2")]
            + steerAccepted() + [userMessage(), delta("C", item: "m3"), completed(), waiting])
        let codex = conversation()
        var reply = await codex.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        #expect(await reply.next() == .text("A"))
        #expect(await codex.steer(AgentMessage(text: "more")))
        #expect(await reply.next() == .session("th-1"))
        #expect(await reply.next() == .text("B"))
        #expect(await codex.steer(AgentMessage(text: "again")))
        #expect(await rest(&reply) == [.session("th-1"), .text("C"), .finished])
        #expect(await codex.programID != nil)
        await codex.close()
    }

    @Test func aSteerBeforeTheTurnHasAnIdIsNotSent() async throws {
        try fixture.writeScript(handshake() + [method("turn/start"), gate("go"), result(#"{"turn":{"id":"u1"}}"#), completed(),
                                               waiting])
        let codex = conversation()
        let reply = await codex.send(AgentMessage(text: "hi"))
        await until("the turn was asked for") { fixture.received().contains { $0.contains("turn/start") } }
        #expect(await codex.steer(AgentMessage(text: "more")) == false)
        try open("go")
        #expect(await events(reply).last == .finished)
        #expect(!fixture.received().contains { $0.contains("turn/steer") })
        await codex.close()
    }

    /// The turn can take a message up before the request is answered; it must not be sent a second time.
    @Test func aSteerTakenUpBeforeItsAnswerIsAccepted() async throws {
        try fixture.writeScript(handshake() + turn() + [delta("A"), method("turn/steer"), userMessage(), completed(), waiting])
        let codex = conversation()
        var reply = await codex.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        _ = await reply.next()
        #expect(await codex.steer(AgentMessage(text: "more")))
        #expect(await rest(&reply) == [.session("th-1"), .finished])
        #expect(await codex.programID != nil)
        await codex.close()
    }

    @Test func modelsThatArriveLateComeWithTheNextReply() async throws {
        let late = #"{"id":2,"result":{"data":[{"id":"a","model":"a","displayName":"A-1","hidden":false}]}}"#
        let ping = send(#"{"id":"ping","method":"anything","params":{}}"#)
        try fixture.writeScript([method("initialize"), result("{}")] + listing() + [method("thread/start"),
                                 result(#"{"thread":{"id":"th-1"}}"#)] + turn() + [completed(), send(late), ping,
                                 expect("Not available")] + turn("u2") + [completed(turn: "u2"), waiting])
        let codex = conversation()
        #expect(await answer(codex, "one") == [.session("th-1"), .finished])
        // The answer to the request after them says the models have been read.
        await until("the models were read") { fixture.received().contains { $0.contains("Not available") } }
        let second = await answer(codex, "two")
        #expect(second.filter { $0 == .models([AgentModel(id: "a", name: "A-1")]) }.count == 1)
        await codex.close()
    }

    @Test func aRefusedSteerSaysSo() async throws {
        try fixture.writeScript(handshake() + turn() + [delta("A"), method("turn/steer"), refusal("no active turn to steer"),
                                                        completed(), waiting])
        let codex = conversation()
        var reply = await codex.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        #expect(await reply.next() == .text("A"))
        #expect(await codex.steer(AgentMessage(text: "more")) == false)
        #expect(await rest(&reply) == [.finished])
        #expect(await codex.programID != nil)
        await codex.close()
    }

    @Test func aSteerNeverTakenUpEndsTheProgram() async throws {
        try fixture.writeScript(handshake() + turn() + [delta("A")] + steerAccepted() + [completed(), waiting])
        let codex = conversation()
        var reply = await codex.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        _ = await reply.next()
        #expect(await codex.steer(AgentMessage(text: "more")))
        #expect(await rest(&reply) == [.finished])
        #expect(await codex.programID == nil)
        await codex.close()
    }

    @Test func stopAfterASteerEndsTheProgram() async throws {
        try fixture.writeScript(handshake() + turn() + [delta("A")] + steerAccepted()
            + [method("turn/interrupt"), completed("interrupted"), waiting])
        let codex = conversation()
        var reply = await codex.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        _ = await reply.next()
        #expect(await codex.steer(AgentMessage(text: "more")))
        await codex.stop()
        #expect(await rest(&reply) == [.stopped])
        #expect(await codex.programID == nil)
        await codex.close()
    }

    @Test func aSteerUnderWayEndsWithTheReply() async throws {
        try fixture.writeScript(handshake() + turn() + [delta("A"), method("turn/steer"), hang])
        let codex = conversation()
        var reply = await codex.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        _ = await reply.next()
        async let steered = codex.steer(AgentMessage(text: "more"))
        await until("the steer arrived") { fixture.received().contains { $0.contains("turn/steer") } }
        await codex.close()
        #expect(await steered == false)
        #expect(await rest(&reply) == [.stopped])
    }

    // MARK: - Failures

    private func failure(_ steps: [String], timing: AgentTiming = .init()) async throws -> [AgentEvent] {
        try fixture.writeScript(steps)
        let codex = conversation(timing: timing)
        let all = await answer(codex)
        await codex.close()
        return all
    }

    @Test func limitTextIsKept() async throws {
        for info in ["usageLimitExceeded", "rateLimitExceeded", "projectSpendLimitExceeded"] {
            let all = try await failure(handshake() + turn() + [failed("You've hit your usage limit.", #""\#(info)""#), waiting])
            #expect(all.last == .failed(.limit("You've hit your usage limit.")), "\(info)")
        }
    }

    // MARK: - Limits

    private func read(_ primary: String, _ secondary: String = "null") -> [String] {
        [method("account/rateLimits/read"), result(#"{"rateLimits":{"limitId":"codex","primary":\#(primary),"secondary":\#(secondary)}}"#)]
    }

    private func window(_ percent: Int, _ minutes: Int, _ resets: Int = 4_102_444_800) -> String {
        #"{"usedPercent":\#(percent),"windowDurationMins":\#(minutes),"resetsAt":\#(resets)}"#
    }

    private func updated(_ primary: String, id: String = "codex") -> String {
        notify("account/rateLimits/updated", #"{"rateLimits":{"limitId":"\#(id)","primary":\#(primary),"secondary":null}}"#)
    }

    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [AgentLimitsReport] = []
        func add(_ report: AgentLimitsReport) { lock.withLock { all.append(report) } }
        var list: [AgentLimitsReport] { lock.withLock { all } }
    }

    private func reporting(_ reports: Reports) -> CodexConversation {
        CodexConversation(model: "gpt-x", session: nil, webSearch: true, launcher: fixture.launcher,
                          onLimits: { reports.add($0) })
    }

    private func limit(_ name: String, _ percent: Int) -> AgentLimit {
        AgentLimit(name: name, percent: percent, resetsAt: Date(timeIntervalSince1970: 4_102_444_800))
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    @Test func limitsAreReadOnceAndUpdated() async throws {
        try fixture.writeScript(handshake() + turn("u1") + read(window(10, 300), window(40, 10080))
            + [updated(window(20, 300)), updated(window(90, 300), id: "other"), completed()]
            + turn("u2") + [completed(turn: "u2")] + read(window(30, 300), window(40, 10080)) + [waiting])
        let reports = Reports()
        let codex = reporting(reports)
        _ = await answer(codex, "one")
        _ = await answer(codex, "two")
        // The second reply brought no figures, so they are read once after it.
        #expect(await waitUntil { reports.list.count == 3 })
        #expect(reports.list == [
            AgentLimitsReport([limit("5-hour limit", 10), limit("Weekly limit", 40)], full: true),
            // Only what the update named: another chat may know better about the rest.
            AgentLimitsReport([limit("5-hour limit", 20)], full: false),
            AgentLimitsReport([limit("5-hour limit", 30), limit("Weekly limit", 40)], full: true),
        ])
        #expect(fixture.received().filter { $0.contains("account/rateLimits/read") }.count == 2)
        await codex.close()
    }

    /// The read after a reply holds nothing up: unanswered, the next reply runs, and it is not asked twice.
    @Test func theReadAfterAReplyIsNeverWaitedFor() async throws {
        try fixture.writeScript(handshake() + turn("u1") + [method("account/rateLimits/read"), refusal(Self.fetchFailed),
                                                            completed(), method("account/rateLimits/read")]
            + turn("u2") + [delta("2", turn: "u2"), completed(turn: "u2"), waiting])
        let codex = reporting(Reports())
        #expect(await answer(codex, "one").last == .finished)
        #expect(await answer(codex, "two") == [.session("th-1"), .text("2"), .finished])
        #expect(fixture.received().filter { $0.contains("account/rateLimits/read") }.count == 2)
        await codex.close()
    }

    private func reads() -> Int { fixture.received().filter { $0.contains("account/rateLimits/read") }.count }

    @Test func theLimitsAreReadAfterAStoppedReplyToo() async throws {
        try fixture.writeScript(handshake() + turn("u1") + [method("account/rateLimits/read"), refusal(Self.fetchFailed),
                                                            method("turn/interrupt"), result("{}"), completed("interrupted")]
            + read(window(30, 300)) + [waiting])
        let reports = Reports()
        let codex = reporting(reports)
        var reply = await codex.send(AgentMessage(text: "one")).makeAsyncIterator()
        #expect(await reply.next() == .session("th-1"))
        await until("the first read is written") { reads() == 1 }
        await codex.stop()
        #expect(await rest(&reply) == [.stopped])
        #expect(await waitUntil { reports.list.count == 1 })
        #expect(reads() == 2)
        await codex.close()
    }

    @Test func closingReadsNothing() async throws {
        try fixture.writeScript(handshake() + turn("u1") + [method("account/rateLimits/read"), refusal(Self.fetchFailed),
                                                            waiting])
        let codex = reporting(Reports())
        var reply = await codex.send(AgentMessage(text: "one")).makeAsyncIterator()
        #expect(await reply.next() == .session("th-1"))
        await until("the first read is written") { reads() == 1 }
        try await Task.sleep(for: .milliseconds(200))
        await codex.close()
        #expect(await rest(&reply) == [.stopped])
        #expect(reads() == 1)
    }

    @Test func anAnswerThatComesDuringTheNextReplyIsTaken() async throws {
        // The read after the first reply is request 7.
        let answer7 = send(#"{"id":7,"result":{"rateLimits":{"limitId":"codex","primary":\#(window(30, 300)),"secondary":null}}}"#)
        try fixture.writeScript(handshake() + turn("u1") + [method("account/rateLimits/read"), refusal(Self.fetchFailed),
                                                            completed(), method("account/rateLimits/read")]
            + turn("u2") + [answer7, delta("2", turn: "u2"), completed(turn: "u2"), waiting])
        let reports = Reports()
        let codex = reporting(reports)
        _ = await answer(codex, "one")
        #expect(await answer(codex, "two") == [.session("th-1"), .text("2"), .finished])
        #expect(await waitUntil { reports.list.count == 1 })
        #expect(reports.list == [AgentLimitsReport([limit("5-hour limit", 30)], full: true)])
        // Those figures were from before the second reply, so it is read after it as well.
        #expect(await waitUntil { reads() == 3 })
        await codex.close()
    }

    @Test func anAccountWithoutLimitsIsNotAskedAfterEveryReply() async throws {
        try fixture.writeScript(handshake() + turn("u1") + [method("account/rateLimits/read"), refusal(Self.noLimits[0]),
                                                            completed()]
            + turn("u2") + [completed(turn: "u2"), waiting])
        let codex = reporting(Reports())
        _ = await answer(codex, "one")
        _ = await answer(codex, "two")
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.received().filter { $0.contains("account/rateLimits/read") }.count == 1)
        await codex.close()
    }

    @Test func theReachedLimitGoesWithTheFailure() async throws {
        try fixture.writeScript(handshake() + turn() + read(window(100, 300), window(40, 10080))
            + [failed("You've hit your usage limit.", #""usageLimitExceeded""#), waiting])
        let codex = reporting(Reports())
        #expect(await answer(codex).last
            == .failed(.limit("You've hit your usage limit.", reached: limit("5-hour limit", 100))))
        await codex.close()
    }

    @Test func aWindowOfAnotherLengthLeavesNoOldName() async throws {
        try fixture.writeScript(handshake() + turn() + read(window(10, 300))
            + [updated(window(20, 10080)), completed(), waiting])
        let reports = Reports()
        let codex = reporting(reports)
        _ = await answer(codex)
        #expect(reports.list.last
            == AgentLimitsReport([limit("Weekly limit", 20)], full: false, removed: ["5-hour limit"]))
        await codex.close()
    }

    private static let noLimits = ["codex account authentication required to read rate limits",
                                   "chatgpt authentication required to read rate limits"]
    private static let noWindows = #"{"rateLimits":{"primary":null,"secondary":null}}"#
    private static let unreadable = ["{}", #"{"rateLimits":null}"#, #"{"rateLimits":{"primary":{"usedPercent":5}}}"#,
                                     #"{"rateLimits":{"primary":null,"secondary":7}}"#]
    private static let fetchFailed = "failed to fetch codex rate limits: unexpected status 503 Service Unavailable"

    /// Only Codex saying it has none clears them; any other error says nothing about them.
    @Test func onlyAnAccountWithoutLimitsClears() async throws {
        let cleared = [AgentLimitsReport([], full: true)]
        let answers = Self.noLimits.map { (refusal($0), cleared) }
            + [(result(Self.noWindows), cleared), (refusal(Self.fetchFailed), []), (refusal("something new"), [])]
            // A reply that can't be read says nothing either.
            + Self.unreadable.map { (result($0), []) }
        for (answer, expected) in answers {
            try fixture.writeScript(handshake() + turn() + [method("account/rateLimits/read"), answer,
                                                            delta("ok"), completed(), waiting])
            let reports = Reports()
            let codex = reporting(reports)
            #expect(await self.answer(codex).last == .finished)
            #expect(reports.list == expected, "\(answer)")
            await codex.close()
        }
    }

    @Test func aReadThatIsNeverAnsweredHoldsNothingUp() async throws {
        try fixture.writeScript(handshake() + turn("u1") + [method("account/rateLimits/read"), delta("1"), completed()]
            + turn("u2") + [delta("2", turn: "u2"), completed(turn: "u2"), waiting])
        let reports = Reports()
        let codex = reporting(reports)
        #expect(text(await answer(codex, "one")) == "1")
        #expect(await answer(codex, "two") == [.session("th-1"), .text("2"), .finished])
        #expect(reports.list.isEmpty)
        let pid = try #require(await codex.programID)
        await codex.close()
        #expect(!alive(pid))
    }

    // MARK: - Check now

    private func check(_ steps: [String], limit: Duration = .seconds(20)) async throws -> [AgentLimit]? {
        try fixture.writeScript(steps)
        return await CodexStatus.limits(launcher: fixture.launcher, limit: limit)
    }

    private var greeting: [String] { [method("initialize"), result("{}"), method("initialized")] }

    @Test func checkNowAsksAndSendsNothingToAModel() async throws {
        #expect(try await check(greeting + read(window(7, 300)) + [waiting]) == [limit("5-hour limit", 7)])
        let start = try #require(fixture.starts().first)
        #expect(start.arguments == CodexLimits.arguments(webSearch: false, servers: [], features: known))
        let methods = fixture.received().compactMap {
            (try? JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8)))?["method"]?.stringValue
        }
        #expect(methods == ["initialize", "initialized", "account/rateLimits/read"])
    }

    @Test func checkNowWithoutAnAnswer() async throws {
        for words in Self.noLimits {
            #expect(try await check(greeting + [method("account/rateLimits/read"), refusal(words)]) == [], "\(words)")
        }
        #expect(try await check(greeting + [method("account/rateLimits/read"), result(Self.noWindows)]) == [])
        for reply in Self.unreadable {
            #expect(try await check(greeting + [method("account/rateLimits/read"), result(reply)]) == nil, "\(reply)")
        }
        #expect(try await check(greeting + [method("account/rateLimits/read"), refusal(Self.fetchFailed)]) == nil)
        #expect(try await check([#"{"exit":1}"#]) == nil)
        #expect(try await check([hang], limit: .seconds(3)) == nil)
        try fixture.writeMCPList("exit 1")
        #expect(try await check([waiting]) == nil)
    }

    @Test func notSignedIn() async throws {
        for info in [#""unauthorized""#, #"{"httpConnectionFailed":{"httpStatusCode":401}}"#] {
            try fixture.writeScript(handshake() + turn() + [failed("unexpected status 401", info), waiting])
            let codex = conversation()
            #expect(await answer(codex).last == .failed(.notSignedIn), "\(info)")
            // After signing in, a new program reads the login again.
            #expect(await codex.programID == nil)
            await codex.close()
        }
        #expect(AgentFailure.notSignedIn.line(.codex) == "Codex isn't signed in. Run `codex login` in Terminal.")
    }

    @Test func offline() async throws {
        let all = try await failure(handshake() + turn() + [
            failed("Connection failed: error sending request", #"{"responseStreamDisconnected":{"httpStatusCode":null}}"#), waiting,
        ])
        #expect(all.last == .failed(.offline))
    }

    /// Codex goes on trying for ever when there is no network.
    @Test func endlessRetriesAreOffline() async throws {
        let retry = notify("error", #"{"threadId":"th-1","turnId":"u1","willRetry":true,"error":{"message":"Reconnecting... waiting for network","codexErrorInfo":{"responseStreamDisconnected":{"httpStatusCode":null}},"additionalDetails":"Connection failed: error sending request"}}"#)
        let busy = notify("error", #"{"threadId":"th-1","turnId":"u1","willRetry":true,"error":{"message":"Reconnecting... 1/5","codexErrorInfo":{"responseStreamDisconnected":{"httpStatusCode":null}},"additionalDetails":"high demand"}}"#)
        try fixture.writeScript(handshake() + turn() + [retry, retry, delta("x"), busy, busy, busy, retry, retry, delta("y"),
                                                        completed(), waiting])
        let codex = conversation()
        #expect(await answer(codex) == [.session("th-1"), .text("x"), .text("y"), .finished])
        await codex.close()
        let all = try await failure(handshake() + turn() + [retry, retry, retry, hang])
        #expect(all == [.session("th-1"), .failed(.offline)])
    }

    @Test func otherFailuresKeepCodexsWords() async throws {
        let all = try await failure(handshake() + turn() + [failed("We're experiencing high demand.", #""internalServerError""#), waiting])
        #expect(all.last == .failed(.other("We're experiencing high demand.")))
    }

    @Test func aTurnThatIsNotAccepted() async throws {
        let all = try await failure(handshake() + [method("turn/start"), refusal("input too large"), waiting])
        #expect(all == [.failed(.other("input too large"))])
    }

    @Test func crashMidAnswer() async throws {
        let all = try await failure(handshake() + turn() + [delta("part"), #"{"stderr":"secret /path"}"#, #"{"exit":1}"#])
        #expect(all == [.session("th-1"), .text("part"), .failed(.crashed)])
    }

    @Test func silentProgram() async throws {
        // Longer than the fake's own pauses on a busy Mac.
        let all = try await failure(handshake() + turn() + [hang], timing: AgentTiming(silent: .seconds(2)))
        #expect(all == [.session("th-1"), .failed(.silent)])
    }

    @Test func neverStarts() async throws {
        let all = try await failure([hang], timing: AgentTiming(starting: .seconds(1)))
        #expect(all == [.failed(.notStarting)])
    }

    /// Answering the greeting is not having started: the longer wait is for a thread.
    @Test func noThreadIsNotStarting() async throws {
        let all = try await failure([method("initialize"), result("{}"), hang], timing: AgentTiming(starting: .seconds(3)))
        #expect(all == [.failed(.notStarting)])
    }

    @Test func crashBeforeTheThreadExists() async throws {
        let all = try await failure([method("initialize"), result("{}")] + listing() + [method("thread/start"),
                                     #"{"stderr":"secret /path"}"#, #"{"exit":1}"#])
        #expect(all == [.failed(.crashed)])
    }

    /// More names than a command line holds.
    @Test func tooManyServersStartNothing() async throws {
        try fixture.writeMCPList(#"printf '['; /usr/bin/seq -f '{"name":"server-%012.0f"},' 1 30000; printf '{"name":"z"}]'"#)
        let codex = conversation()
        #expect(await answer(codex) == [.failed(.crashed)])
        #expect(fixture.starts().isEmpty)
        await codex.close()
    }

    @Test func aHugeSummaryIndexIsNoTrouble() async throws {
        try fixture.writeScript(handshake() + turn() + [
            notify("item/reasoning/summaryTextDelta",
                   #"{"threadId":"th-1","turnId":"u1","itemId":"r1","summaryIndex":1e300,"delta":"a"}"#),
            completed(), waiting,
        ])
        let codex = conversation()
        #expect(await answer(codex) == [.session("th-1"), .thinking("a"), .finished])
        await codex.close()
    }

    // MARK: - Features

    private var cannotLimit: AgentFailure {
        .other("This version of Codex can't be limited to chatting, so it wasn't started.")
    }

    @Test func unknownFeaturesAreNotNamed() async throws {
        let some = AgentFixture.knownFeatures.filter { !["apps", "code_mode_host"].contains($0) }
        try fixture.writeFeatures(some)
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        let codex = conversation()
        #expect(await answer(codex).last == .finished)
        let started = try #require(fixture.starts().first).arguments
        #expect(started == CodexLimits.arguments(webSearch: true, servers: [], features: Set(some)))
        #expect(!started.contains("apps"))
        #expect(!started.contains("--enable"))
        await codex.close()
    }

    @Test func aMissingOrRemovedSwitchStartsNothing() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        for name in ["shell_tool", "unified_exec", "hooks", "plugins"] {
            for gone in [true, false] {
                if gone {
                    try fixture.writeFeatures(AgentFixture.knownFeatures.filter { $0 != name })
                } else {
                    try fixture.writeFeatures(AgentFixture.knownFeatures, removed: [name])
                }
                let codex = conversation()
                #expect(await answer(codex) == [.failed(cannotLimit)], "\(name), gone: \(gone)")
                #expect(await codex.programID == nil)
                await codex.close()
            }
        }
        #expect(fixture.starts().isEmpty)
    }

    @Test func otherRemovedFeaturesAreStillSwitchedOff() async throws {
        try fixture.writeFeatures(AgentFixture.knownFeatures, removed: ["apps"])
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        let codex = conversation()
        #expect(await answer(codex).last == .finished)
        #expect(fixture.starts().first?.arguments == CodexLimits.arguments(webSearch: true, servers: [], features: known))
        await codex.close()
    }

    @Test func noFeatureListNoStart() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        for broken in ["echo 'no idea'", "exit 1", "printf 'shell_tool x true\\nunified_exec x true\\n'; exit 1", "true"] {
            try fixture.writeFeaturesShell(broken)
            let codex = conversation()
            #expect(await answer(codex) == [.failed(cannotLimit)], "\(broken)")
            await codex.close()
        }
        #expect(fixture.starts().isEmpty)
    }

    /// A plugin's server can't be switched off by name, so plugins are off for the list, where Codex knows the switch.
    @Test func theListIsAskedAgainWithoutAnUnknownSwitch() async throws {
        try fixture.writeFeatures(AgentFixture.knownFeatures.filter { $0 != "remote_plugin" })
        try fixture.writeMCPList(#"case "$*" in *remote_plugin*) exit 1;; esac; echo '[{"name":"docs"}]'"#)
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        let codex = conversation()
        #expect(await answer(codex).last == .finished)
        #expect(fixture.listCalls().last
            == CodexLimits.listArguments(webSearch: true, disabling: ["plugins"]).joined(separator: " "))
        #expect(fixture.starts().first?.arguments.contains("mcp_servers.docs.enabled=false") == true)
        await codex.close()
    }

    // MARK: - Skills

    /// A "$name" in a message puts that skill's file in front of the model, so every skill is switched off for the thread.
    @Test func theUsersSkillsAreSwitchedOff() async throws {
        for start in ["thread/start", "thread/resume"] {
            try fixture.writeScript(handshake(start: start, skills: ["mine", "a.b \\\"c\\\"", "mine"]) + turn()
                + [completed(), waiting])
            let codex = conversation(session: start == "thread/resume" ? "th-1" : nil)
            #expect(await answer(codex, "use $mine").last == .finished)
            let off = ["mine", #"a.b "c""#].map { JSONValue.object(["name": .string($0), "enabled": .bool(false)]) }
            #expect(try written(start)["config"] == .object(["skills.config": .array(off)]), "\(start)")
            #expect(try written("skills/list") == ["cwds": .array([.string(fixture.launcher.workFolder(.codex).path)])])
            await codex.close()
        }
    }

    @Test func noSkillsNoOverride() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        let codex = conversation()
        #expect(await answer(codex).last == .finished)
        #expect(try written("thread/start")["config"] == nil)
        await codex.close()
    }

    @Test func withoutTheSkillListNoThreadStarts() async throws {
        // No entry for the folder that was asked about is as good as no list.
        for answered in [refusal("unknown method"), result("{}"), result(#"{"data":[]}"#),
                         result(#"{"data":[{"skills":[{"path":"/x"}]}]}"#)] {
            try fixture.writeScript([method("initialize"), result("{}"), method("skills/list"), answered, waiting])
            let codex = conversation()
            #expect(await answer(codex) == [.failed(cannotLimit)], "\(answered)")
            #expect(!fixture.received().contains { $0.contains("thread/start") })
            await codex.close()
        }
    }

    @Test func aNewSkillGetsANewProgram() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), notify("skills/changed", "{}"),
                                                        send(#"{"id":"ping","method":"anything","params":{}}"#),
                                                        expect("Not available"), waiting])
        let codex = conversation()
        #expect(await answer(codex).last == .finished)
        await until("the change was read") { fixture.received().contains { $0.contains("Not available") } }
        try fixture.writeScript(handshake(start: "thread/resume") + turn() + [completed(), waiting])
        #expect(await answer(codex).last == .finished)
        #expect(fixture.starts().count == 2)
        await codex.close()
    }

    /// The thread was told which skills to leave off; a newer one must not be named to it.
    @Test func noSteerOnceTheSkillsHaveChanged() async throws {
        try fixture.writeScript(handshake() + turn() + [delta("A"), notify("skills/changed", "{}"), delta("B"),
                                                        gate("go"), completed(), waiting])
        let codex = conversation()
        var reply = await codex.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        #expect(await reply.next() == .text("A"))
        #expect(await reply.next() == .text("B"))
        async let accepted = codex.steer(AgentMessage(text: "use $late"))
        // A message that was sent after all is answered when the turn ends.
        try await Task.sleep(for: .milliseconds(200))
        try open("go")
        #expect(await accepted == false)
        #expect(await rest(&reply) == [.finished])
        #expect(!fixture.received().contains { $0.contains("turn/steer") })
        await codex.close()
    }

    @Test func stopAndCloseWhileTheSkillsAreRead() async throws {
        for closing in [false, true] {
            try fixture.writeScript([method("initialize"), result("{}"), method("skills/list"), gate("never")])
            let codex = conversation()
            let reply = await codex.send(AgentMessage(text: "hi"))
            let asked = fixture.received().count { $0.contains("skills/list") }
            await until("the skills were asked for") { fixture.received().count { $0.contains("skills/list") } > asked }
            let pid = try #require(await codex.programID)
            if closing { await codex.close() } else { await codex.stop() }
            #expect(await events(reply) == [.stopped], "closing: \(closing)")
            await until("the program is gone") { !alive(pid) }
            #expect(!fixture.received().contains { $0.contains("thread/start") })
            await codex.close()
        }
    }

    // MARK: - Dropped while starting

    @Test func aConversationDroppedWhileListingStartsNothing() async throws {
        let child = fixture.root.appendingPathComponent("list-child")
        let gate = fixture.root.appendingPathComponent("list-go")
        try fixture.writeMCPList("echo $$ > '\(child.path)'; while [ ! -e '\(gate.path)' ]; do /bin/sleep 0.02; done; echo '[]'")
        var codex: CodexConversation? = conversation()
        let stream = try #require(await codex?.send(AgentMessage(text: "hi")))
        await until("the list is asked for") { (try? String(contentsOf: child, encoding: .utf8))?.hasSuffix("\n") == true }
        let pid = try #require(Int32(String(contentsOf: child, encoding: .utf8).trimmingCharacters(in: .newlines)))
        codex = nil
        #expect(await events(stream) == [.stopped])
        await until("the list's program is gone") { !alive(pid) }
        try Data().write(to: gate)
        #expect(fixture.starts().isEmpty)
    }

    @Test func closeEndsWhatTheProgramStarted() async throws {
        // A child of the program in its process group, which outlives the program unless the group is ended.
        let childFile = fixture.root.appendingPathComponent("child")
        let script = """
        #!/bin/sh
        case "$*" in
          *"mcp list --json") echo '[]'; exit 0;;
          "features list") . '\(fixture.features.path)'; exit 0;;
        esac
        /bin/sleep 60 </dev/null >/dev/null 2>&1 &
        echo $! > '\(childFile.path)'
        exec /bin/cat >/dev/null

        """
        try Data(script.utf8).write(to: fixture.bin.appendingPathComponent("codex"))
        let codex = conversation()
        let reply = await codex.send(AgentMessage(text: "hi"))
        await until("the child started") { (try? String(contentsOf: childFile, encoding: .utf8))?.hasSuffix("\n") == true }
        let child = try #require(Int32(String(contentsOf: childFile, encoding: .utf8).trimmingCharacters(in: .newlines)))
        await codex.close()
        #expect(await events(reply) == [.stopped])
        await until("the child is gone") { !alive(child) }
    }

    @Test func notInstalled() async throws {
        try FileManager.default.removeItem(at: fixture.bin.appendingPathComponent("codex"))
        let codex = conversation()
        #expect(await answer(codex) == [.failed(.notInstalled)])
        await codex.close()
    }

    @Test func aLineTooLongEndsTheReply() async throws {
        try fixture.writeScript(handshake() + turn() + [delta(String(repeating: "x", count: 4000)), hang])
        let codex = conversation(lineLimit: 1000)
        #expect(await answer(codex).last == .failed(.crashed))
        #expect(await codex.programID == nil)
        await codex.close()
    }

    // MARK: - Close

    @Test func closeKillsAStubbornProgram() async throws {
        try fixture.writeScript([#"{"ignoreSignals":true}"#] + handshake() + turn() + [completed(), hang])
        let codex = conversation()
        #expect(await answer(codex).last == .finished)
        let pid = try #require(await codex.programID)
        let before = ContinuousClock.now
        await codex.close()
        #expect(ContinuousClock.now - before < .seconds(3))
        #expect(!alive(pid))
    }

    @Test func twoClosesAtOnce() async throws {
        try fixture.writeScript([#"{"ignoreSignals":true}"#] + handshake() + turn() + [hang])
        let codex = conversation()
        var reply = await codex.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        let pid = try #require(await codex.programID)
        async let first: Void = codex.close()
        async let second: Void = codex.close()
        _ = await second
        #expect(!alive(pid))
        _ = await first
        #expect(await rest(&reply) == [.stopped])
    }

    @Test func closeWhileSending() async throws {
        try fixture.writeScript([hang])
        let codex = conversation()
        let reply = await codex.send(AgentMessage(text: "hi"))
        await codex.close()
        #expect(await events(reply) == [.stopped])
        #expect(await codex.programID == nil)
        // A closed conversation starts nothing.
        let starts = fixture.starts().count
        #expect(await answer(codex) == [.stopped])
        #expect(fixture.starts().count == starts)
    }

    @Test func endedProgramsAreForgotten() async throws {
        try fixture.writeScript(handshake() + turn() + [completed(), waiting])
        let codex = conversation(timing: AgentTiming(idle: .milliseconds(10)))
        for _ in 0..<3 {
            #expect(await answer(codex).last == .finished)
            await until("the program closed") { await codex.programID == nil }
            try fixture.writeScript(handshake(start: "thread/resume") + turn() + [completed(), waiting])
        }
        await until("nothing is kept") { await codex.endingCount == 0 }
        await codex.close()
    }

    // MARK: - Signed in

    @Test func statusIsTheExitCode() async throws {
        #expect(await CodexStatus.signedIn(launcher: fixture.launcher) == true)
        try Data("echo 'Not logged in' >&2; exit 1\n".utf8).write(to: fixture.loginStatus)
        #expect(await CodexStatus.signedIn(launcher: fixture.launcher) == false)
        // The shell's own "not found" and "not runnable" are not Codex's answer.
        for code in [126, 127] {
            try Data("exit \(code)\n".utf8).write(to: fixture.loginStatus)
            #expect(await CodexStatus.signedIn(launcher: fixture.launcher) == nil, "\(code)")
        }
        try Data("exec /bin/sleep 60\n".utf8).write(to: fixture.loginStatus)
        #expect(await CodexStatus.signedIn(launcher: fixture.launcher, limit: .milliseconds(200)) == nil)
        try FileManager.default.removeItem(at: fixture.bin.appendingPathComponent("codex"))
        #expect(await CodexStatus.signedIn(launcher: fixture.launcher) == nil)
    }
}

extension CodexConversation {
    /// `send`, then `stop` before the reply has had a turn on the actor.
    fileprivate func sendAndStop(_ message: AgentMessage) async -> AsyncStream<AgentEvent> {
        let reply = send(message)
        await stop()
        return reply
    }
}
