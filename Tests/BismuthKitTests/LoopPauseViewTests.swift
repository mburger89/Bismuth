import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

@MainActor
@Suite struct LoopPauseViewTests {
    private func present(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    private func notices(_ session: ChatSession) -> [String] {
        session.log.blocks.compactMap { if case .notice(_, _, let t) = $0 { t } else { nil } }
    }

    @Test func buttonsSitUnderTheNotice() async throws {
        try await withPausedReply { _, session, window in
            let noticeID = try #require(session.pausedNoticeID)
            let notice = try window.element(identifier: "block-\(noticeID)")
            // The question stands only here; what is stored says what happened.
            #expect(notice.value == "The model is repeating itself. Let it go on?")
            #expect(notices(session) == ["The model is repeating itself."])
            let cont = try window.element(identifier: "loop-continue")
            let stop = try window.element(identifier: "loop-stop")
            #expect(cont.frame.minY.value >= notice.frame.maxY.value)
            #expect(stop.frame.minX.value > cont.frame.minX.value)
            #expect(present(window, "loop-pause"))
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    @Test func clickingContinueResumes() async throws {
        try await withPausedReply { _, session, window in
            try window.click(window.element(identifier: "loop-continue"))
            #expect(await waitUntil { !session.isGenerating })
            try await window.runUntil { !present(window, "loop-pause") }
            #expect(session.pausedNoticeID == nil)
        }
    }

    @Test func clickingStopStops() async throws {
        try await withPausedReply { _, session, window in
            try window.click(window.element(identifier: "loop-stop"))
            #expect(await waitUntil { !session.isGenerating })
            try await window.runUntil { !present(window, "loop-continue") && !present(window, "loop-stop") }
            #expect(notices(session).last == "Stopped.")
        }
    }

    @Test func oldPauseNoticeHasNoButtons() async throws {
        try await withPausedReply { _, session, window in
            try window.click(window.element(identifier: "loop-continue"))
            #expect(await waitUntil { !session.isGenerating })
            try await window.runUntil { !present(window, "loop-continue") }
            #expect(notices(session).contains("The model is repeating itself."))
            #expect(!present(window, "loop-stop"))
            #expect(!present(window, "loop-pause"))
        }
    }

    /// Review Focus 3: Return while paused steers at once.
    @Test func enterWhilePausedSteers() async throws {
        try await withPausedReply(rest: [[try loopToolCall()], ["Done."]]) { _, session, window in
            try window.typeText("try again", into: window.element(identifier: "composer"))
            window.typeKey(.return)
            #expect(await waitUntil { !session.isGenerating })
            let blocks = session.log.blocks
            let at = try #require(blocks.firstIndex { if case .notice(_, _, "The model is repeating itself.") = $0 { true } else { false } })
            let steer = blocks[(at + 1)...].first { if case .user(_, "try again", _) = $0 { true } else { false } }
            let id = try #require(steer?.id)
            #expect(session.log.steeredUserIDs.contains(id))
            #expect(blocks.contains { if case .assistantText(_, "Done.", _) = $0 { true } else { false } })
        }
    }
}
