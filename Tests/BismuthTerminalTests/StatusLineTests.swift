import BismuthCore
import Foundation
import Testing
@testable import BismuthTerminal

private func modelSnapshot(_ name: String?) -> RemoteSnapshot {
    var snap = snapshot(flags: RemoteFlags(generating: true))
    snap.modelName = name
    return snap
}

private func figures(context: Int? = 42, speed: Int? = 38, model: String? = nil) -> RemoteFlags {
    RemoteFlags(modelName: model, contextPercent: context, tokensPerSecond: speed)
}

@MainActor
@Suite struct StatusLineTests {
    @Test func printsLineAfterReply() async {
        let h = Harness(server(modelSnapshot("Qwen3.6 35B-A3B")), width: 80)
        await h.waitForOutput("Chat one")
        h.connection.emit(.flagsChanged(figures()))
        await h.waitForOutput("Qwen3.6 35B-A3B · Ctx ▇▇▇░░░░ 42% · 38 tok/s")
        #expect(await h.finish() == 0)
    }

    @Test func flagsModelNameWins() async {
        let h = Harness(server(modelSnapshot("Old Name")), width: 80)
        await h.waitForOutput("Chat one")
        h.connection.emit(.flagsChanged(figures(model: "New Name")))
        await h.waitForOutput("New Name · Ctx ▇▇▇░░░░ 42% · 38 tok/s")
        #expect(!h.output.text.contains("Old Name · Ctx"))
        #expect(await h.finish() == 0)
    }

    @Test func noLineWhenNotEndingAReply() async {
        let h = Harness(server(modelSnapshot("Model")), width: 80)
        await h.waitForOutput("Chat one")
        // Still generating: figures arrive but the reply has not ended.
        h.connection.emit(.flagsChanged(RemoteFlags(generating: true, contextPercent: 42, tokensPerSecond: 38)))
        // Not generating before or after: no reply ended.
        h.connection.emit(.flagsChanged(RemoteFlags()))
        h.connection.emit(.flagsChanged(figures()))
        h.connection.emit(.loadChanged("marker"))
        await h.waitForOutput("marker")
        #expect(!h.output.text.contains("tok/s"))
        #expect(await h.finish() == 0)
    }

    @Test func contextColouredByLevel() async {
        let h = Harness(server(modelSnapshot("Model")), width: 80, color: true)
        await h.waitForOutput("Chat one")
        h.connection.emit(.flagsChanged(figures(context: 90)))
        await h.waitForOutput("tok/s")
        #expect(h.output.text.contains("\u{1B}[2;31mCtx"))
        #expect(await h.finish() == 0)
    }

    @Test func narrowTerminalTruncatesModel() async {
        let h = Harness(server(modelSnapshot("Qwen3.6 35B-A3B Instruct Extra Long")), width: 30)
        await h.waitForOutput("Chat one")
        h.connection.emit(.flagsChanged(figures(context: nil)))
        await h.waitForOutput("38 tok/s")
        let line = h.output.text.split(separator: "\n").first { $0.hasSuffix("38 tok/s") }.map(String.init) ?? ""
        #expect(displayWidth(line) <= 30)
        #expect(line.hasSuffix("38 tok/s"))
        #expect(line.components(separatedBy: " · ")[0].hasSuffix("…"))
        #expect(await h.finish() == 0)
    }

    @Test func noLineWithoutFigures() async {
        let h = Harness(server(modelSnapshot("Model")), width: 80)
        await h.waitForOutput("Chat one")
        h.connection.emit(.flagsChanged(RemoteFlags()))
        h.connection.emit(.loadChanged("marker"))
        await h.waitForOutput("marker")
        #expect(!h.output.text.contains("Ctx"))
        #expect(!h.output.text.contains("tok/s"))
        #expect(await h.finish() == 0)
    }
}

private let agentName = "Claude Opus · Leaves this Mac"

@MainActor
@Suite struct AgentStatusLineTests {
    /// An agent chat has no figures: the line after a reply says where it went.
    @Test func printsTheNameAfterAnAgentReply() async {
        var snap = modelSnapshot(agentName)
        snap.flags.modelName = agentName
        let h = Harness(server(snap), width: 80)
        await h.waitForOutput("Chat one")
        let before = h.output.text.components(separatedBy: agentName).count
        h.connection.emit(.flagsChanged(RemoteFlags(modelName: agentName)))
        await h.waitFor("the status line") { h.output.text.components(separatedBy: agentName).count == before + 1 }
        #expect(!h.output.text.contains("Ctx"))
        #expect(await h.finish() == 0)
    }

    /// The Mac can give the open, empty chat to an agent and take it back.
    @Test func saysWhenTheChatStartsOrStopsLeaving() async {
        let h = Harness(server(modelSnapshot("Local")), width: 80)
        await h.waitForOutput("Chat one")
        h.connection.emit(.flagsChanged(RemoteFlags(modelName: agentName)))
        await h.waitForOutput(agentName)
        h.connection.emit(.flagsChanged(RemoteFlags(modelName: "Other Local")))
        await h.waitForOutput("Other Local")
        // A change between local models says nothing, as before.
        h.connection.emit(.flagsChanged(RemoteFlags(modelName: "Third Local")))
        h.connection.emit(.loadChanged("marker"))
        await h.waitForOutput("marker")
        #expect(!h.output.text.contains("Third Local"))
        #expect(await h.finish() == 0)
    }

    /// With no local model chosen the Mac sends no name: the last line must not go on saying the chat leaves.
    @Test(arguments: [false, true]) func saysAChatIsLocalAgainWithoutAModel(endingAReply: Bool) async {
        var snap = modelSnapshot(agentName)
        snap.flags = RemoteFlags(generating: endingAReply, modelName: agentName)
        let h = Harness(server(snap), width: 80)
        await h.waitForOutput("Chat one")
        h.connection.emit(.flagsChanged(RemoteFlags()))
        await h.waitForOutput("Local chat")
        #expect(await h.finish() == 0)
    }

    @Test func aLongTitleKeepsTheNameInTheHeading() async {
        var snap = snapshot(title: String(repeating: "long title ", count: 8))
        snap.modelName = agentName
        let h = Harness(server(snap), width: 50)
        await h.waitForOutput("long title")
        await h.waitForOutput("· " + agentName)
        #expect(await h.finish() == 0)
    }
}
