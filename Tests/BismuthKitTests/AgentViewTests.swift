@testable import BismuthAgents
import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Stand-ins for the agents' programs, in the fixture's own `bin`: a test never finds one installed on this Mac.
@MainActor
private final class Programs {
    let bin: URL

    init(_ f: AppFixture) throws {
        bin = f.root.appendingPathComponent("agent-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let data = f.app.dataDirectory, home = f.root, path = bin.path
        f.app.makeLauncher = { AgentLauncher(dataDirectory: data, home: home, loginPath: { path }, extraFolders: []) }
        f.app.makeConversation = { _, _ in UnavailableConversation() }
    }

    func installClaude(loggedIn: Bool = true) throws { try install("claude", "echo '{\"loggedIn\":\(loggedIn)}'") }
    func installCodex(loggedIn: Bool = true) throws { try install("codex", "exit \(loggedIn ? 0 : 1)") }

    func install(_ name: String, _ body: String) throws {
        let file = bin.appendingPathComponent(name)
        try "#!/bin/sh\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }
}

private let opus = ChatAgent(kind: .claude, model: "opus", modelName: "Opus")
private let codex = ChatAgent(kind: .codex, model: "", modelName: "")
private let intro = "Chats with Claude and Codex are sent to Anthropic or OpenAI, or to another service if you set "
    + "one up in Claude Code or Codex. They go through the program you installed, on your own account. "
    + "Your other chats stay on this Mac."
private let deleteNote = "Deleting a chat here leaves the copy that Claude Code or Codex keeps in its own history."
private func notesLine(_ file: String) -> String {
    "Codex also sends your personal notes from ~/.codex/\(file). Bismuth can't turn that off."
}

/// Claude installed and signed in, the switch on.
@MainActor
private func on(_ f: AppFixture) async throws -> Programs {
    let programs = try Programs(f)
    try programs.installClaude()
    f.app.setAgentsOn(true)
    await f.app.refreshAgents()
    return programs
}

@MainActor
private func window<R: Element>(_ width: Float = 900, _ height: Float = 700,
                                _ root: @escaping @MainActor () -> R) throws -> TestWindow {
    let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(height)), content: root)
    window.tick()
    window.tick()
    return window
}

@MainActor
private func has(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

/// What a `Text` says, or what a button is called.
@MainActor
private func says(_ window: TestWindow, _ id: String) -> String? {
    let element = try? window.element(identifier: id)
    return element?.value ?? element?.label
}

@MainActor
private func picker(_ f: AppFixture) throws -> TestWindow {
    try window(440, 700) { VStack(spacing: 0) { ModelPickerView(app: f.app) } }
}

@MainActor
private func settings(_ f: AppFixture, _ width: Float = 680) throws -> TestWindow {
    try window(width, 720) { VStack(spacing: 0) { AgentsSettingsView(app: f.app) }.frame(maxWidth: .infinity, maxHeight: .infinity) }
}

@MainActor
private func copied(_ window: TestWindow) -> String? {
    window.clipboardRepresentations.first.map { String(decoding: $0.bytes, as: UTF8.self) }
}

@Suite(.serialized) @MainActor struct AgentViewTests {
    // MARK: - The picker

    @Test func pickerHeadingOnlyWithTheSwitchOn() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let programs = try Programs(f)
            try programs.installClaude()
            let w = try picker(f)
            #expect(!has(w, "online-models-heading"))
            #expect(!has(w, "agent-row-claude-opus"))

            f.app.setAgentsOn(true)
            try await w.runUntil { has(w, "online-models-heading") }
            #expect(says(w, "online-models-heading") == "Online, on your account")

            f.app.setAgentsOn(false)
            try await w.runUntil { !has(w, "online-models-heading") }
            #expect(!has(w, "agent-row-claude-opus"))
        }
    }

    @Test func noProgramNoHeadingAndNoRows() async throws {
        try await withFixture { f in
            _ = try Programs(f)
            f.app.setAgentsOn(true)
            await f.app.refreshAgents()
            let w = try picker(f)
            #expect(!has(w, "online-models-heading"))
        }
    }

    /// Opening the picker is what looks for the programs.
    @Test func openingThePickerAsksForThePrograms() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            f.app.setAgentsOn(true)
            await f.app.refreshAgents()
            try programs.installClaude(loggedIn: false)
            #expect(f.app.agentRows.isEmpty)
            f.app.pickerOpen = true
            // Signed in or not, the rows are there.
            #expect(await waitUntil { f.app.agentRows.count == 4 })
        }
    }

    @Test func rowsSayTheyLeave() async throws {
        try await withFixture(withModels: false) { f in
            _ = try await on(f)
            let w = try picker(f)
            #expect(has(w, "model-list-empty"))
            #expect(says(w, "online-models-heading") == "Online, on your account")
            for (model, name) in [("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku"), ("fable", "Fable")] {
                #expect(says(w, "agent-row-claude-\(model)") == "Claude \(name), Leaves this Mac")
                // The cloud stands for the words: they are its help, not text in the row.
                #expect(try w.element(identifier: "agent-row-claude-\(model)").hint == "Leaves this Mac")
            }
        }
    }

    @Test func codexHasOneRowUntilItsModelsAreKnown() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            try programs.installCodex()
            f.app.setAgentsOn(true)
            await f.app.refreshAgents()
            let w = try picker(f)
            #expect(says(w, "agent-row-codex-") == "Codex, Leaves this Mac")
            #expect(!has(w, "agent-row-claude-opus"))

            f.app.noteCodexModels([AgentModel(id: "a", name: "A-1"), AgentModel(id: "b", name: "B-2")])
            try await w.runUntil { has(w, "agent-row-codex-a") }
            #expect(says(w, "agent-row-codex-a") == "Codex A-1, Leaves this Mac")
            #expect(says(w, "agent-row-codex-b") == "Codex B-2, Leaves this Mac")
            #expect(!has(w, "agent-row-codex-"))
        }
    }

    /// Without local models too, a long list of rows stays in a popover of the same height, and "Add model" stays below it.
    @Test func manyModelsStayInThePopover() async throws {
        for withModels in [false, true] {
            try await withFixture(withModels: withModels) { f in
                let programs = try await on(f)
                try programs.installCodex()
                await f.app.refreshAgents()
                f.app.noteCodexModels((1...12).map { AgentModel(id: "m\($0)", name: "Model \($0)") })
                await f.app.refreshModels()
                let w = try window(440, 700) { VStack(spacing: 0) { ModelPickerView(app: f.app) } }
                #expect(try w.element(identifier: "model-picker-list").frame.size.height <= Pixels(480), "\(withModels)")
                #expect(has(w, "agent-row-codex-m12"))
            }
        }
    }

    @Test func choosingARowClosesThePicker() async throws {
        try await withFixture { f in
            _ = try await on(f)
            await f.app.refreshModels()
            let w = try window { rootView(app: f.app) }
            try w.click(w.element(identifier: "model-picker"))
            try await w.runUntil { has(w, "agent-row-claude-opus") }
            try w.click(w.element(identifier: "agent-row-claude-opus"))
            try await w.runUntil { !has(w, "model-picker-list") }
            #expect(!f.app.pickerOpen)
            #expect(f.app.current?.agent == opus)
        }
    }

    /// The tick is on the agent's row in an agent chat, not on the local model the app still has chosen.
    @Test func theTickFollowsTheChat() async throws {
        try await withFixture { f in
            _ = try await on(f)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let local = "model-row-\(try f.model(AppFixture.small).id)"
            let w = try picker(f)
            #expect(try w.images(in: w.element(identifier: local)).count == 1)
            // Each agent row holds the cloud; the ticked one the tick too.
            #expect(try w.images(in: w.element(identifier: "agent-row-claude-opus")).count == 1)
            f.app.choose(opus)
            try await w.runUntil { try w.images(in: w.element(identifier: "agent-row-claude-opus")).count == 2 }
            #expect(try w.images(in: w.element(identifier: local)).isEmpty)
            #expect(try w.images(in: w.element(identifier: "agent-row-claude-sonnet")).count == 1)
        }
    }

    // MARK: - The chat

    @Test func statusLineSaysItLeaves() async throws {
        try await withFixture { f in
            _ = try await on(f)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let w = try window(1100) { rootView(app: f.app) }
            #expect(says(w, "model-picker")?.hasPrefix(AppFixture.small) == true)
            #expect(has(w, "model-settings"))

            f.app.choose(opus)
            try await w.runUntil { says(w, "model-picker")?.hasPrefix("Claude Opus,") == true }
            #expect(has(w, "title-cloud"))
            #expect(!has(w, "status-context"))
            #expect(!has(w, "status-speed"))
            // The title bar names the chat's agent, and a local model's settings are not offered.
            let button = try w.element(identifier: "model-picker")
            #expect(button.label?.hasPrefix("Claude Opus,") == true)
            #expect(!has(w, "model-settings"))

            f.app.newChat()
            try await w.runUntil { has(w, "model-settings") }
            #expect(says(w, "model-picker")?.hasPrefix(AppFixture.small) == true)
        }
    }

    @Test func sidebarMark() async throws {
        try await withFixture { f in
            _ = try await on(f)
            var mine = ChatRecord(title: "Online", blocks: [.user(id: "u1", text: "hi")])
            mine.agent = opus
            let local = ChatRecord(title: "Here", blocks: [.user(id: "u1", text: "hi")])
            try await f.chats.save(mine)
            try await f.chats.save(local)
            await f.app.refreshChatList()
            let w = try window { rootView(app: f.app) }
            try await w.runUntil { has(w, "chat-cloud-\(mine.id.uuidString)") }
            #expect(try w.element(identifier: "chat-cloud-\(mine.id.uuidString)").label == "Leaves this Mac")
            #expect(has(w, "chat-row-\(local.id.uuidString)"))
            #expect(!has(w, "chat-cloud-\(local.id.uuidString)"))
        }
    }

    /// The row's mark is part of what makes two rows differ.
    @Test func sidebarRowRedrawsWithTheMark() {
        let local = ChatSummary(id: UUID(), title: "t", updatedAt: Date())
        var online = local
        online.agent = .claude
        #expect(ChatRow(chat: local) != ChatRow(chat: online))
    }

    @Test func noTaskCardOrFiguresInAgentChats() async throws {
        try await withFixture { f in
            _ = try await on(f)
            var record = ChatRecord(blocks: [.user(id: "u1", text: "hi")])
            record.agent = opus
            var card = TaskCard()
            card.goal = CardLine(text: "a goal", by: .user)
            record.taskCard = TaskCardState(current: card)
            try await f.chats.save(record)
            var here = ChatRecord(blocks: record.blocks)
            here.taskCard = record.taskCard
            try await f.chats.save(here)

            await f.app.open(here.id)
            let w = try window(1100) { rootView(app: f.app) }
            try await w.runUntil { has(w, "task-strip-toggle") }

            await f.app.open(record.id)
            let session = try #require(f.app.current)
            try await w.runUntil { !has(w, "task-strip-toggle") }
            session.ui.cardExpanded = true
            w.tick()
            w.tick()
            #expect(!has(w, "task-panel"))
            // Escape has no hidden card to close.
            #expect(!session.taskCardShown)
            #expect(session.status.contextPercent == nil)
            #expect(session.status.tokensPerSecond == nil)
        }
    }

    @Test func agentToolRowsAreNoFacts() async throws {
        try await withFixture { f in
            let call = ToolCall(id: "1", name: "WebSearch", arguments: ["query": .string("cats")])
            var tool = ToolBlockRecord(call: call, status: .done)
            tool.result = "found"
            var record = ChatRecord(blocks: [.user(id: "u1", text: "hi"), .tool(id: "t1", record: tool)])
            try await f.chats.save(record)
            await f.app.open(record.id)
            #expect(f.app.current?.cardFacts.count == 1)

            record = ChatRecord(blocks: record.blocks)
            record.agent = opus
            try await f.chats.save(record)
            await f.app.open(record.id)
            #expect(f.app.current?.cardFacts.isEmpty == true)
        }
    }

    @Test func aToolRowArrivingLiveIsNoFact() async throws {
        try await withFixture { f in
            _ = try await on(f)
            let script = AgentScript()
            f.app.makeConversation = { _, _ in ScriptedConversation(script) }
            f.app.choose(opus)
            let session = try #require(f.app.current)
            session.send("hi")
            #expect(await waitUntil { script.sent.count == 1 })
            script.emit(.session("s"), .toolStarted(id: "1", name: "WebSearch", input: ["query": .string("cats")]),
                        .toolFinished(id: "1", result: "found", failed: false))
            #expect(await waitUntil { session.log.blocks.contains { if case .tool(_, let record) = $0 { record.status == .done } else { false } } })
            #expect(session.cardFacts.isEmpty)
            script.emit(.finished)
            #expect(await waitUntil { !session.isGenerating })
            #expect(session.cardFacts.isEmpty)
        }
    }

    @Test func noPermissionMenuInAgentChats() async throws {
        try await withFixture { f in
            _ = try await on(f)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            f.app.current?.permissionLevel = .fullAccess
            let w = try window(1100) { rootView(app: f.app) }
            #expect(has(w, "permission-level"))
            #expect(has(w, "full-access-badge"))

            f.app.choose(opus)
            try await w.runUntil { says(w, "model-picker")?.hasPrefix("Claude Opus,") == true }
            f.app.current?.permissionLevel = .fullAccess
            w.tick()
            w.tick()
            #expect(!has(w, "permission-level"))
            #expect(!has(w, "full-access-badge"))
        }
    }

    @Test func noLocalModelLoadingInAgentChats() async throws {
        try await withFixture(script: ["tokens": ["Hi"], "loadDelayMs": 600, "failLoadPathContaining": "small"]) { f in
            _ = try await on(f)
            await f.app.refreshModels()
            f.app.choose(opus)
            let w = try window(1100) { rootView(app: f.app) }
            let small = try f.model(AppFixture.small)
            let load = Task { await f.app.select(model: small) }
            #expect(await waitUntil { f.app.loadState == .loading(AppFixture.small) })
            w.tick()
            w.tick()
            #expect(!has(w, "load-state"))
            await load.value

            f.app.loadedForClient = "cli"
            w.tick()
            w.tick()
            #expect(!has(w, "loaded-for"))

            guard case .failed = f.app.loadState else { Issue.record("the load did not fail: \(f.app.loadState)"); return }
            w.tick()
            w.tick()
            #expect(!has(w, "load-error"))

            // A local chat shows it again.
            f.app.newChat()
            try await w.runUntil { has(w, "load-error") }
        }
    }

    @Test func noLocalTickWithTheSwitchOff() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var record = ChatRecord(blocks: [.user(id: "u1", text: "hi")])
            record.agent = opus
            try await f.chats.save(record)
            await f.app.open(record.id)
            #expect(!f.app.agentsOn)
            let w = try picker(f)
            #expect(try w.images(in: w.element(identifier: "model-row-\(try f.model(AppFixture.small).id)")).isEmpty)
        }
    }

    @Test func theChosenRowIsSaidToBeSelected() async throws {
        try await withFixture { f in
            _ = try await on(f)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let local = "model-row-\(try f.model(AppFixture.small).id)"
            let w = try picker(f)
            #expect(try w.element(identifier: local).isSelected)
            #expect(try !w.element(identifier: "agent-row-claude-opus").isSelected)
            f.app.choose(opus)
            try await w.runUntil { try w.element(identifier: "agent-row-claude-opus").isSelected }
            #expect(try !w.element(identifier: local).isSelected)
            #expect(try !w.element(identifier: "agent-row-claude-sonnet").isSelected)
        }
    }

    @Test func steerIsOfferedPerAgent() async throws {
        #expect(AgentKind.claude.offersSteer)
        #expect(AgentKind.codex.offersSteer)
        try await withFixture { f in
            _ = try await on(f)
            let session = try #require(f.app.current)
            #expect(session.offersSteer)
            let item = QueuedMessage(id: "q1", text: "more", images: [], state: .queued, holder: .window)
            for (agent, offered) in [(opus, true), (codex, true), (nil, true)] as [(ChatAgent?, Bool)] {
                session.setAgent(agent)
                #expect(session.offersSteer == offered)
                let w = try window(600, 200) {
                    VStack(spacing: 0) {
                        QueuedRow(item: item, generating: true, offersSteer: session.offersSteer, host: session)
                    }
                }
                #expect(has(w, "queue-steer-q1") == offered)
                #expect(has(w, "queue-delete-q1"))
            }
        }
    }

    @Test func localModelCommandsAnswerInAnAgentChat() async throws {
        try await withFixture { f in
            _ = try await on(f)
            f.app.choose(opus)
            let session = try #require(f.app.current)
            session.ui.composer.host = session   // as the chat's column does
            for command in ["/compact", "/task", "/clear-task"] {
                session.ui.composer.error = nil
                session.ui.composer.replaceDraft(command, caret: command.count)
                session.ui.composer.send()
                #expect(session.ui.composer.error == "Not available in chats with Claude.", "\(command)")
                #expect(session.ui.composer.draft.isEmpty)
            }
            #expect(!session.ui.cardExpanded)
            #expect(session.log.blocks.isEmpty)

            session.setAgent(codex)
            #expect(session.unavailableLine == "Not available in chats with Codex.")
            session.setAgent(nil)
            #expect(session.unavailableLine == nil)
            session.ui.composer.error = nil
            session.ui.composer.replaceDraft("/task", caret: 5)
            session.ui.composer.send()
            #expect(session.ui.composer.error == nil)
            #expect(session.ui.cardExpanded)
        }
    }

    /// What a terminal sends for `/thinking`, `/goal`, `/undo-clear` and the like.
    @Test func terminalChangesAnswerInAnAgentChat() async throws {
        try await withServer { f, _, path in
            _ = try await on(f)
            let client = try TestClient(path: path)
            _ = await client.hello()
            _ = await client.request(.attach(lastBlocks: 20))
            f.app.choose(opus)
            let session = try #require(f.app.current)
            _ = await client.request(.attach(lastBlocks: 20))
            let thinking = session.thinking
            let line = RemoteReply.line("Not available in chats with Claude.")
            #expect(await client.request(.thinking(!thinking)) == line)
            #expect(session.thinking == thinking)
            #expect(await client.request(.editCard(.goal("X"))) == line)
            #expect(session.cardState.current.isEmpty)
            #expect(await client.request(.clearTask) == line)
            #expect(await client.request(.undoClearTask) == line)
        }
    }

    // MARK: - Settings


    @Test func settingsTabComesAfterMCPServers() async throws {
        try await withFixture(withModels: false) { f in
            let w = try window(680, 720) { settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {})) }
            let mcp = try w.element(identifier: "settings.tab.mcp")
            let tab = try w.element(identifier: "settings.tab.agents")
            let serve = try w.element(identifier: "settings.tab.serve")
            #expect(tab.label == "Claude and Codex")
            #expect(mcp.frame.minX < tab.frame.minX && tab.frame.minX < serve.frame.minX)
            f.app.requestedSettingsTab = .agents
            try await w.runUntil { has(w, "settings.agents") }
        }
    }

    @Test func comingBackToSettingsLooksAgain() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            f.app.setAgentsOn(true)
            let w = try settings(f)
            try await w.runUntil { says(w, "settings.agents.claude.status") == "Not installed" }
            w.setControlActiveState(.inactive)
            w.tick()
            try programs.installClaude()
            w.setControlActiveState(.key)
            try await w.runUntil { says(w, "settings.agents.claude.status") == "Ready" }
        }
    }

    @Test func aKnownStateStaysWhileItIsCheckedAgain() async throws {
        try await withFixture { f in
            let programs = try await on(f)
            let w = try settings(f)
            try await w.runUntil { says(w, "settings.agents.claude.status") == "Ready" }
            // The page asks as it opens; a check that still runs would be joined and miss the change.
            await f.app.refreshAgents()
            try programs.install("claude", "/bin/sleep 1\necho '{\"loggedIn\":false}'")
            let check = Task { await f.app.refreshAgents() }
            for _ in 0..<5 {
                try await Task.sleep(for: .milliseconds(50))
                w.tick()
                #expect(says(w, "settings.agents.claude.status") == "Ready")
            }
            await check.value
            try await w.runUntil { says(w, "settings.agents.claude.status") == "Not signed in" }
        }
    }

    @Test func copiedGoesBackToCopy() async throws {
        try await withFixture { f in
            _ = try Programs(f)
            f.app.setAgentsOn(true)
            let w = try settings(f)
            try await w.runUntil { has(w, "settings.agents.claude.copy") }
            try w.click(w.element(identifier: "settings.agents.claude.copy"))
            try await w.runUntil { says(w, "settings.agents.claude.copy") == "Copied" }
            #expect(await waitUntil { w.tick(); return says(w, "settings.agents.claude.copy") == "Copy this command" })
        }
    }

    /// With the longest strip (a build with an updater), no tab is cut off in the window as it opens.
    @Test func everyTabFitsTheSettingsWindow() async throws {
        try await withFixture(withModels: false) { f in
            f.app.updates = UpdateModel()
            let size = SettingsWindowController.windowSize
            let w = try window(size.width.value, size.height.value) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            for tab in ["models", "agents", "appearance", "updates"] {
                let element = try w.element(identifier: "settings.tab.\(tab)")
                #expect(element.visibleFrame.size.width == element.frame.size.width, "\(tab)")
                #expect(element.frame.maxX <= size.width, "\(tab)")
            }
        }
    }

    @Test func settingsStates() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            let w = try settings(f)
            #expect(try w.element(identifier: "settings.agents.enabled").hint == intro + " " + deleteNote)
            // Off at first: no rows, nothing to look for, and the second switch waits for the first.
            #expect(try w.element(identifier: "settings.agents.enabled").value == "0")
            #expect(try !w.element(identifier: "settings.agents.webSearch").isEnabled)
            #expect(!has(w, "settings.agents.claude.status"))

            try w.click(w.element(identifier: "settings.agents.enabled"))
            try await w.runUntil { says(w, "settings.agents.claude.status") == "Not installed" }
            #expect(f.app.agentsOn)
            #expect(try w.element(identifier: "settings.agents.webSearch").isEnabled)
            #expect(says(w, "settings.agents.claude.command") == "brew install --cask claude-code")
            #expect(says(w, "settings.agents.codex.status") == "Not installed")
            try w.click(w.element(identifier: "settings.agents.claude.copy"))
            #expect(copied(w) == "brew install --cask claude-code")
            try await w.runUntil { says(w, "settings.agents.claude.copy") == "Copied" }

            try programs.installClaude(loggedIn: false)
            await f.app.refreshAgents()
            try await w.runUntil { says(w, "settings.agents.claude.status") == "Not signed in" }
            #expect(says(w, "settings.agents.claude.command") == "claude auth login")
            #expect(says(w, "settings.agents.claude.copy") == "Copy this command")
            try w.click(w.element(identifier: "settings.agents.claude.copy"))
            #expect(copied(w) == "claude auth login")

            try programs.installClaude()
            await f.app.refreshAgents()
            try await w.runUntil { says(w, "settings.agents.claude.status") == "Ready" }
            #expect(!has(w, "settings.agents.claude.command"))
            #expect(!has(w, "settings.agents.claude.copy"))

            try w.click(w.element(identifier: "settings.agents.webSearch"))
            #expect(!f.app.agentWebSearch)
        }
    }

    @Test func codexRowAndSignIn() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            f.app.setAgentsOn(true)
            let w = try settings(f)
            try await w.runUntil { says(w, "settings.agents.codex.status") == "Not installed" }
            #expect(says(w, "settings.agents.codex.command") == "brew install --cask codex")
            try w.click(w.element(identifier: "settings.agents.codex.copy"))
            #expect(copied(w) == "brew install --cask codex")

            try programs.installCodex(loggedIn: false)
            await f.app.refreshAgents()
            try await w.runUntil { says(w, "settings.agents.codex.status") == "Not signed in" }
            #expect(says(w, "settings.agents.codex.command") == "codex login")
            try w.click(w.element(identifier: "settings.agents.codex.copy"))
            #expect(copied(w) == "codex login")

            try programs.installCodex()
            await f.app.refreshAgents()
            try await w.runUntil { says(w, "settings.agents.codex.status") == "Ready" }
            #expect(!has(w, "settings.agents.codex.command"))
            #expect(!has(w, "settings.agents.codex.notes"))
        }
    }

    /// The fixture's folder is the home here, so the real `~/.codex` is never looked at.
    @Test func personalNotesAreMentioned() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            let folder = f.root.appendingPathComponent(".codex", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let plain = folder.appendingPathComponent("AGENTS.md")
            let override = folder.appendingPathComponent("AGENTS.override.md")
            func write(_ file: URL) throws { try "notes".write(to: file, atomically: true, encoding: .utf8) }
            try write(plain)
            // It can't be read: only that it is there counts.
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: plain.path)

            // Not looked for with the switch off.
            await f.app.refreshAgents()
            let w = try settings(f)
            #expect(f.app.codexNotesFile == nil)

            // Codex isn't installed, so nothing is sent.
            f.app.setAgentsOn(true)
            await f.app.refreshAgents()
            try await w.runUntil { says(w, "settings.agents.codex.status") == "Not installed" }
            #expect(!has(w, "settings.agents.codex.notes"))

            try programs.installCodex(loggedIn: false)
            await f.app.refreshAgents()
            try await w.runUntil { has(w, "settings.agents.codex.notes") }
            #expect(says(w, "settings.agents.codex.notes") == notesLine("AGENTS.md"))
            // Not signed in: the row says it, and there is no Details mark yet.
            #expect(!has(w, "settings.agents.codex.details"))
            try programs.installCodex()
            try programs.installClaude()
            await f.app.refreshAgents()
            try await w.runUntil { has(w, "settings.agents.codex.details") && has(w, "settings.agents.claude.details") }
            #expect(try w.element(identifier: "settings.agents.codex.details").hint == notesLine("AGENTS.md") + " " + deleteNote)
            #expect(!has(w, "settings.agents.claude.notes"))
            #expect(try w.element(identifier: "settings.agents.claude.details").hint == deleteNote)

            // Codex sends the override instead.
            try write(override)
            await f.app.refreshAgents()
            try await w.runUntil { says(w, "settings.agents.codex.notes") == notesLine("AGENTS.override.md") }

            // Looked at with the status check, not while drawing.
            try FileManager.default.removeItem(at: plain)
            try FileManager.default.removeItem(at: override)
            w.tick()
            w.tick()
            #expect(has(w, "settings.agents.codex.notes"))
            await f.app.refreshAgents()
            try await w.runUntil { !has(w, "settings.agents.codex.notes") }

            try write(override)
            await f.app.refreshAgents()
            #expect(f.app.codexNotesFile == "AGENTS.override.md")
            f.app.setAgentsOn(false)
            #expect(f.app.codexNotesFile == nil)
        }
    }

    /// Codex may finish a search without ever saying what it looked for.
    @Test func aSearchWithoutAQueryStillReads() {
        for name in ["web_search", "WebSearch"] {
            let call = ToolCall(id: "1", name: name, arguments: ["query": .string("")])
            #expect(ToolBlockView.summary(call) == "Searched the web")
        }
    }

    /// Opening the page looks the programs up.
    @Test func openingSettingsAsksForThePrograms() async throws {
        try await withFixture { f in
            let programs = try Programs(f)
            f.app.setAgentsOn(true)
            await f.app.refreshAgents()
            try programs.installClaude()
            let w = try settings(f)
            try await w.runUntil { says(w, "settings.agents.claude.status") == "Ready" }
        }
    }
}
