import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// A focused button's ring has the button's own shape, not a square around it.
@MainActor
@Suite struct FocusRingTests {
    private final class Clicks { var count = 0 }

    private func window(_ root: @escaping @MainActor () -> some Element) throws -> TestWindow {
        let w = try TestWindow(size: Size(width: Pixels(900), height: Pixels(800)), content: root)
        for _ in 0..<4 { w.tick() }
        return w
    }

    /// Tabs through the window; the ring's corner radius on each button that takes the focus.
    private func rings(_ w: TestWindow) throws -> [String: Float] {
        var found: [String: Float] = [:]
        for _ in 0..<40 {
            w.typeKey(.tab)
            w.tick(); w.tick()
            let ring = w.allRects.filter { $0.borderWidths.top == 2 && $0.borderColor.a > 0 }
            guard let id = try w.elements(where: { $0.isFocused }).compactMap(\.identifier).last else { continue }
            if ring.count == 1 { found[id] = ring[0].cornerRadii.topLeft }
        }
        return found
    }

    @Test func theSharedStylesAndCloseButtonRoundTheirRing() throws {
        let style = AppearanceStyle.defaults
        let w = try window {
            VStack(spacing: Pixels(12)) {
                Button("Done") {}.buttonStyle(CardButtonStyle()).accessibilityIdentifier("card")
                Button("Save") {}.buttonStyle(BubbleButtonStyle(primary: true)).accessibilityIdentifier("bubble")
                Button("Stop") {}.buttonStyle(PillButtonStyle(style: style)).accessibilityIdentifier("pill")
                CloseButton(label: "Close", id: "close") {}
                AccentButton(title: "Add", id: "accent", isDisabled: false) {}
                ApprovalButton(title: "Deny", id: "approval") {}
            }
        }
        let found = try rings(w)
        #expect(found == ["card": 8, "bubble": 8, "pill": min(Float(style.buttonCornerRadius), 12), "close": 7, "accent": 7,
                          "approval": 8], "\(found)")
    }

    private func step(_ id: String, _ name: String) -> ChatBlock {
        let arguments: [String: JSONValue] = name == "web_open" ? ["url": .string("https://example.com/\(id)")]
            : ["command": .string("ls")]
        let call = ToolCall(id: id, name: name, arguments: arguments)
        return .tool(id: id, record: ToolBlockRecord(call: call, status: .done, result: "r"))
    }

    private func chat() -> StubHost {
        let host = StubHost()
        host.log = ChatLog(blocks: [.user(id: "u1", text: "go"), step("c1", "run_shell"), .thinking(id: "t1", text: "a thought"),
                                    step("p1", "web_open"), step("p2", "web_open")])
        return host
    }

    private func column(_ host: StubHost) throws -> TestWindow {
        try window {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @Test func closedChipsHaveACapsuleRingAndOpenedHeadersARoundedOne() throws {
        let host = chat()
        let closed = try rings(column(host))
        // The chips are 22 high.
        #expect(closed["block-header-c1"] == 11 && closed["block-header-t1"] == 11 && closed["pages-p1"] == 11, "\(closed)")
        host.ui.overrides = ["c1": false, "t1": false]
        let open = try rings(column(host))
        #expect(open["block-header-c1"] == 7 && open["block-header-t1"] == 7, "\(open)")
    }

    @Test func theTaskCardsButtonsRoundTheirRings() throws {
        let host = StubHost()
        host.log = ChatLog(blocks: [.user(id: "u1", text: "go")])
        host.cardState.record(TaskCard(goal: CardLine(text: "G", by: .model), plan: [PlanItem(text: "a", status: .todo)]),
                              after: nil)
        let closed = try rings(column(host))
        #expect(closed["task-strip-toggle"] == 14, "\(closed)")
        host.ui.cardExpanded = true
        let open = try rings(column(host))
        #expect(open["task-strip-toggle"] == 7 && open["task-close"] == 7 && open["task-goal"] == 6, "\(open)")
        // The mark is a circle in an 18 by 20 frame.
        #expect(open["task-plan-status-0"] == 9 && open["task-plan-remove-0"] == 7, "\(open)")
    }

    /// The ring's shape is not the click's: a capsule chip still takes a click in its corner.
    @Test func aClickInAChipsCornerStillCounts() throws {
        let host = chat()
        let w = try column(host)
        let frame = try w.element(identifier: "block-header-c1").frame
        w.click(at: Point(x: Pixels(frame.minX.value + 1), y: Pixels(frame.minY.value + 1)))
        w.tick()
        #expect(host.ui.overrides["c1"] == false)
    }
}
