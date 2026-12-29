import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

/// A private host: the commands record what they were asked, nothing is sent anywhere.
@MainActor @Observable
final class CommandStubHost: ChatHost, SlashCommandHost {
    var log = ChatLog()
    var isGenerating = false
    var isCompacting = false
    var compactionProgress: Double?
    let ui = ChatUIState()
    var cardState = TaskCardState()
    var sent: [String] = []
    var stops = 0
    var compacts: [String?] = []
    var tasksOpened = 0
    var clears = 0
    var newChats = 0
    var switches: [String?] = []

    func send(_ text: String) { sent.append(text) }
    func stop() { stops += 1 }
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
    func compact(hint: String?) -> String? { compacts.append(hint); return "Nothing to compact yet." }
    func openTask() { tasksOpened += 1 }
    func clearTask() { clears += 1 }
    func newChat() { newChats += 1 }
    func switchModel(matching name: String?) -> String? { switches.append(name); return nil }
}

@MainActor
@Suite struct SlashCommandTests {
    private let registry = SlashCommandRegistry.standard

    private func window(_ host: CommandStubHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    private func present(_ window: TestWindow, id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    // MARK: Parser

    @Test func pathIsMessage() {
        let path = "/Users/max/notes.txt what is this?"
        #expect(SlashParse.parse(path, registry: registry) == .message(path))
    }

    @Test func doubleSlashSendsLiteral() {
        #expect(SlashParse.parse("//compact now", registry: registry) == .message("/compact now"))
    }

    @Test func exactFirstWordOnly() {
        #expect(SlashParse.parse("/compacting", registry: registry) == .message("/compacting"))
        #expect(SlashParse.parse("/COMPACT", registry: registry) == .message("/COMPACT"))
    }

    @Test func commandWithArgument() {
        #expect(SlashParse.parse("/compact   focus on tests", registry: registry)
            == .command(name: "compact", argument: "focus on tests"))
    }

    @Test func commandWithoutArgument() {
        #expect(SlashParse.parse("/new", registry: registry) == .command(name: "new", argument: nil))
        #expect(SlashParse.parse("/clear-task  ", registry: registry) == .command(name: "clear-task", argument: nil))
    }

    @Test func argumentTheCommandCannotTakeSendsAsMessage() {
        for draft in ["/new hello there", "/clear-task now", "/task is where", "/compact\nfocus on tests\nand more",
                      "/model a\nb"] {
            #expect(SlashParse.parse(draft, registry: registry) == .message(draft))
        }
        #expect(SlashParse.parse("/compact focus on tests", registry: registry)
            == .command(name: "compact", argument: "focus on tests"))
    }

    @Test func rejectedCommandReachesTheModel() {
        let host = CommandStubHost()
        let composer = host.ui.composer
        composer.host = host
        composer.replaceDraft("/new hello there", caret: 0)
        composer.send()
        #expect(host.sent == ["/new hello there"])
        #expect(host.newChats == 0)
    }

    @Test func escThenRetypeReopensList() {
        let host = CommandStubHost()
        let composer = host.ui.composer
        composer.host = host
        composer.replaceDraft("/", caret: 1)
        #expect(composer.slashListShown)
        _ = composer.handleKey(.escape, modifiers: [])
        #expect(!composer.slashListShown)
        composer.replaceDraft("", caret: 0)
        composer.replaceDraft("/", caret: 1)
        #expect(composer.slashListShown)
    }

    @Test func standardOrder() {
        #expect(registry.commands.map(\.name) == ["compact", "new", "model", "task", "clear-task"])
        #expect(registry.command(named: "compact")?.help == "Compact the chat now")
        #expect(registry.command(named: "model")?.takesArgument == true)
        #expect(registry.command(named: "new")?.takesArgument == false)
    }

    @Test func registryAcceptsNewCommand() {
        let extra = SlashCommand(name: "skill", help: "Run a skill", takesArgument: true) { argument, _ in "ran \(argument ?? "-")" }
        let custom = SlashCommandRegistry(registry.commands + [extra])
        #expect(SlashParse.parse("/skill go", registry: custom) == .command(name: "skill", argument: "go"))
        #expect(custom.matches(prefix: "s").map(\.name) == ["skill"])
        #expect(registry.command(named: "skill") == nil)
    }

    // MARK: The list

    @Test func slashOpensList() async throws {
        let host = CommandStubHost()
        let window = try window(host)
        try window.typeText("/", into: window.element(identifier: "composer"))
        try await window.runUntil { present(window, id: "slash-list") }
        for name in ["compact", "new", "model", "task", "clear-task"] { _ = try window.element(identifier: "slash-row-\(name)") }
    }

    @Test func filtersAsYouType() async throws {
        let host = CommandStubHost()
        let window = try window(host)
        try window.typeText("/c", into: window.element(identifier: "composer"))
        try await window.runUntil { present(window, id: "slash-row-compact") }
        _ = try window.element(identifier: "slash-row-clear-task")
        #expect(!present(window, id: "slash-row-new"))
        #expect(host.ui.composer.slashMatches.map(\.name) == ["compact", "clear-task"])
    }

    @Test func arrowsMoveSelection() async throws {
        let host = CommandStubHost()
        let window = try window(host)
        try window.typeText("/", into: window.element(identifier: "composer"))
        try await window.runUntil { present(window, id: "slash-list") }
        #expect(host.ui.composer.slashSelection == 0)
        window.typeKey(.downArrow)
        window.typeKey(.downArrow)
        try await window.runUntil { host.ui.composer.slashSelection == 2 }
        window.typeKey(.upArrow)
        try await window.runUntil { host.ui.composer.slashSelection == 1 }
        window.typeKey(.upArrow)
        window.typeKey(.upArrow)
        try await window.runUntil { host.ui.composer.slashSelection == 0 }
    }

    @Test func tabCompletes() async throws {
        let host = CommandStubHost()
        let window = try window(host)
        try window.typeText("/mo", into: window.element(identifier: "composer"))
        try await window.runUntil { present(window, id: "slash-row-model") }
        window.typeKey(.tab)
        try await window.runUntil { host.ui.composer.draft == "/model " }
        #expect(host.switches.isEmpty)
        #expect(!present(window, id: "slash-list"))
    }

    @Test func returnRunsSelected() async throws {
        let host = CommandStubHost()
        let window = try window(host)
        try window.typeText("/", into: window.element(identifier: "composer"))
        try await window.runUntil { present(window, id: "slash-list") }
        window.typeKey(.downArrow)
        try await window.runUntil { host.ui.composer.slashSelection == 1 }
        window.typeKey(.return)
        try await window.runUntil { host.newChats == 1 }
        #expect(host.ui.composer.draft.isEmpty)
        #expect(host.sent.isEmpty)
        #expect(!present(window, id: "slash-list"))
    }

    @Test func escClosesWithoutStopping() async throws {
        let host = CommandStubHost()
        host.isGenerating = true
        let window = try window(host)
        try window.typeText("/", into: window.element(identifier: "composer"))
        try await window.runUntil { present(window, id: "slash-list") }
        window.typeKey(.escape)
        try await window.runUntil { !present(window, id: "slash-list") }
        #expect(host.stops == 0)
        #expect(host.ui.composer.draft == "/")
        window.typeKey(.escape)
        try await window.runUntil { host.stops == 1 }
    }

    @Test func escClosesTheListBeforeTheTaskCard() async throws {
        let host = CommandStubHost()
        host.cardState.record(TaskCard(goal: CardLine(text: "G", by: .model)), after: nil)
        host.ui.cardExpanded = true
        let window = try window(host)
        try window.typeText("/", into: window.element(identifier: "composer"))
        try await window.runUntil { present(window, id: "slash-list") }
        window.typeKey(.escape)
        try await window.runUntil { !present(window, id: "slash-list") }
        #expect(host.ui.cardExpanded)
        window.typeKey(.escape)
        try await window.runUntil { !host.ui.cardExpanded }
    }

    @Test func spaceClosesList() async throws {
        let host = CommandStubHost()
        let window = try window(host)
        try window.typeText("/model", into: window.element(identifier: "composer"))
        try await window.runUntil { present(window, id: "slash-list") }
        window.typeText(" ")
        try await window.runUntil { !present(window, id: "slash-list") }
    }

    // MARK: Commands

    @Test func commandsRunFromTheComposer() async throws {
        let host = CommandStubHost()
        let composer = host.ui.composer
        composer.host = host
        composer.replaceDraft("/compact   focus on tests", caret: 0)
        composer.send()
        #expect(host.compacts == ["focus on tests"])
        #expect(host.sent.isEmpty)
        #expect(composer.draft.isEmpty)
        #expect(composer.error == "Nothing to compact yet.")
        composer.replaceDraft("/task", caret: 0)
        composer.send()
        composer.replaceDraft("/clear-task", caret: 0)
        composer.send()
        #expect(host.tasksOpened == 1 && host.clears == 1)
    }

    @Test func messagesStillSend() async throws {
        let host = CommandStubHost()
        let composer = host.ui.composer
        composer.host = host
        composer.replaceDraft("/Users/max/notes.txt what is this?", caret: 0)
        composer.send()
        composer.replaceDraft("//compact now", caret: 0)
        composer.send()
        #expect(host.sent == ["/Users/max/notes.txt what is this?", "/compact now"])
    }

    @Test func commandsRunWhileGenerating() async throws {
        let host = CommandStubHost()
        host.isGenerating = true
        let composer = host.ui.composer
        composer.host = host
        composer.replaceDraft("/compact", caret: 0)
        composer.send()
        #expect(host.compacts == [nil])
    }

    @Test func compactingLabelShown() async throws {
        let host = CommandStubHost()
        let window = try window(host)
        #expect(!present(window, id: "compacting"))
        host.isCompacting = true
        host.compactionProgress = 0.4
        try await window.runUntil { present(window, id: "compacting") }
        _ = try window.element(identifier: "compacting-bar")
        #expect(try window.element(label: "Compacting") != nil)
        host.isCompacting = false
        try await window.runUntil { !present(window, id: "compacting") }
    }

    // MARK: Against the app

    private func fixture(script: [String: Any] = ["tokens": ["Hi"], "delayMs": 1]) async throws -> AppFixture {
        let f = try AppFixture(script: script)
        await f.app.refreshModels()
        return f
    }

    @Test func newCommandOpensNewChat() async throws {
        let f = try await fixture()
        do {
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.log.appendUser("hello")
            let before = session.id
            session.ui.composer.host = session
            session.ui.composer.replaceDraft("/new", caret: 0)
            session.ui.composer.send()
            #expect(f.app.current?.id != before)
            #expect(f.app.current?.log.blocks.isEmpty == true)
        } catch { await f.tearDown(); throw error }
        await f.tearDown()
    }

    @Test func modelCommandSwitchesBestMatch() async throws {
        let f = try await fixture()
        do {
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            #expect(session.switchModel(matching: "med") == nil)
            let medium = try f.model(AppFixture.medium)
            #expect(f.app.bestModelMatch("MEDIUM-model")?.id == medium.id)
            #expect(await waitUntil { f.app.limitPrompt?.model.id == medium.id })
        } catch { await f.tearDown(); throw error }
        await f.tearDown()
    }

    @Test func modelMatchFallsBackToTheFileName() async throws {
        let f = try await fixture()
        defer { Task { await f.tearDown() } }
        // The metadata name shares a word with the file name (so it is shown) but the words asked for are only in the file name.
        try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("zephyr-large-4B-Q4_K_M.gguf"), name: "Zephyr Weird")
        await f.app.refreshModels()
        let found = try #require(f.app.bestModelMatch("large 4b"))
        #expect(found.displayName == "Zephyr Weird")
        // Models named by the file stem (odd metadata name) match by it too.
        try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("NVIDIA-Nemotron-3-Nano-4B-Q4_K_M.gguf"), name: "Lmstudio Community_Nn")
        await f.app.refreshModels()
        let nemotron = try #require(f.app.bestModelMatch("Nemotron"))
        #expect(nemotron.displayName == "NVIDIA-Nemotron-3-Nano-4B")
    }

    @Test func modelFileFallbackSkipsOllamaBlobs() {
        let blob = URL(fileURLWithPath: "/x/blobs/sha256-0e4b8a1c9d")
        let ollama = ModelEntry(id: "ollama:thing:latest", displayName: "thing:latest", source: .ollama, fileURL: blob)
        #expect(!AppModel.fileNameMatches(ollama, words: ["e4b"]))
        let folder = ModelEntry(id: "folder:/x/e4b-model.gguf", displayName: "Other", source: .folder,
                                fileURL: URL(fileURLWithPath: "/x/e4b-model-Q4_K_M.gguf"))
        #expect(AppModel.fileNameMatches(folder, words: ["e4b"]))
    }

    @Test func modelMatchSkipsDisabledAndPrefersExactThenPrefix() async throws {
        let f = try await fixture()
        defer { Task { await f.tearDown() } }
        // Huge is too big for the budget, so it is never the answer even when it is the only prefix hit.
        #expect(f.app.bestModelMatch("huge") == nil)
        #expect(f.app.bestModelMatch("small model")?.displayName == AppFixture.small)
        #expect(f.app.bestModelMatch("model small")?.displayName == AppFixture.small)
        #expect(f.app.bestModelMatch("   ") == nil)
    }

    @Test func modelCommandWithoutNameOpensPicker() async throws {
        let f = try await fixture()
        do {
            let session = try #require(f.app.current)
            #expect(f.app.pickerOpen == false)
            #expect(session.switchModel(matching: nil) == nil)
            #expect(f.app.pickerOpen)
        } catch { await f.tearDown(); throw error }
        await f.tearDown()
    }

    @Test func modelNoMatchShowsLine() async throws {
        let f = try await fixture()
        do {
            let session = try #require(f.app.current)
            session.ui.composer.host = session
            session.ui.composer.replaceDraft("/model zzz", caret: 0)
            session.ui.composer.send()
            #expect(session.ui.composer.error == "No model matches \u{201C}zzz\u{201D}.")
            #expect(session.ui.composer.draft.isEmpty)
        } catch { await f.tearDown(); throw error }
        await f.tearDown()
    }

    @Test func taskCommandExpandsCard() async throws {
        let f = try await fixture()
        do {
            let session = try #require(f.app.current)
            session.ui.composer.host = session
            #expect(!session.ui.cardExpanded)
            session.ui.composer.replaceDraft("/task", caret: 0)
            session.ui.composer.send()
            #expect(session.ui.cardExpanded)
        } catch { await f.tearDown(); throw error }
        await f.tearDown()
    }

    @Test func clearTaskCommandEmptiesCard() async throws {
        let f = try await fixture()
        do {
            let session = try #require(f.app.current)
            session.updateCard { $0.goal = CardLine(text: "ship it", by: .user) }
            #expect(!session.cardState.current.isEmpty)
            session.ui.composer.host = session
            session.ui.composer.replaceDraft("/clear-task", caret: 0)
            session.ui.composer.send()
            #expect(session.cardState.current.isEmpty)
        } catch { await f.tearDown(); throw error }
        await f.tearDown()
    }

    @Test func compactCommandShortChat() async throws {
        let f = try await fixture()
        do {
            let session = try #require(f.app.current)
            session.ui.composer.host = session
            session.ui.composer.replaceDraft("/compact", caret: 0)
            session.ui.composer.send()
            #expect(session.ui.composer.error == "Nothing to compact yet.")
        } catch { await f.tearDown(); throw error }
        await f.tearDown()
    }

    @Test func commandsNeverSentToModel() async throws {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-slash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = folder.appendingPathComponent("params.jsonl")
        let f = try await fixture(script: ["tokens": ["Hi"], "delayMs": 1, "recordParamsTo": record.path])
        do {
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.ui.composer.host = session
            for line in ["/compact", "/task", "/clear-task", "/model", "/model zzz"] {
                session.ui.composer.replaceDraft(line, caret: 0)
                session.ui.composer.send()
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(!session.isGenerating)
            #expect(session.log.blocks.isEmpty)
            let text = (try? String(contentsOf: record, encoding: .utf8)) ?? ""
            #expect(text.isEmpty, "no generate request for any command")
        } catch { await f.tearDown(); throw error }
        await f.tearDown()
    }
}
