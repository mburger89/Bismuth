import BismuthCore
import Foundation
import Testing
@testable import BismuthTerminal

private func item(_ id: String, _ text: String, images: Int = 0, state: QueueItemState = .queued, by: String? = nil) -> RemoteQueueItem {
    RemoteQueueItem(id: id, text: text, imageCount: images, state: state, takenBy: by)
}

private func queuedSnapshot(_ items: [RemoteQueueItem]) -> RemoteSnapshot {
    var snap = snapshot()
    snap.queue = items
    return snap
}

@MainActor
@Suite struct QueueCommandTests {
    @Test func parseQueueCommands() {
        #expect(LocalCommands.parse("/steer") == .steer(nil))
        #expect(LocalCommands.parse("/steer 2") == .steer(2))
        #expect(LocalCommands.parse("/drop") == .drop(nil))
        #expect(LocalCommands.parse("/pull 1") == .pull(1))
        #expect(LocalCommands.parse("/queue") == .queue)
        #expect(LocalCommands.parse("/drop x") == .usage("Use /drop [n]."))
    }

    @Test func queuedReplyPrintsQueued() async {
        let connection = server(snapshot()) { request in
            if case .send = request { return [.reply(.queued(itemID: "q1"))] }
            return nil
        }
        let h = Harness(connection)
        await h.waitForOutput("Chat one")
        h.input.type("later")
        await h.waitForOutput("Queued.")
        #expect(h.session.sentEchoes.isEmpty)
        #expect(await h.finish() == 0)
    }

    @Test func queueLineFormat() async {
        let items = [item("a", "use the staging DB, not prod"), item("b", "then write a short summary", images: 2, state: .steering)]
        let h = Harness(server(queuedSnapshot(items)), width: 200)
        await h.waitForOutput("Queued:")
        #expect(h.output.text.contains("Queued: 1 use the staging DB, not prod · 2 then write a short summary (2 images) · steering…"))
        h.connection.emit(.queueChanged([item("a", "x", images: 1, state: .taken, by: "iPhone"), item("b", "y", state: .taken, by: "Terminal")]))
        await h.waitForOutput("Queued: 1 x (1 image) · editing on iPhone · 2 y · editing in Terminal")
        #expect(await h.finish() == 0)
    }

    @Test func pullOwnImagesRestoresPending() async {
        let connection = server(queuedSnapshot([item("q1", "look at this", images: 1)])) { request in
            switch request {
            case .send: return [.reply(.queued(itemID: "q1"))]
            case .takeQueued: return [.reply(.takenMessage(itemID: "q1", text: "look at this", imageCount: 1))]
            default: return nil
            }
        }
        let h = Harness(connection)
        await h.waitForOutput("Queued:")
        h.session.ownImages["q1"] = ["/tmp/a.png"]
        h.input.type("/pull")
        await h.waitForOutput("Its images will attach to your next message.")
        await h.waitForSent("confirm") { $0 == .confirmTaken(itemID: "q1") }
        #expect(h.output.text.contains("Pulled back. Your message was:"))
        #expect(h.session.pendingImages == ["/tmp/a.png"])
        #expect(await h.finish() == 0)
    }

    @Test func pullForeignImagesRefusesLocally() async {
        let h = Harness(server(queuedSnapshot([item("q1", "pic", images: 1)])))
        await h.waitForOutput("Queued:")
        h.input.type("/pull")
        await h.waitForOutput("Has pictures — edit it on the Mac")
        #expect(!h.connection.sent.contains { if case .takeQueued = $0 { true } else { false } })
        #expect(await h.finish() == 0)
    }

    @Test func steerDefaultsToOldest() async {
        let h = Harness(server(queuedSnapshot([item("q1", "one"), item("q2", "two")])))
        await h.waitForOutput("Queued:")
        h.input.type("/steer")
        await h.waitForSent("steer") { $0 == .steerQueued(itemID: "q1") }
        h.input.type("/steer 5")
        await h.waitForOutput("There is no queued message 5.")
        #expect(await h.finish() == 0)
    }

    @Test func dropDefaultsToNewest() async {
        let h = Harness(server(queuedSnapshot([item("q1", "one"), item("q2", "two")])))
        await h.waitForOutput("Queued:")
        h.input.type("/drop")
        await h.waitForSent("delete") { $0 == .deleteQueued(itemID: "q2") }
        #expect(await h.finish() == 0)
    }

    @Test func emptyQueueSaysSo() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("Chat one")
        h.input.type("/queue")
        await h.waitForOutput("Nothing is queued.")
        #expect(await h.finish() == 0)
    }
}
