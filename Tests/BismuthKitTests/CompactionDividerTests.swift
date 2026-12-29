import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

/// A host that holds a log; the divider tests read the transcript through it.
@MainActor @Observable
private final class DividerStubHost: ChatHost {
    var log = ChatLog()
    var isGenerating = false
    let ui = ChatUIState()

    func send(_ text: String) {}
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
}

@MainActor
@Suite struct CompactionDividerTests {
    private func tool(_ id: String) -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "call-\(id)", name: "web_search", arguments: [:]), status: .done, result: "r"))
    }

    /// A chat of `steps` tool blocks, one compaction over all of them; returns the host and the compaction's block id.
    private func host(steps: Int, summary: String = "The user wanted a thing; two files were read.", skipped: Bool = false)
        -> (DividerStubHost, String) {
        let host = DividerStubHost()
        let ids = (1...steps).map { "k\($0)" }
        host.log = ChatLog(blocks: [.user(id: "u1", text: "go")] + ids.map(tool))
        let record = CompactionRecord(summary: summary, summarySkipped: skipped,
                                      covered: [BlockRange(first: ids[0], last: ids[steps - 1])], clipped: [], coveredSteps: steps,
                                      trigger: .manual, modelName: "m", at: Date())
        return (host, host.log.appendCompaction(record))
    }

    private func window(_ host: DividerStubHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    private func present(_ window: TestWindow, id: String) -> Bool { (try? window.element(identifier: id)) != nil }
    private func present(_ window: TestWindow, label: String) -> Bool { (try? window.element(label: label)) != nil }

    @Test func dividerShowsStepCount() async throws {
        let (host, id) = host(steps: 14)
        let window = try window(host)
        try await window.runUntil { present(window, id: "compaction-\(id)") }
        #expect(present(window, label: "Shortened. 14 earlier steps are on the task card."))
        #expect(present(window, label: "Show the summary"))
        #expect(!present(window, id: "summary-\(id)"))
    }

    @Test func oneStepSingular() async throws {
        let (host, id) = host(steps: 1)
        let window = try window(host)
        try await window.runUntil { present(window, id: "compaction-\(id)") }
        #expect(present(window, label: "Shortened. 1 earlier step is on the task card."))
    }

    /// Help on the words would keep the row from being retained; the step count shows in the opened summary instead.
    @Test func theLineHasNoHelpAndTheSummaryCountsTheSteps() async throws {
        let (host, id) = host(steps: 3)
        host.ui.summariesShown = [id]
        let window = try window(host)
        try await window.runUntil { present(window, id: "summary-\(id)") }
        let line = try window.element(label: "Shortened. 3 earlier steps are on the task card.")
        #expect(line.hint == nil)
        #expect(present(window, id: "summary-steps-\(id)"))
    }

    @Test func noStepsSayNothingAboutSteps() async throws {
        #expect(CompactionDivider.caption(steps: 0, skipped: false) == "Shortened.")
        #expect(CompactionDivider.caption(steps: 0, skipped: true) == "Shortened, without a summary.")
        let host = DividerStubHost()
        host.log = ChatLog(blocks: [.user(id: "u1", text: "go"), .assistantText(id: "a1", text: "ok", modelName: "m")])
        let record = CompactionRecord(summary: "Little happened.", summarySkipped: false, covered: [], clipped: [], coveredSteps: 0,
                                      trigger: .manual, modelName: "m", at: Date())
        let id = host.log.appendCompaction(record)
        host.ui.summariesShown = [id]
        let window = try window(host)
        try await window.runUntil { present(window, id: "summary-\(id)") }
        #expect(!present(window, id: "summary-steps-\(id)"))
    }

    @Test func showSummaryExpands() async throws {
        let (host, id) = host(steps: 3)
        let window = try window(host)
        try await window.runUntil { present(window, id: "show-summary-\(id)") }
        try window.click(window.element(identifier: "show-summary-\(id)"))
        try await window.runUntil { present(window, id: "summary-\(id)") }
        #expect(present(window, label: "Hide the summary"))
        #expect(host.ui.summariesShown == [id])
    }

    @Test func hideSummaryCollapses() async throws {
        let (host, id) = host(steps: 3)
        host.ui.summariesShown = [id]
        let window = try window(host)
        try await window.runUntil { present(window, id: "summary-\(id)") }
        try window.click(window.element(identifier: "show-summary-\(id)"))
        try await window.runUntil { !present(window, id: "summary-\(id)") }
        #expect(present(window, label: "Show the summary"))
        #expect(host.ui.summariesShown.isEmpty)
    }

    @Test func skippedSummarySaysSo() async throws {
        let (host, id) = host(steps: 4, summary: "Earlier messages are not shown.", skipped: true)
        let window = try window(host)
        try await window.runUntil { present(window, id: "compaction-\(id)") }
        #expect(present(window, label: "Shortened, without a summary. 4 earlier steps are on the task card."))
        #expect(!present(window, id: "show-summary-\(id)"))
        #expect(!present(window, id: "summary-\(id)"))
    }

    @Test func dividerNotRedrawnWhileStreaming() {
        let (host, id) = host(steps: 5)
        let ui = host.ui
        func view() -> ChatBlockView {
            let block = host.log.blocks.first { $0.id == id }!
            return ChatBlockView(block: block, ui: ui, steps: ui.compactionSteps(for: id, in: host.log.blocks))
        }
        let before = view()
        let first = ui.compactionStepsComputed
        var text = ""
        for piece in 0..<100 {
            text += "piece \(piece) "
            host.log = ChatLog(blocks: host.log.blocks.filter { $0.id != "a-live" } + [.assistantText(id: "a-live", text: text, modelName: "m")])
            #expect(view() == before)
        }
        #expect(first == 1)
        #expect(ui.compactionStepsComputed == 1)
    }
}
