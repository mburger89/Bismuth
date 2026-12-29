import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

/// A host with a card, a wait and messages queued.
@MainActor @Observable
private final class CardQueueHost: ChatHost {
    var log = ChatLog()
    var isGenerating = false
    var working: WorkingState?
    var queue = MessageQueue()
    var cardState = TaskCardState()
    var limitNotice: LimitNotice?
    let ui = ChatUIState()

    func send(_ text: String) {}
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
}

/// The task card and the queued messages in one transcript.
@MainActor
@Suite struct CardAndQueueTests {
    private func host(queued: Int = 2) -> CardQueueHost {
        let host = CardQueueHost()
        host.cardState.record(TaskCard(goal: CardLine(text: "Ship it", by: .model),
                                       plan: [PlanItem(text: "a", status: .done), PlanItem(text: "b", status: .todo)]), after: nil)
        host.log.appendUser("go")
        for i in 0..<queued { host.queue.add(text: "queued \(i)", images: [], holder: .window) }
        return host
    }

    private func window(_ host: CardQueueHost, width: Float = 700, height: Float = 450) async throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(height))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        for _ in 0..<6 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
        return window
    }

    private func frame(_ window: TestWindow, _ id: String) throws -> Bounds<Pixels> { try window.element(identifier: id).frame }

    private func reply(_ host: CardQueueHost) {
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("answer")
        host.log.finishReply(nil)
    }

    private func compact(_ host: CardQueueHost) {
        let record = CompactionRecord(summary: "s", summarySkipped: false, covered: [], clipped: [], coveredSteps: 1,
                                      trigger: .manual, modelName: "m", at: Date())
        host.log = ChatLog(blocks: host.log.blocks + [.compaction(id: "c", record: record)])
    }

    private func ids(_ host: CardQueueHost) -> [String] {
        let replying = host.isGenerating || host.working != nil
        return TranscriptRow.rows(host.log.blocks, cache: MarkdownCache(),
                                  rerunAfter: host.isGenerating ? nil : TranscriptView<CardQueueHost>.lastReplyID(host.log.blocks),
                                  replying: replying, taskCard: true, working: host.working, queued: host.queue.items)
            .map { $0.id.hasPrefix("a") ? "reply" : $0.id.hasPrefix("u") ? "sent" : $0.id }
    }

    @Test func cardWaitAndTwoQueued() async throws {
        let host = host()
        host.isGenerating = true
        host.working = WorkingState(wait: .working, since: Date())
        #expect(ids(host) == ["sent", "task-card", "working", "queued-q1", "queued-q2", "queue-label"])
        let window = try await window(host)
        let card = try frame(window, "task-strip-toggle"), wait = try frame(window, "working")
        let first = try frame(window, "queue-row-q1"), second = try frame(window, "queue-row-q2")
        #expect(card.maxY.value <= wait.minY.value && wait.maxY.value <= first.minY.value && first.maxY.value <= second.minY.value)
    }

    @Test func cardAndQueueInAnIdleChat() async throws {
        let host = host()
        reply(host)
        #expect(ids(host) == ["sent", "task-card", "reply", "rerun", "queued-q1", "queued-q2", "queue-label"])
        let window = try await window(host)
        let rerun = try frame(window, "rerun")
        #expect(try rerun.maxY.value <= frame(window, "queue-row-q1").minY.value, "a held queue keeps Answer again")
        #expect(try frame(window, "task-strip-toggle").maxY.value <= rerun.minY.value)
    }

    @Test func cardTrailingCompactionAndQueue() async throws {
        let host = host()
        reply(host)
        compact(host)
        #expect(ids(host) == ["sent", "task-card", "reply", "rerun", "c", "queued-q1", "queued-q2", "queue-label"])
        let window = try await window(host)
        #expect(try frame(window, "rerun").maxY.value <= frame(window, "queue-row-q1").minY.value)
        #expect(present(window, "task-strip-toggle"))
    }

    @Test func anEmptyChatWithOnlyAQueueOrACardIsNotCalledEmpty() async throws {
        let host = CardQueueHost()
        host.queue.add(text: "waiting", images: [], holder: .window)
        let queued = try await window(host)
        #expect(present(queued, "queue-row-q1") && !present(queued, "empty-chat"))
    }

    private func present(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    @Test(arguments: [0, 6]) func theStartIsNotedWithQueuedMessagesBelowTheApproval(queued: Int) async throws {
        let host = host(queued: queued)
        host.isGenerating = true
        let id = host.log.appendToolCall(ToolCall(id: "c", name: "run_shell",
            arguments: ["command": .string((1...12).map { "echo \($0)" }.joined(separator: "\n"))]))
        host.log.updateTool(id) { $0.status = .awaitingApproval }
        let window = try await window(host, width: 700, height: 600)
        let text = try window.element(identifier: "block-header-\(id)")
        let cut = text.visibleFrame.size.height.value == 0 || text.visibleFrame.minY.value > text.frame.minY.value + 0.5
        #expect(cut == (queued > 0), "the case is what it says")
        #expect(present(window, "tool-starts-above-\(id)") == cut)
    }

    /// A refusal for a reached limit, after an opened step and with the card open: the card after the sent message,
    /// the step, then the bubble that takes the small corner.
    @Test(arguments: [false, true]) func aReachedLimitAfterAnOpenedStepAndWithTheCard(card: Bool) async throws {
        let host = card ? host(queued: 0) : CardQueueHost()
        if !card { host.log.appendUser("go") }
        host.ui.cardExpanded = card
        let step = host.log.appendToolCall(ToolCall(id: "c", name: "run_shell", arguments: ["command": .string("ls")]))
        host.log.updateTool(step) { $0.status = .done; $0.result = "x" }
        let notice = host.log.blocks.count
        host.log = ChatLog(blocks: host.log.blocks + [.notice(id: "n9", kind: .error, text: "limit")])
        #expect(host.log.blocks.count == notice + 1)
        host.limitNotice = LimitNotice(noticeID: "n9", title: "Claude limit reached", detail: "Starts again at 14:00")
        host.ui.overrides[step] = false
        let rows = TranscriptRow.rows(host.log.blocks, cache: MarkdownCache(), taskCard: card, limit: host.limitNotice)
        #expect(rows.map(\.id).suffix(2) == ["steps-\(step)", "n9"])
        #expect(rows.map(\.id).contains("task-card") == card)
        let places = TranscriptRow.places(rows) { $0.id == step }
        // An opened step and the limit are both bubbles of the reply: they stand close, and the last takes the corner.
        #expect(places.last == RowPlace(top: 3, lastOfRun: true))
        #expect(places[places.count - 2].lastOfRun == false)
        #expect(places[1].top == 12, "after the sent message")
        let window = try await window(host, width: 700, height: 600)
        let bubble = try window.element(identifier: "tool-arguments-\(step)").frame
        let limit = try frame(window, "block-n9")
        #expect(bubble.maxY.value < limit.minY.value)
        if card { #expect(try frame(window, "task-strip-toggle").maxY.value <= bubble.minY.value) }
    }
}
