import BismuthCore
import Foundation
import Testing
@testable import BismuthTerminal

private func chat(_ id: UUID, _ title: String, state: RemoteChatState = .idle, current: Bool = false) -> RemoteChat {
    RemoteChat(id: id, title: title, updatedAt: Date(), state: state, isCurrent: current)
}

private let runningPair = [chat(chatA, "Chat one", state: .runningStep(step: 3, limit: 0), current: true),
                           chat(chatB, "Second chat")]
private let idlePair = [chat(chatA, "Chat one", current: true), chat(chatB, "Second chat")]

private func models() -> RemoteModels {
    RemoteModels(rows: [RemoteModelRow(id: "m-one", name: "Model One", isLoaded: true),
                        RemoteModelRow(id: "m-two", name: "Model Two", badge: "fits", isLoaded: false),
                        RemoteModelRow(id: "m-big", name: "Model Big", disabledReason: "needs 90 GB", isLoaded: false)])
}

private func serverWithModels(chats: [RemoteChat] = idlePair) -> FakeConnection {
    server(snapshot(), chats: chats) { request in
        if case .models = request { return [.reply(.models(models()))] }
        return nil
    }
}

@MainActor
@Suite struct CommandTests {
    // MARK: - Parsing and help

    @Test func shellArgumentsTakeDeleteAndYes() {
        func parse(_ args: String...) -> Arguments.Invocation? { try? Arguments.parseInvocation(args).get() }
        #expect(parse("delete", "2") == .init(command: .delete("2"), assumeYes: false))
        #expect(parse("delete", "--yes", "2") == .init(command: .delete("2"), assumeYes: true))
        #expect(parse("open", "2", "--yes") == .init(command: .open("2"), assumeYes: true))
        #expect(parse("new", "--yes", "hi", "there") == .init(command: .new("hi there"), assumeYes: true))
        #expect(parse("new", "say", "--yes") == .init(command: .new("say --yes"), assumeYes: false))
        #expect(parse("delete") == nil)
        #expect(parse("--yes") == nil)
        #expect(parse("quit", "--yes") == nil)
    }

    @Test func newSlashCommandsParse() {
        #expect(LocalCommands.parse("/delete") == .delete(nil))
        #expect(LocalCommands.parse("/delete 3") == .delete("3"))
        #expect(LocalCommands.parse("/goal ship it") == .goal("ship it"))
        #expect(LocalCommands.parse("/goal") == .usage("Use /goal <text>."))
        #expect(LocalCommands.parse("/now writing") == .now("writing"))
        #expect(LocalCommands.parse("/next tests") == .next("tests"))
        #expect(LocalCommands.parse("/plan a; b ;; c") == .plan(["a", "b", "c"]))
        if case .usage? = LocalCommands.parse("/plan ;") {} else { Issue.record("an empty plan is a usage line") }
        #expect(LocalCommands.parse("/undo-clear") == .undoClear)
        #expect(LocalCommands.parse("/model") == .model(nil))
        #expect(LocalCommands.parse("/model 2") == .model(2))
        #expect(LocalCommands.parse("/model nemotron") == nil)  // a name goes to the server
        #expect(LocalCommands.parse("/clear-task") == nil)
    }

    @Test func parsesContinue() {
        #expect(LocalCommands.parse("/continue") == .continueReply)
        #expect(LocalCommands.parse("/continued") == nil)
    }

    @Test func helpListsContinue() {
        let text = LocalCommands.helpLines(server: []).joined(separator: "\n")
        #expect(text.contains("/continue"))
        #expect(text.contains("resume a reply paused for repeating itself"))
    }

    @Test func helpIsGeneratedFromTheCatalogAndCoversEveryCommand() {
        for entry in LocalCommands.catalog {
            for name in entry.names {
                let sample = name + (entry.argument.isEmpty ? "" : " 1")
                #expect(LocalCommands.parse(sample) != nil, "\(name) is in /help but does not parse")
            }
        }
        let lines = LocalCommands.helpLines(server: [RemoteCommandInfo(name: "compact", help: "Compact", takesArgument: true),
                                                     RemoteCommandInfo(name: "model", help: "Switch", takesArgument: true)])
        let text = lines.joined(separator: "\n")
        for name in ["/delete", "/goal", "/plan", "/now", "/next", "/undo-clear", "/model", "/open", "/new", "/compact"] {
            #expect(text.contains(name), "\(name) missing from /help")
        }
        #expect(lines.filter { $0.contains("/model") }.count == 1)
    }

    // MARK: - In the session

    @Test func deleteAsksAndOnlyYDeletes() async {
        let h = Harness(server(snapshot(), chats: idlePair))
        await h.waitForOutput("> ")
        h.input.type("/delete 2")
        await h.waitForOutput("Delete chat 2, \"Second chat\"? This can't be undone. [y/N]")
        h.input.type("n")
        h.input.type("hello")
        await h.waitForSent("send hello") { $0 == .send(text: "hello", imagePaths: []) }
        #expect(!h.connection.sent.contains(.delete(chatID: chatB)))
        h.input.type("/delete Second")
        await h.waitForOutput("[y/N]")
        h.input.type("y")
        await h.waitForSent("delete") { $0 == .delete(chatID: chatB) }
        await h.waitForOutput("Deleted chat 2.")
        _ = await h.finish()
    }

    @Test func deleteWithoutANumberDeletesTheOpenChatAndReattaches() async {
        let h = Harness(server(snapshot(), chats: idlePair))
        await h.waitForOutput("> ")
        h.input.type("/delete")
        await h.waitForOutput("Delete chat 1, \"Chat one\"?")
        h.input.type("y")
        await h.waitForSent("delete") { $0 == .delete(chatID: chatA) }
        await h.waitFor("second attach") { h.connection.sent.filter { $0 == .attach(lastBlocks: 20) }.count == 2 }
        _ = await h.finish()
    }

    @Test func deleteOfAnUnknownChatSaysSo() async {
        let h = Harness(server(snapshot(), chats: idlePair))
        await h.waitForOutput("> ")
        h.input.type("/delete 9")
        await h.waitForOutput("No chat is numbered or titled \"9\".")
        #expect(!h.connection.sent.contains { if case .delete = $0 { true } else { false } })
        _ = await h.finish()
    }

    @Test func cardEditsSendEditCardAsTheUser() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.input.type("/goal Ship the CLI")
        await h.waitForSent("goal") { $0 == .editCard(.goal("Ship the CLI")) }
        h.input.type("/now fixing tests")
        await h.waitForSent("now") { $0 == .editCard(.now("fixing tests")) }
        h.input.type("/next docs")
        await h.waitForSent("next") { $0 == .editCard(.next("docs")) }
        h.input.type("/plan write; test; ship")
        await h.waitForSent("plan") { $0 == .editCard(.plan(["write", "test", "ship"])) }
        await h.waitForOutput("Plan set to 3 steps.")
        h.input.type("/plan only")
        await h.waitForOutput("Plan set to 1 step.")
        #expect(h.output.text.contains("Goal set."))
        _ = await h.finish()
    }

    @Test func undoClearSendsUndoClearTask() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.input.type("/undo-clear")
        await h.waitForSent("undo") { $0 == .undoClearTask }
        await h.waitForOutput("Task card restored.")
        _ = await h.finish()
    }

    @Test func undoClearShowsTheServersLineWhenThereIsNothing() async {
        let h = Harness(server(snapshot()) { request in
            request == .undoClearTask ? [.reply(.line("Nothing to undo."))] : nil
        })
        await h.waitForOutput("> ")
        h.input.type("/undo-clear")
        await h.waitForOutput("Nothing to undo.")
        _ = await h.finish()
    }

    @Test func modelNumberPicksFromTheListLastPrinted() async {
        let h = Harness(serverWithModels())
        await h.waitForOutput("> ")
        h.input.type("/model 2")
        await h.waitForOutput("Type /model to see the numbered list first.")
        #expect(!h.connection.sent.contains { if case .model = $0 { true } else { false } })
        h.input.type("/model")
        await h.waitForOutput("Model Two")
        h.input.type("/model 2")
        await h.waitForSent("model") { $0 == .model("m-two") }
        await h.waitForOutput("Switching to Model Two.")
        h.input.type("/model 7")
        await h.waitForOutput("There is no model 7; /model lists 3.")
        h.input.type("/model 3")
        await h.waitForOutput("Model Big can't be chosen: needs 90 GB")
        #expect(!h.connection.sent.contains(.model("m-big")))
        _ = await h.finish()
    }

    @Test func modelNameStillGoesToTheServer() async {
        let h = Harness(serverWithModels())
        await h.waitForOutput("> ")
        h.input.type("/model nemotron")
        await h.waitForSent("send") { $0 == .send(text: "/model nemotron", imagePaths: []) }
        _ = await h.finish()
    }

    // MARK: - From the shell (I2 and delete)

    private func sentOpenOrNew(_ h: Harness) -> Bool {
        h.connection.sent.contains { request in
            switch request {
            case .open, .newChat, .delete: true
            default: false
            }
        }
    }

    @Test func shellOpenRefusesWithoutATerminalWhenRunning() async {
        let h = Harness(server(snapshot(), chats: runningPair), command: .open("2"), interactive: false)
        #expect(await h.task.value == 1)
        #expect(h.output.errors.contains("Chat 1 is still running; switching stops it. Run it again with --yes to switch anyway."))
        #expect(!sentOpenOrNew(h))
    }

    @Test func shellNewRefusesWithoutATerminalWhenRunning() async {
        let h = Harness(server(snapshot(), chats: runningPair), command: .new("hello"), interactive: false)
        #expect(await h.task.value == 1)
        #expect(h.output.errors.contains("--yes"))
        #expect(!sentOpenOrNew(h))
    }

    @Test func shellOpenWithYesGoesAhead() async {
        let h = Harness(server(snapshot(), chats: runningPair), command: .open("2"), interactive: false, assumeYes: true)
        await h.waitForSent("open") { $0 == .open(chatID: chatB) }
        _ = await h.finish()
    }

    @Test func shellOpenAsksWithATerminal() async {
        let h = Harness(server(snapshot(), chats: runningPair), command: .open("2"))
        await h.waitForOutput("Chat 1 is still running; switching stops it. Switch? [y/N]")
        #expect(!sentOpenOrNew(h))
        h.input.type("y")
        await h.waitForSent("open") { $0 == .open(chatID: chatB) }
        _ = await h.finish()
    }

    @Test func shellNewAnsweringNoLeavesTheChatAlone() async {
        let h = Harness(server(snapshot(), chats: runningPair), command: .new(nil))
        await h.waitForOutput("Switch? [y/N]")
        h.input.type("n")
        #expect(await h.task.value == 1)
        #expect(!sentOpenOrNew(h))
    }

    @Test func shellOpenOfTheRunningChatItselfNeverAsks() async {
        let h = Harness(server(snapshot(), chats: runningPair), command: .open("1"), interactive: false)
        await h.waitForSent("open") { $0 == .open(chatID: chatA) }
        #expect(!h.output.errors.contains("--yes"))
        _ = await h.finish()
    }

    @Test func shellOpenAndNewDoNotAskWhenIdle() async {
        let h = Harness(server(snapshot(), chats: idlePair), command: .open("2"), interactive: false)
        await h.waitForSent("open") { $0 == .open(chatID: chatB) }
        _ = await h.finish()
        let n = Harness(server(snapshot(), chats: idlePair), command: .new(nil), interactive: false)
        await n.waitForSent("new") { $0 == .newChat }
        _ = await n.finish()
    }

    @Test func shellDeleteAsksRefusesOrGoesAhead() async {
        let refused = Harness(server(snapshot(), chats: idlePair), command: .delete("2"), interactive: false)
        #expect(await refused.task.value == 1)
        #expect(refused.output.errors.contains("Delete chat 2, \"Second chat\"?") && refused.output.errors.contains("--yes"))
        #expect(!sentOpenOrNew(refused))

        let forced = Harness(server(snapshot(), chats: idlePair), command: .delete("2"), interactive: false, assumeYes: true)
        #expect(await forced.task.value == 0)
        #expect(forced.connection.sent.contains(.delete(chatID: chatB)))
        #expect(forced.output.text.contains("Deleted chat 2."))

        let asked = Harness(server(snapshot(), chats: idlePair), command: .delete("2"))
        await asked.waitForOutput("[y/N]")
        asked.input.type("y")
        #expect(await asked.task.value == 0)
        #expect(asked.connection.sent.contains(.delete(chatID: chatB)))

        let declined = Harness(server(snapshot(), chats: idlePair), command: .delete("2"))
        await declined.waitForOutput("[y/N]")
        declined.input.type("n")
        #expect(await declined.task.value == 1)
        #expect(!declined.connection.sent.contains(.delete(chatID: chatB)))
    }

    @Test func aRefusedSendSaysItsImagesWereNotAttached() async {
        let h = Harness(server(snapshot()) { request in
            if case .send = request { return [.reply(.refused("A reply is still running."))] }
            return nil
        })
        await h.waitForOutput("> ")
        h.input.type("/attach /tmp/a.png")
        h.input.type("hello")
        await h.waitForOutput("The image was not attached.")
        _ = await h.finish()
    }
}
