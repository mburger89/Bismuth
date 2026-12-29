import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

/// A chat that takes what is sent into its log, as a session does.
@MainActor @Observable
private final class SendingHost: ChatHost {
    var cardState = TaskCardState()
    var log = ChatLog()
    var isGenerating = false
    var queue = MessageQueue()
    let ui = ChatUIState()

    init() {
        for i in 0..<12 {
            log.appendUser("old message \(i)")
            log.beginReply(modelName: "m")
            log.applyPiece("old reply \(i), long enough to be a line of its own.")
        }
    }

    private func answer(_ text: String) {
        log.beginReply(modelName: "m")
        log.applyPiece(text)
    }

    func send(_ text: String) {
        log.appendUser(text)
        answer("the answer to \(text)")
    }
    func submit(_ text: String, images: [ImageAttachment]) -> SubmitOutcome {
        if isGenerating { return .queued(queue.add(text: text, images: images, holder: .window)) }
        send(text)
        return .sent
    }
    func stop() {}
    func rerunLast() { answer("answered again") }
    func edit(_ userBlockID: String, newText: String) {
        log.replaceUserText(userBlockID, with: newText)
        log.truncate(after: userBlockID)
        answer("the answer to the edit")
    }
}

/// Sending brings the end of the chat into view; nothing else moves a reader who scrolled up.
@MainActor
@Suite struct SendScrollTests {
    private func window(_ host: SendingHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        settle(window)
        return window
    }

    private func settle(_ window: TestWindow) { for _ in 0..<5 { window.tick() } }

    private func scrollUp(_ window: TestWindow, by points: Float = 900) throws {
        try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: points)
        settle(window)
    }

    /// Whether the words are on screen above the message box.
    private func seen(_ window: TestWindow, _ words: String) throws -> Bool {
        let box = try window.element(identifier: "composer-box").frame.minY.value
        return try window.elements(where: { $0.label == words || $0.value == words }).contains {
            $0.visibleFrame.size.height.value > 0 && $0.frame.maxY.value <= box
        }
    }

    private func type(_ text: String, _ window: TestWindow) throws {
        try window.typeText(text, into: window.element(identifier: "composer"))
        settle(window)
    }

    @Test func returnAndTheSendButtonBringTheEndIntoViewAndTheReplyIsFollowed() throws {
        let host = SendingHost()
        let window = try window(host)
        var last = "old reply 11, long enough to be a line of its own."
        for button in [false, true] {
            try type("new words \(button)", window)
            try scrollUp(window)
            #expect(try !seen(window, last), "scrolled")
            if button { try window.click(window.element(identifier: "send")) } else { window.typeKey(.return) }
            settle(window)
            #expect(try seen(window, "the answer to new words \(button)"))
            // Following again.
            for i in 0..<14 {
                host.log.applyPiece("\n\nparagraph \(button) \(i)")
                window.tick()
            }
            settle(window)
            last = "paragraph \(button) 13"
            #expect(try seen(window, last))
        }
    }

    @Test func aQueuedMessageIsBroughtIntoView() throws {
        let host = SendingHost()
        host.isGenerating = true
        let window = try window(host)
        try type("wait your turn", window)
        try scrollUp(window)
        window.typeKey(.return)
        settle(window)
        #expect(try seen(window, "wait your turn"))
    }

    @Test func answerAgainAndAnEditedMessageBringTheEndIntoView() throws {
        let host = SendingHost()
        let window = try window(host)
        // Up, with Answer again still in view.
        try scrollUp(window, by: 20)
        try window.click(window.element(identifier: "rerun"))
        settle(window)
        #expect(try seen(window, "answered again"))
        try scrollUp(window)
        // The edit button shows only under the pointer: the editor is opened as it opens it.
        let shown = try window.elements { $0.identifier?.hasPrefix("block-u") == true && $0.visibleFrame.size.height.value > 0 }
        let id = try #require(shown.first?.identifier).dropFirst("block-".count)
        host.ui.editingID = String(id)
        settle(window)
        // A long message above, so that the new reply starts below the edge.
        host.ui.editDraft = String(repeating: "much longer words for the edited message ", count: 60)
        settle(window)
        try window.click(window.element(identifier: "edit-save-\(id)"))
        settle(window)
        #expect(try seen(window, "the answer to the edit"))
    }

    @Test func aStreamedReplyAndAQueuedMessageGoingOutLeaveAReaderWhereTheyAre() throws {
        let host = SendingHost()
        let window = try window(host)
        try scrollUp(window)
        let first = try #require(try window.elements {
            ($0.value ?? $0.label)?.hasPrefix("old message") == true && $0.visibleFrame.size.height.value > 0
        }.first)
        let words = first.value ?? first.label ?? ""
        let y = first.frame.minY.value
        host.log.appendUser("sent by itself")
        host.log.beginReply(modelName: "m")
        for i in 0..<20 {
            host.log.applyPiece("\n\nparagraph \(i)")
            window.tick()
        }
        settle(window)
        let after = try window.elements { ($0.value ?? $0.label) == words }.first
        #expect(after?.frame.minY.value == y)
    }
}
