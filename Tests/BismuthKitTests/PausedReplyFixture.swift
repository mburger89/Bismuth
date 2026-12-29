import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Shared by the loop-pause view tests and the keystroke-cost tests. `loopToolCall` stays here for the steering test.
/// Answers every run with "ok".
private final class LoopOkTool: BismuthTool, @unchecked Sendable {
    let spec = ToolSpec(name: "stub_tool", description: "stub", parameters: .object(["type": .string("object")]),
                        isReadOnly: true, group: .files, choosesTarget: false)
    func targetURL(for call: ToolCall) async -> URL? { nil }
    func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput { ToolOutput(text: "ok") }
}

func loopToolCall() throws -> String {
    let data = try JSONSerialization.data(withJSONObject: ["name": "stub_tool", "arguments": [String: Any]()])
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

/// Four identical calls pause the reply; then `rest` answers. Runs `body` with the window showing the pause, or with
/// `showRow` false showing the same transcript without the row (`pausedNoticeID` cleared before the first draw of the pause).
@MainActor
func withPausedReply(rest: [[String]] = [["Done."]], showRow: Bool = true,
                     _ body: (AppFixture, ChatSession, TestWindow) async throws -> Void) async throws {
    let script: [String: Any] = ["replies": Array(repeating: [try loopToolCall()], count: 4) + rest, "delayMs": 1]
    try await withFixture(script: script, withModels: true, tools: ToolRegistry(tools: [LoopOkTool()])) { f in
        await f.app.refreshModels()
        await f.app.select(model: try f.model(AppFixture.small))
        let session = try #require(f.app.current)
        session.permissionLevel = .fullAccess
        let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
        window.tick(); window.tick()
        session.send("go")
        #expect(await waitUntil { session.pausedNoticeID != nil })
        if showRow {
            try await window.runUntil { (try? window.element(identifier: "loop-continue")) != nil }
        } else {
            // The window has not drawn since the pause began, so the row never appears: same transcript, same notice, no row.
            let noticeID = try #require(session.pausedNoticeID)
            session.pausedNoticeID = nil
            try await window.runUntil { (try? window.element(identifier: "block-\(noticeID)")) != nil }
        }
        try await body(f, session, window)
    }
}


/// Types "a" into the composer, then "b", "c", "d", and returns the element requests of each frame.
@MainActor
func typeFourKeys(_ window: TestWindow) throws -> (first: Int, later: [Int]) {
    try window.typeText("a", into: window.element(identifier: "composer"))
    let first = window.lastFrameWork.elementRequests
    var later: [Int] = []
    for ch in ["b", "c", "d"] {
        window.typeText(ch)
        later.append(window.lastFrameWork.elementRequests)
    }
    return (first, later)
}
