import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// A step, a thought or a group of pages opened from the keyboard keeps the keyboard, so Space closes it again.
@MainActor
@Suite struct StepKeyboardTests {
    private func step(_ id: String, _ name: String) -> ChatBlock {
        let arguments: [String: JSONValue] = name == "web_open" ? ["url": .string("https://example.com/\(id)")]
            : ["command": .string("ls")]
        let call = ToolCall(id: id, name: name, arguments: arguments)
        return .tool(id: id, record: ToolBlockRecord(call: call, status: .done, result: "r"))
    }

    private func window(_ host: StubHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(900))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        for _ in 0..<4 { window.tick() }
        return window
    }

    private func focused(_ window: TestWindow, _ id: String) -> Bool {
        (try? window.element(identifier: id).isFocused) == true
    }

    private func tab(_ window: TestWindow, to id: String) throws {
        for _ in 0..<30 where !focused(window, id) {
            window.typeKey(.tab)
            window.tick(); window.tick()
        }
        try #require(focused(window, id), "Tab never reached \(id)")
    }

    private func space(_ window: TestWindow) {
        window.typeKey(.space)
        for _ in 0..<4 { window.tick() }
    }

    @Test(arguments: ["block-header-c1", "block-header-t1", "pages-p1"])
    func spaceOpensAndSpaceCloses(_ id: String) throws {
        let host = StubHost()
        host.log = ChatLog(blocks: [.user(id: "u1", text: "go"), step("c1", "run_shell"), .thinking(id: "t1", text: "a thought"),
                                    step("p1", "web_open"), step("p2", "web_open")])
        let window = try window(host)
        let isOpen = { id == "pages-p1" ? host.ui.openPageGroups.contains("p1")
            : host.ui.overrides[String(id.dropFirst("block-header-".count))] == false }
        try tab(window, to: id)
        space(window)
        #expect(isOpen())
        #expect(focused(window, id), "the focus stays on what opened")
        space(window)
        #expect(!isOpen())
        #expect(focused(window, id))
        space(window)
        #expect(isOpen())
    }

    /// A row on its own, in the app's own window, drawn only when the window asks for a frame.
    @Test(arguments: ["block-header-c1", "block-header-t1", "pages-p1"])
    func everySpaceIsShownWithoutAnotherEvent(_ id: String) async throws {
        try await withFixture(withModels: false) { f in
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            try await window.runUntilIdle()
            let session = try #require(f.app.current)
            let alone: [ChatBlock] = switch id {
            case "block-header-c1": [step("c1", "run_shell")]
            case "block-header-t1": [.thinking(id: "t1", text: "a thought")]
            default: [step("p1", "web_open"), step("p2", "web_open")]
            }
            session.log = ChatLog(blocks: [.user(id: "u1", text: "go")] + alone + [.assistantText(id: "a1", text: "ok", modelName: "m")])
            try await window.runUntilIdle()
            for _ in 0..<60 where !focused(window, id) {
                window.typeKey(.tab)
                try await window.runUntilIdle()
            }
            try #require(focused(window, id), "Tab never reached \(id)")
            let closed = try window.element(identifier: id).frame
            for press in 1...5 {
                let key = KeyEvent(charactersIgnoringModifiers: " ", characters: " ", modifiers: [], timestamp: window.now)
                window.send(.keyDown(key))
                window.send(.keyUp(key))
                try await window.runUntilIdle()
                let shown = try window.element(identifier: id).frame
                #expect((shown != closed) == (press % 2 == 1), "press \(press) is not shown")
                #expect(focused(window, id), "press \(press) lost the focus")
            }
        }
    }

    /// The task card's chip and header take each other's place too.
    @Test func everySpaceOnTheTaskCardIsShown() async throws {
        try await withFixture(withModels: false) { f in
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            try await window.runUntilIdle()
            let session = try #require(f.app.current)
            session.log = ChatLog(blocks: [.user(id: "u1", text: "go")])
            session.cardState.record(TaskCard(goal: CardLine(text: "G", by: .model)), after: nil)
            try await window.runUntilIdle()
            let id = "task-strip-toggle"
            for press in 1...4 {
                for _ in 0..<60 where !focused(window, id) {
                    window.typeKey(.tab)
                    try await window.runUntilIdle()
                }
                try #require(focused(window, id), "Tab never reached the card")
                let key = KeyEvent(charactersIgnoringModifiers: " ", characters: " ", modifiers: [], timestamp: window.now)
                window.send(.keyDown(key))
                window.send(.keyUp(key))
                try await window.runUntilIdle()
                #expect(try window.element(identifier: id).value == (press % 2 == 1 ? "Open" : "Closed"), "press \(press)")
            }
        }
    }
}
