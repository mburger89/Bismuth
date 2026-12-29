import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// A step that is a bubble has its line to itself; chips stand side by side around it. A rule in a reply ends where the
/// bubbles do.
@MainActor
@Suite struct StepLineTests {
    private func window(_ host: StubHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(900))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        for _ in 0..<4 { window.tick() }
        return window
    }

    private func frame(_ window: TestWindow, _ id: String) throws -> Bounds<Pixels> {
        try window.element(identifier: id).frame
    }

    private func step(_ id: String, _ name: String, status: ToolStatus = .done) -> ChatBlock {
        let arguments: [String: JSONValue] = name == "web_open" ? ["url": .string("https://example.com/\(id)")]
            : ["command": .string("ls")]
        let call = ToolCall(id: id, name: name, arguments: arguments)
        return .tool(id: id, record: ToolBlockRecord(call: call, status: status, result: "r"))
    }

    private func host(_ steps: [ChatBlock]) -> StubHost {
        let host = StubHost()
        host.log = ChatLog(blocks: [.user(id: "u1", text: "go")] + steps)
        return host
    }

    /// `bubble` is on a line of its own at the left edge of `before`'s column, and `after` starts a line below it.
    private func expectOwnLine(_ window: TestWindow, before: String, bubble: String, after: String?) throws {
        let above = try frame(window, before), own = try frame(window, bubble)
        #expect(own.minX.value == above.minX.value, "\(bubble) starts at \(own.minX.value)")
        #expect(own.minY.value >= above.maxY.value)
        guard let after else { return }
        let below = try frame(window, after)
        #expect(below.minX.value == above.minX.value, "\(after) starts at \(below.minX.value)")
        #expect(below.minY.value >= own.maxY.value)
    }

    @Test func anApprovalStandsOnALineOfItsOwn() throws {
        let window = try window(host([.thinking(id: "t1", text: "hm"),
                                      step("c1", "run_shell", status: .awaitingApproval)]))
        try expectOwnLine(window, before: "block-t1", bubble: "block-c1", after: nil)
    }

    @Test func anOpenStepAndOpenThinkingStandOnLinesOfTheirOwn() throws {
        let host = host([step("c1", "run_shell"), step("c2", "run_shell"), step("c3", "run_shell"),
                         .thinking(id: "t4", text: "a short thought"), step("c5", "run_shell")])
        let window = try window(host)
        #expect(try frame(window, "block-c2").minY.value == frame(window, "block-c1").minY.value)
        host.ui.overrides["c2"] = false
        for _ in 0..<3 { window.tick() }
        try expectOwnLine(window, before: "block-c1", bubble: "block-c2", after: "block-c3")
        host.ui.overrides["c2"] = true
        host.ui.overrides["t4"] = false
        for _ in 0..<3 { window.tick() }
        #expect(try frame(window, "block-c2").minY.value == frame(window, "block-c1").minY.value)
        try expectOwnLine(window, before: "block-c1", bubble: "block-t4", after: "block-c5")
    }

    @Test func anOpenedGroupOfPagesStandsOnALineOfItsOwn() throws {
        let host = host([step("c1", "run_shell"), step("p1", "web_open"), step("p2", "web_open"), step("c4", "run_shell")])
        let window = try window(host)
        #expect(try frame(window, "pages-p1").minY.value == frame(window, "block-c1").minY.value)
        host.ui.openPageGroups.insert("p1")
        for _ in 0..<3 { window.tick() }
        try expectOwnLine(window, before: "block-c1", bubble: "pages-p1", after: "block-c4")
        #expect(try frame(window, "block-p2").maxY.value <= frame(window, "block-c4").minY.value)
    }

    @Test func aRuleInAReplyEndsWhereTheBubblesDo() throws {
        let host = StubHost()
        host.log.appendUser("go")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece(String(repeating: "A long paragraph that fills its bubble. ", count: 8) + "\n\n---\n\nAfter.")
        let window = try window(host)
        let pieces = try window.elements { $0.identifier?.hasPrefix("block-a") == true }.map(\.frame)
            .sorted { $0.minY.value < $1.minY.value }
        try #require(pieces.count == 3)
        #expect(pieces[1].minX.value == pieces[0].minX.value)
        #expect(pieces[1].maxX.value == pieces[0].maxX.value, "rule to \(pieces[1].maxX.value), bubble to \(pieces[0].maxX.value)")
    }
}
