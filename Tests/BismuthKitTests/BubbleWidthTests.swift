import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

@MainActor @Observable
private final class WidthHost: ChatHost {
    var log = ChatLog()
    var isGenerating = false
    var queue = MessageQueue()
    var cardState = TaskCardState()
    var limitNotice: LimitNotice?
    let ui = ChatUIState()

    func send(_ text: String) {}
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
}

/// Bubbles take up to three quarters of the chat's column, and never less than they did at 520.
@MainActor
@Suite struct BubbleWidthTests {
    /// The window is this much wider than the column.
    private static let margins: Float = 40
    nonisolated static let columns: [Float] = [400, 600, 693, 900, 1400, 2000]

    private func cap(_ column: Float) -> Float { max(0.75 * column, min(520, column)) }

    private static let long = String(repeating: "a b c d e f g h i j k l m n o p q r s t ", count: 40)

    private func clip() -> VideoClip {
        VideoClip(seconds: 80, start: 0, end: 80, moments: (0..<8).map {
            VideoMoment(seconds: Double($0) * 10, files: ["f\($0).png"], startsScene: true)
        })
    }

    private func everything() -> WidthHost {
        let host = WidthHost()
        let call = { (id: String, name: String) in ToolCall(id: id, name: name, arguments: ["command": .string("ls")]) }
        var opened = ToolBlockRecord(call: call("c1", "run_shell"), status: .done, result: "r")
        opened.origin = nil
        let asked = ToolBlockRecord(call: call("c2", "run_shell"), status: .awaitingApproval, result: "")
        var watched = ToolBlockRecord(call: ToolCall(id: "c3", name: "watch_video", arguments: ["path": .string("/a.mov")]),
                                      status: .done, result: "r")
        watched.clip = clip()
        let record = CompactionRecord(summary: Self.long, summarySkipped: false, covered: [], clipped: [], coveredSteps: 1,
                                      trigger: .manual, modelName: "m", at: Date(timeIntervalSince1970: 1_790_000_000))
        host.log = ChatLog(blocks: [
            .user(id: "u1", text: Self.long),
            .user(id: "u2", text: "hi"),
            .assistantText(id: "a1", text: Self.long + "\n\n```\nlet a = 1\n```\n\n---\n\nshort", modelName: "m"),
            .thinking(id: "t1", text: Self.long),
            .tool(id: "s1", record: opened),
            .tool(id: "v1", record: watched),
            .compaction(id: "k1", record: record),
            .notice(id: "n1", kind: .error, text: "It failed"),
            .notice(id: "n2", kind: .error, text: "limit"),
            .tool(id: "q1", record: asked),
        ])
        host.limitNotice = LimitNotice(noticeID: "n2", title: "Claude limit reached", detail: "Starts again at 14:00")
        host.ui.overrides["t1"] = false
        host.ui.overrides["s1"] = false
        host.ui.summariesShown.insert("k1")
        host.queue.add(text: Self.long, images: [], holder: .window)
        return host
    }

    private func open(_ host: WidthHost, width: Float, height: Float) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(height))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        for _ in 0..<6 { window.tick() }
        return window
    }

    private func frame(_ window: TestWindow, _ id: String) throws -> Bounds<Pixels> { try window.element(identifier: id).frame }

    private func width(_ window: TestWindow, _ id: String) throws -> Float { Float(try frame(window, id).size.width.value) }

    @Test(.timeLimit(.minutes(1)), arguments: columns)
    func everyBubbleFollowsTheColumn(column: Float) async throws {
        let host = everything()
        let window = try open(host, width: column + Self.margins, height: 3200)
        try await window.runUntil { (try? window.element(identifier: "approval-q1")) != nil }
        window.tick()
        let cap = cap(column)

        let filling = ["block-a1", "block-a1-md1", "block-a1-md2", "approval-q1", "summary-k1", "block-n2"]
        for id in filling {
            let w = try width(window, id)
            #expect(abs(w - cap) < 0.5, "\(id) at \(column): \(w), not \(cap)")
        }
        // Inside the margins of their bubbles.
        for id in ["block-header-t1", "block-header-s1", "block-header-n1"] {
            let w = try width(window, id)
            #expect(abs(w - (cap - 28)) < 0.5, "\(id) at \(column): \(w), not \(cap - 28)")
        }
        // Text hugs, so a wrapped one ends within a word of the limit. Buttons take their room out of a narrow column.
        for (id, limit) in [("bubble-u1", min(cap, column - 74)), ("queue-text-\(host.queue.items[0].id)", min(cap, column - 92))] {
            let w = try width(window, id)
            #expect(w <= limit + 0.5 && w > limit - 16, "\(id) at \(column): \(w), limit \(limit)")
        }
        #expect(try width(window, "bubble-u2") < 100, "a short message hugs its text")
        // The frames of a closed step: their own width, or what the bubble leaves them.
        let strip = try frame(window, "clip-strip-c-c3")
        let natural: Float = 8 * VideoStrip.widestStepFrame + 7
        #expect(abs(Float(strip.size.width.value) - min(natural, cap - 16)) < 0.5, "strip at \(column): \(strip.size.width)")
        #expect(Float(strip.maxX.value) <= 20 + cap + 0.5)

        // The editor fills the bubble, so it shows the limit exactly.
        host.ui.editDraft = Self.long
        host.ui.editingID = "u1"
        window.tick()
        window.tick()
        let field = try width(window, "edit-field-u1")
        // The bubble's margins and the field's own.
        #expect(abs(field - (min(cap, column - 40) - 48)) < 0.5, "editor at \(column): \(field)")
    }

    // MARK: A long chat

    private static func longChat(turns: Int) -> ChatLog {
        var blocks: [ChatBlock] = []
        for i in 0..<turns {
            var reply = "Turn \(i). " + String(repeating: "river lantern seven quiet harbor paper ", count: 2 + i % 7)
            if i % 7 == 2 { reply += "\n\n```swift\nprint(total)\n```" }
            let call = ToolCall(id: "call\(i)", name: "read_file", arguments: ["path": .string("notes/page-\(i).txt")])
            blocks += [.user(id: "u\(i)", text: String(repeating: "orbit maple gentle ", count: 1 + i % 9)),
                       .thinking(id: "t\(i)", text: "thought"),
                       .tool(id: "c\(i)", record: ToolBlockRecord(call: call, status: .done, result: "r")),
                       .assistantText(id: "a\(i)", text: reply, modelName: "m")]
        }
        return ChatLog(blocks: blocks)
    }

    /// Where the last rows stand, from the window's bottom left.
    private func endRows(_ window: TestWindow, turns: Int, height: Float) throws -> [[Float]] {
        try (turns - 3..<turns).flatMap { i in
            try ["block-u\(i)", "block-a\(i)"].map { id in
                let frame = try frame(window, id)
                return [Float(frame.origin.x.value), height - Float(frame.maxY.value),
                        Float(frame.size.width.value), Float(frame.size.height.value)]
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func resizingGivesWhatAFreshWindowGivesAndStaysAtTheEnd() async throws {
        let host = WidthHost()
        host.log = Self.longChat(turns: 60)
        func fresh(_ width: Float) async throws -> [[Float]] {
            let window = try open(host, width: width, height: 700)
            try await window.runUntilIdle()
            return try endRows(window, turns: 60, height: 700)
        }
        let narrow = try await fresh(900), wide = try await fresh(1600)
        #expect(narrow != wide, "the wider window wraps anew")
        let window = try open(host, width: 900, height: 700)
        try await window.runUntilIdle()
        let end = try frame(window, "block-a59").maxY.value
        for width in [Float(1000), 1150, 1300, 1450, 1600] {
            window.resize(to: Size(width: Pixels(width), height: Pixels(700)))
            window.tick()
            #expect(abs(try frame(window, "block-a59").maxY.value - end) < 0.5, "at the end at \(width)")
        }
        try await window.runUntilIdle()
        #expect(try endRows(window, turns: 60, height: 700) == wide)
        for width in [Float(1450), 1300, 1150, 1000, 900] {
            window.resize(to: Size(width: Pixels(width), height: Pixels(700)))
            window.tick()
            #expect(abs(try frame(window, "block-a59").maxY.value - end) < 0.5, "at the end at \(width)")
        }
        try await window.runUntilIdle()
        #expect(try endRows(window, turns: 60, height: 700) == narrow)
    }

    /// Prints what one step of a resize costs in a long chat.
    @Test(.timeLimit(.minutes(1)), arguments: [Float(540), 1100])
    func measureAResizeStep(from: Float) throws {
        let host = WidthHost()
        host.log = Self.longChat(turns: 250)
        let window = try open(host, width: from, height: 690)
        var times: [Double] = [], rows: [Int] = [], requests: [Int] = []
        let clock = ContinuousClock()
        for i in 1...31 {
            let before = ReplyPiece.buildCount + UserBubble.buildCount + StepsRow.buildCounts.values.reduce(0, +)
            let took = clock.measure { window.resize(to: Size(width: Pixels(from + Float(i * 4)), height: Pixels(690))) }
            times.append(Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1000)
            rows.append(ReplyPiece.buildCount + UserBubble.buildCount + StepsRow.buildCounts.values.reduce(0, +) - before)
            requests.append(window.lastFrameWork.elementRequests + window.lastFrameWork.redoneElementRequests)
        }
        func median<T: Comparable>(_ values: [T]) -> T { values.sorted()[values.count / 2] }
        print("MEASURE resize step from \(from): ms \(median(times)), rows built \(median(rows)), element requests \(median(requests))")
    }
}
