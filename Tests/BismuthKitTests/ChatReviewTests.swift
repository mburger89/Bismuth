@testable import BismuthAgents
import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
@testable import MetalUI
@testable import MetalUITesting
import Observation
import Testing

/// A host with a log the test drives; counts how often the ring is asked for.
@MainActor @Observable
private final class ReviewHost: ChatHost {
    var log = ChatLog()
    var isGenerating = false
    let ui = ChatUIState()
    @ObservationIgnored var ringReads = 0
    var ring: RingValues? {
        ringReads += 1
        return RingValues(percent: 40, level: .normal)
    }

    func send(_ text: String) {}
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
}

@MainActor
private func columnWindow(_ host: some ChatHost) throws -> TestWindow {
    let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(700))) {
        VStack(spacing: 0) { ChatColumn(host: host).equatable() }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    window.tick()
    window.tick()
    return window
}

@MainActor
private func appWindow(_ app: AppModel, width: Float = 1100, height: Float = 750) throws -> TestWindow {
    let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(height))) { rootView(app: app) }
    window.tick()
    window.tick()
    return window
}

@MainActor
private func has(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

/// The line that says who is ready, if the empty chat has one.
@MainActor
private func readyLine(_ window: TestWindow) throws -> String? {
    for _ in 0..<3 { window.tick() }
    return try window.elements { ($0.value ?? $0.label)?.hasSuffix(" is ready") == true }.first.flatMap { $0.value ?? $0.label }
}

extension ProcessSuites {
    @MainActor
    @Suite(.serialized) struct ChatReviewTests {
        // MARK: - 1. The empty chat

        @Test func theEmptyChatSaysReadyOnlyForAModelThatCanAnswerNow() async throws {
            try await withFixture(script: ["tokens": ["a"], "delayMs": 1, "loadDelayMs": 1500,
                                           "failLoadPathContaining": "medium"]) { f in
                await f.app.refreshModels()
                let w = try appWindow(f.app)
                #expect(try readyLine(w) == nil, "no model chosen")
                let small = try f.model(AppFixture.small)
                let loading = Task { await f.app.select(model: small) }
                #expect(await waitUntil { f.app.loadState == .loading(AppFixture.small) })
                #expect(try readyLine(w) == nil, "still loading")
                await loading.value
                #expect(try readyLine(w) == "Small Model is ready")
                f.app.engineDidStop()
                #expect(try readyLine(w) == nil, "not loaded")
                var settings = f.app.modelSettings(for: try f.model(AppFixture.medium))
                settings.contextLength = 512
                f.app.updateByHand(settings, for: try f.model(AppFixture.medium))
                await f.app.select(model: small)
                #expect(try readyLine(w) == "Small Model is ready")
            }
        }

        @Test func theEmptyChatSaysNothingOfAModelThatFailedToLoad() async throws {
            try await withFixture(script: ["tokens": ["a"], "failLoadPathContaining": "small"]) { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                guard case .failed = f.app.loadState else { Issue.record("expected a failed load"); return }
                #expect(try readyLine(appWindow(f.app)) == nil)
            }
        }

        @Test func theEmptyChatNamesAnAgentByItsTitleOnceItIsSignedIn() async throws {
            try await withFixture(withModels: false) { f in
                let w = try appWindow(f.app)
                let session = try #require(f.app.current)
                let agent = ChatAgent(kind: .claude, model: "opus", modelName: "Opus")
                f.app.agentsOn = true
                session.setAgent(agent)
                for status in [AgentStatus.checking, .notSignedIn, .notInstalled] {
                    f.app.agentStatus[.claude] = status
                    #expect(try readyLine(w) == nil, "\(status)")
                }
                f.app.agentStatus[.claude] = .ready
                #expect(try readyLine(w) == "\(agent.title) is ready")
            }
        }

        @Test func theEmptyChatSaysNothingWhileSomeoneElseHasTheEngine() async throws {
            try await withFixture { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                let w = try appWindow(f.app)
                #expect(try readyLine(w) == "Small Model is ready")
                for isChat in [false, true] {
                    let holder = EngineTurnLine.Holder(id: UUID(), label: "Other", isChat: isChat)
                    #expect(await f.app.turnLine.take(holder))
                    #expect(try readyLine(w) == nil, "held, chat: \(isChat)")
                    f.app.turnLine.release(holder.id)
                    #expect(try readyLine(w) == "Small Model is ready")
                }
                // A read-ahead gives way at once.
                let reader = EngineTurnLine.Holder(id: UUID(), label: "Chat", isChat: true)
                #expect(f.app.turnLine.takeBackground(reader) {})
                #expect(try readyLine(w) == "Small Model is ready")
                f.app.turnLine.release(reader.id)
            }
        }

        @Test func theEmptyChatSaysNothingOfAnAgentAtItsLimit() async throws {
            try await withFixture(withModels: false) { f in
                let w = try appWindow(f.app)
                let session = try #require(f.app.current)
                let agent = ChatAgent(kind: .claude, model: "opus", modelName: "Opus")
                f.app.agentsOn = true
                f.app.agentStatus[.claude] = .ready
                session.setAgent(agent)
                let later = Date().addingTimeInterval(3600)
                f.app.agentLimits[.claude] = [AgentLimit(name: "week", percent: 20, resetsAt: later),
                                              AgentLimit(name: "5h", percent: 100, resetsAt: later)]
                #expect(try readyLine(w) == nil)
                f.app.agentLimits[.claude] = [AgentLimit(name: "5h", percent: 99, resetsAt: later)]
                #expect(try readyLine(w) == "\(agent.title) is ready")
                // A window that has started again says nothing any more.
                f.app.agentLimits[.claude] = [AgentLimit(name: "5h", percent: 100, resetsAt: Date().addingTimeInterval(-60))]
                #expect(try readyLine(w) == "\(agent.title) is ready")
            }
        }

        @Test func theEmptyChatSaysNothingOfAModelWhoseFileIsGone() async throws {
            try await withFixture { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                let w = try appWindow(f.app)
                #expect(try readyLine(w) == "Small Model is ready")
                try FileManager.default.removeItem(at: f.modelsDirectory.appendingPathComponent("small.gguf"))
                await f.app.refreshModels()
                #expect(try readyLine(w) == nil)
            }
        }

        // MARK: - 2. Closing search

        @Test(arguments: [false, true])
        func closingSearchGivesTheKeyboardBackToTheMessageBox(byCross: Bool) async throws {
            try await withFixture(script: ["tokens": ["w"], "delayMs": 30_000]) { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                let w = try appWindow(f.app)
                let session = try #require(f.app.current)
                session.send("go")
                #expect(await waitUntil { session.isGenerating })
                w.typeKey("f", modifierFlags: .command)
                try await w.runUntil { has(w, "chat-search") }
                w.tick()
                if byCross {
                    try w.click(w.element(identifier: "chat-search-close"))
                } else {
                    w.typeKey(.escape)
                }
                try await w.runUntil { !has(w, "chat-search") }
                w.tick()
                w.typeText("typed")
                w.tick()
                #expect(session.ui.composer.draft == "typed")
                for _ in 0..<5 { w.typeKey(.delete) }
                w.tick()
                w.typeKey(.escape)
                #expect(await waitUntil { session.isStopping || !session.isGenerating }, "the second Escape stops the reply")
                session.stop()
            }
        }

        @Test func closingSearchByItsCrossLeavesAnotherFieldTheKeyboard() async throws {
            try await withFixture(withModels: false) { f in
                let w = try appWindow(f.app)
                let session = try #require(f.app.current)
                session.updateCard { $0.goal = CardLine(text: "Goal", by: .user) }
                session.ui.cardExpanded = true
                w.typeKey("f", modifierFlags: .command)
                try await w.runUntil { has(w, "chat-search") && has(w, "task-goal") }
                w.tick()
                try w.click(w.element(identifier: "task-goal"))
                w.tick()
                try w.click(w.element(identifier: "chat-search-close"))
                try await w.runUntil { !has(w, "chat-search") }
                w.tick()
                w.typeText("!")
                w.tick()
                #expect(session.ui.composer.draft.isEmpty)
                #expect(try w.element(identifier: "task-goal").value?.contains("!") == true)
            }
        }

        // MARK: - 3. The chat list's words

        private func running(_ name: String, _ arguments: [String: JSONValue] = [:], id: String = "t1",
                             origin: ToolOrigin? = nil) -> ChatBlock {
            var record = ToolBlockRecord(call: ToolCall(id: "c-\(id)", name: name, arguments: arguments), status: .running)
            record.origin = origin
            return .tool(id: id, record: record)
        }

        @Test(arguments: [("read_file", "Reading a file"), ("Read", "Reading a file"), ("LS", "Listing files"),
                          ("run_shell", "Running a command"), ("Bash", "Running a command"), ("Write", "Writing a file"),
                          ("Edit", "Changing a file"), ("Grep", "Searching files"), ("WebSearch", "Searching the web"),
                          ("WebFetch", "Reading pages"), ("web_look", "Reading pages"), ("watch_video", "Watching a video"),
                          ("task_update", "Updating the task"), ("recall", "Looking back in the chat"),
                          ("find_tools", "Looking up tools"), ("mcp__files__search", "Using files search")])
        func aRunningToolIsNamedAsItsChipIs(name: String, words: String) {
            #expect(ChatSession.doing([running(name)]) == words)
        }

        @Test func anUnknownToolIsSpelledAndCut() {
            let odd = "a\u{202E}b" + String(repeating: "x", count: 200)
            let words = ChatSession.doing([running(odd)])
            #expect(words.hasPrefix("Using a") && !words.unicodeScalars.contains("\u{202E}"))
            #expect(words.count <= "Using ".count + StepChip.wordLimit, "\(words.count) characters")
            #expect(words.hasSuffix("\u{2026}"))
        }

        @Test func theFirstOfSeveralRunningCallsIsTheOneNamed() {
            #expect(ChatSession.doing([running("run_shell", id: "t1"), running("read_file", id: "t2")]) == "Running a command")
        }

        @Test func anAgentsQuestionReadsLikeALocalOne() {
            func asks(_ name: String, _ arguments: [String: JSONValue]) -> String {
                ChatSession.asks(ToolBlockRecord(call: ToolCall(id: "c", name: name, arguments: arguments), status: .awaitingApproval))
            }
            #expect(asks("Bash", ["command": .string("ls -l\nrm x")]) == "Needs your OK to run ls -l")
            #expect(asks("Read", ["file_path": .string("/a/b.txt")]) == "Needs your OK to read b.txt")
            #expect(asks("Edit", ["file_path": .string("/a/b.txt")]) == "Needs your OK to change b.txt")
            #expect(asks("Write", ["file_path": .string("/a/b.txt")]) == "Needs your OK to write b.txt")
            #expect(asks("WebSearch", ["query": .string("q")]) == "Needs your OK to search the web")
            #expect(asks("WebFetch", ["url": .string("https://example.com/x")]) == "Needs your OK to open example.com")
            #expect(asks("x" + String(repeating: "y", count: 200), [:]).count <= "Needs your OK to use ".count + StepChip.wordLimit)
        }

        @Test func compactingAndStoppingHaveTheComposersWords() async throws {
            try await withFixture(script: ["tokens": ["w"], "delayMs": 30_000]) { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                let session = try #require(f.app.current)
                session.send("go")
                #expect(await waitUntil { session.isGenerating })
                session.updateCard { $0.plan = [PlanItem(text: "a step", status: .doing)] }
                #expect(session.activity.step == "a step")
                // As a compaction does: the bar says what goes on.
                session.hideWorking()
                session.isCompacting = true
                #expect(f.app.rowActivity(session).doing == "Compacting")
                #expect(session.activity.step == nil)
                session.isCompacting = false
                #expect(session.activity.step == "a step")
                session.stop()
                #expect(session.activity.doing == "Stopping\u{2026}" && session.activity.step == nil)
                #expect(await waitUntil { !session.isGenerating })
            }
        }

        // MARK: - 4. The title bar at the smallest width

        private func drawn(_ w: TestWindow, _ id: String) throws -> String {
            w.recordsDrawnText = true
            for _ in 0..<2 { w.window.setNeedsRedraw(); w.tick() }
            return try w.drawnText(in: w.element(identifier: id)).joined(separator: " ")
        }

        private func longModel(_ f: AppFixture) async throws -> ModelEntry {
            let name = "Qwen3 Coder Next 80B Instruct Uncensored Abliterated"
            try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("\(name).gguf"), name: name)
            await f.app.refreshModels()
            return try f.model(name)
        }

        @Test func aLoadErrorIsWholeBesideALongModelName() async throws {
            try await withFixture(script: ["tokens": ["a"], "failLoadPathContaining": "Abliterated"]) { f in
                await f.app.select(model: try longModel(f))
                guard case .failed(let message) = f.app.loadState else { Issue.record("expected a failed load"); return }
                f.app.current?.title = String(repeating: "a long title ", count: 6)
                let w = try appWindow(f.app, width: 700, height: 450)
                try await w.runUntil { has(w, "load-error") }
                let text = try drawn(w, "load-error")
                #expect(!text.contains("\u{2026}") && text.contains("load failed"), "drawn: \(text)")
                #expect(try w.element(identifier: "load-error").value == message, "VoiceOver hears all of it")
            }
        }

        @Test func loadingIsNeverCutBesideALongModelName() async throws {
            try await withFixture(script: ["tokens": ["a"], "loadDelayMs": 5000]) { f in
                let model = try await longModel(f)
                let load = Task { await f.app.select(model: model) }
                #expect(await waitUntil { f.app.loadState == .loading(model.displayName) })
                f.app.current?.title = String(repeating: "a long title ", count: 6)
                let w = try appWindow(f.app, width: 700, height: 450)
                try await w.runUntil { has(w, "load-state") }
                let text = try drawn(w, "load-state")
                #expect(text == "Loading\u{2026}", "drawn: \(text)")
                #expect(try w.element(identifier: "load-state").value == "Loading \(model.displayName)\u{2026}")
                await load.value
            }
        }

        @Test func servingIsNeverCutBesideALongModelName() async throws {
            try await withFixture(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 20]) { f in
                let model = try await longModel(f)
                await f.app.select(model: model)
                let host = ServeHost(app: f.app, port: 0, requiredKey: nil)
                let port = try await host.start()
                f.app.serveHost = host
                defer { host.stop(); f.app.serveHost = nil }
                f.app.current?.title = String(repeating: "a long title ", count: 6)
                let w = try appWindow(f.app, width: 700, height: 450)
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/responses", port: port,
                                            body: #"{"model":"\#(model.displayName)","stream":true,"input":"hi"}"#))
                _ = try #require(await c.read(until: "response.output_text.delta"))
                try await w.runUntil { has(w, "serve.window.status") }
                let text = try drawn(w, "serve.window.status")
                #expect(!text.contains("\u{2026}") && text.hasSuffix("is generating"), "drawn: \(text)")
            }
        }

        private let stoppedEngine = "the engine keeps stopping; Bismuth will try again in a few minutes"

        private func nameWidth(_ w: TestWindow) throws -> Float {
            try w.element(identifier: "model-picker").frame.size.width.value
        }

        @Test func aLongLoadErrorLeavesTheModelsName() async throws {
            try await withFixture { f in
                let model = try await longModel(f)
                await f.app.select(model: model)
                f.app.loadState = .failed("Couldn't load \(model.displayName): \(stoppedEngine)")
                f.app.current?.title = String(repeating: "a long title ", count: 6)
                let w = try appWindow(f.app, width: 700, height: 450)
                try await w.runUntil { has(w, "load-error") }
                let name = try nameWidth(w)
                #expect(name >= 80, "picker \(name)")
                #expect(try drawn(w, "model-picker").hasPrefix("Qwen"))
                let text = try drawn(w, "load-error")
                #expect(!text.contains("\u{2026}") && text.contains("few minutes"), "drawn: \(text)")
            }
        }

        @Test func theNameStaysBesideAnErrorServingAndBothBadges() async throws {
            try await withFixture(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 20]) { f in
                let model = try await longModel(f)
                await f.app.select(model: model)
                let host = ServeHost(app: f.app, port: 0, requiredKey: nil)
                let port = try await host.start()
                f.app.serveHost = host
                defer { host.stop(); f.app.serveHost = nil }
                f.app.updatePermissions { $0.level = .fullAccess; $0.scopes.sandbox = false }
                let w = try appWindow(f.app, width: 700, height: 450)
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/responses", port: port,
                                            body: #"{"model":"\#(model.displayName)","stream":true,"input":"hi"}"#))
                _ = try #require(await c.read(until: "response.output_text.delta"))
                f.app.loadState = .failed("Couldn't load \(model.displayName): \(stoppedEngine)")
                try await w.runUntil { has(w, "load-error") && has(w, "serve.stop") && has(w, "sandbox.off") }
                for _ in 0..<3 { w.tick() }
                let name = try nameWidth(w)
                #expect(name >= 80, "picker \(name)")
                // No room for the words here: the error and the badges are pictures that still say what they mean.
                #expect(try w.element(identifier: "load-error").label?.hasSuffix(stoppedEngine) == true)
                #expect(try w.element(identifier: "sandbox.off").label == "Sandbox off")
                #expect(try w.element(identifier: "full-access-badge").label == "Full access")
                #expect(try drawn(w, "serve.stop") == "Stop")
                let title = try w.element(identifier: "island.title").frame
                let picker = try w.element(identifier: "model-picker").frame
                for id in ["full-access-badge", "sandbox.off", "serve.stop", "permission-level", "model-settings"] {
                    let box = try w.element(identifier: id).frame
                    #expect(box.size.width.value > 8, "\(id) has width")
                    #expect(box.minX.value >= title.minX.value - 0.5 && box.maxX.value <= title.maxX.value + 0.5, "\(id) inside: \(box)")
                    #expect(picker.maxX.value <= box.minX.value + 0.5 || picker.minX.value >= box.maxX.value - 0.5, "\(id) under the name")
                }
            }
        }

        @Test func bothBadgesStayBesideALongLoadError() async throws {
            try await withFixture { f in
                let model = try await longModel(f)
                await f.app.select(model: model)
                f.app.updatePermissions { $0.level = .fullAccess; $0.scopes.sandbox = false }
                f.app.loadState = .failed("Couldn't load \(model.displayName): \(stoppedEngine)")
                let w = try appWindow(f.app, width: 700, height: 450)
                try await w.runUntil { has(w, "load-error") && has(w, "sandbox.off") }
                for _ in 0..<3 { w.tick() }
                let name = try nameWidth(w)
                #expect(name >= 80, "picker \(name)")
                let text = try drawn(w, "load-error")
                #expect(!text.contains("\u{2026}") && text.contains("few minutes"), "drawn: \(text)")
                for id in ["full-access-badge", "sandbox.off", "model-settings"] {
                    let width = try w.element(identifier: id).frame.size.width.value
                    #expect(width > 8, "\(id) has width")
                }
                // With room to spare the badges say it in words.
                let wide = try appWindow(f.app, width: 1200, height: 700)
                for _ in 0..<3 { wide.tick() }
                #expect(try drawn(wide, "full-access-badge") == "Full access")
            }
        }

        // MARK: - 6. The card's spoken words

        @Test func theCardSaysOpenOrClosedAsItsValue() async throws {
            try await withFixture(withModels: false) { f in
                let w = try appWindow(f.app)
                let session = try #require(f.app.current)
                session.updateCard { $0.goal = CardLine(text: "Goal", by: .user) }
                try await w.runUntil { has(w, "task-strip-toggle") }
                let closed = try w.element(identifier: "task-strip-toggle")
                #expect(closed.label == "Task  Goal" && closed.value == "Closed", "\(closed.label ?? "") / \(closed.value ?? "")")
                session.ui.cardExpanded = true
                try await w.runUntil { has(w, "task-panel") }
                let open = try w.element(identifier: "task-strip-toggle")
                #expect(open.label == "Task  Goal" && open.value == "Open", "\(open.label ?? "") / \(open.value ?? "")")
            }
        }

        // MARK: - 5 to 8. What a frame costs, and what must not change

        /// The tooltips the last frame registered. MetalUI's test window doesn't say, so this reads its hitboxes.
        private func tooltips(_ w: TestWindow) -> [String] { w.window.lastHitboxes.compactMap { $0.handlers.contextual?.help } }

        @Test func aPictureHasItsHelpAllAlong() throws {
            let host = ReviewHost()
            let picture = ImageAttachment(name: "p.png", file: "p.png", pixelWidth: 4, pixelHeight: 4, byteCount: 4,
                                          recognizedText: "words in the picture")
            host.log = ChatLog(blocks: [.user(id: "u1", text: "look", images: [picture])])
            let w = try columnWindow(host)
            let thumb = "image-thumb-\(picture.id.uuidString)"
            #expect(tooltips(w).contains("words in the picture"))
            #expect(try w.element(identifier: thumb).hint == "words in the picture", "VoiceOver hears it all along")
        }

        @Test func tenKeysDoNotWorkTheRingOut() throws {
            let host = ReviewHost()
            let window = try columnWindow(host)
            try window.typeText("a", into: window.element(identifier: "composer"))
            let before = host.ringReads
            for _ in 0..<10 { window.typeText("b"); window.tick() }
            #expect(host.ringReads == before)
            #expect(has(window, "status-context"))
        }

        @Test func aNoticeKeepsItsSize() throws {
            let host = ReviewHost()
            host.log.appendUser("q")
            host.log.failReply("Engine crashed badly")
            let window = try columnWindow(host)
            let id = try #require(host.log.blocks.last?.id)
            let box = try window.element(identifier: "block-\(id)").frame
            let header = try window.element(identifier: "block-header-\(id)").frame
            #expect(abs(box.size.height.value - header.size.height.value - 26) < 0.5, "\(box.size.height) over \(header.size.height)")
        }
    }
}
