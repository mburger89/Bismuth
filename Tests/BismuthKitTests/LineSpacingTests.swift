import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Text of several lines stands on the line pitch of the drawings; a single line is as high as it was.
@MainActor
@Suite struct LineSpacingTests {
    private func window(width: Float = 800, _ host: StubHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(700))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    private func height(_ window: TestWindow, id: String) throws -> Float {
        try window.element(identifier: id).frame.size.height.value
    }

    private func height(_ window: TestWindow, text: String) throws -> Float {
        try window.element(label: text).frame.size.height.value
    }

    @Test func myBubble() throws {
        let host = StubHost()
        let one = host.log.appendUser("one")
        let two = host.log.appendUser("one\ntwo")
        let window = try window(host)
        #expect(try height(window, id: "bubble-\(one)") == 37)
        #expect(try height(window, id: "bubble-\(two)") == 37 + 22)
    }

    @Test func aReplyBubble() throws {
        func reply(_ text: String) throws -> Float {
            let host = StubHost()
            host.log.appendUser("q")
            host.log.beginReply(modelName: "m")
            host.log.applyPiece(text)
            host.log.finishReply(nil)
            let id = try #require(host.log.blocks.last?.id)
            return try height(try window(host), id: "block-\(id)")
        }
        let one = try reply("one")
        #expect(try reply("one  \ntwo") == one + 22)
        // A list item's lines too.
        #expect(try reply("- one  \n  two") == reply("- one") + 22)
    }

    @Test func codeInAReply() throws {
        func reply(_ text: String) throws -> Float {
            let host = StubHost()
            host.log.appendUser("q")
            host.log.beginReply(modelName: "m")
            host.log.applyPiece(text)
            host.log.finishReply(nil)
            let id = try #require(host.log.blocks.last?.id)
            return try height(try window(host), id: "block-\(id)")
        }
        #expect(try reply("```\na\nb\n```") == reply("```\na\n```") + 18)
    }

    /// The drawings have no table cell of two lines, and a table's rows stay as they were.
    @Test func aTableKeepsItsRows() throws {
        let host = StubHost()
        host.log.appendUser("q")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("| a |\n|---|\n| b<br>c |\n| d |")
        host.log.finishReply(nil)
        let window = try window(host)
        #expect(try height(window, text: "d") == 16)
    }

    @Test func thinking() throws {
        let window = try TestWindow(size: Size(width: Pixels(600), height: Pixels(300))) {
            VStack(spacing: 0) {
                ThinkingRow(id: "t", text: "one\ntwo", closed: false, setClosed: { _ in })
            }
        }
        window.tick()
        #expect(try height(window, text: "one\ntwo") == 20 + 16)
    }

    @Test func aNotice() throws {
        let window = try TestWindow(size: Size(width: Pixels(600), height: Pixels(300))) {
            VStack(spacing: 0) { NoticeRow(id: "n", kind: .error, text: "one\ntwo") }
        }
        window.tick()
        #expect(try height(window, text: "one\ntwo") == 17 + 15)
    }

    @Test func theLimitBubble() throws {
        let window = try TestWindow(size: Size(width: Pixels(600), height: Pixels(300))) {
            VStack(spacing: 0) {
                LimitBubble(notice: LimitNotice(noticeID: "n", title: "one\ntwo", detail: "three\nfour"))
            }
        }
        window.tick()
        // Padding, the title's two lines of 22, the gap, the detail's two of 19.
        #expect(try height(window, id: "block-n") == 12 + (22 + 17) + 6 + (19 + 16) + 12)
    }

    @Test func aQueuedMessage() throws {
        let host = StubHost()
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(300))) {
            VStack(spacing: 0) {
                QueuedRow(item: QueuedMessage(id: "q", text: "one\ntwo", images: [], state: .queued, holder: .window), generating: true, offersSteer: false, host: host)
            }
        }
        window.tick()
        #expect(try height(window, id: "queue-text-q") == 37 + 22)
    }

    @Test func aRunningStepAndAQuestion() throws {
        let host = StubHost()
        host.log.appendUser("q")
        host.log.beginReply(modelName: "m")
        let done = host.log.appendToolCall(ToolCall(id: "a", name: "run_shell", arguments: ["command": .string("x\ny")]))
        host.log.updateTool(done) { $0.status = .done; $0.result = "r1\nr2" }
        host.ui.overrides[done] = false
        let window = try window(host)
        // Code on 18, its output on 19.
        #expect(try height(window, id: "tool-arguments-\(done)") == 18 + 15)
        #expect(try height(window, id: "tool-result-\(done)") == 19 + 15)

        let asking = StubHost()
        asking.log.appendUser("q")
        asking.log.beginReply(modelName: "m")
        let id = asking.log.appendToolCall(ToolCall(id: "b", name: "run_shell", arguments: ["command": .string("x\ny")]))
        asking.log.updateTool(id) { $0.status = .awaitingApproval }
        let second = try self.window(asking)
        #expect(try height(second, id: "tool-arguments-\(id)") == 18 + 15)
    }

    @Test func theModelPanelsNotes() async throws {
        try await withFixture(withModels: false) { f in
            try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("model.gguf"), name: "Some Model", architecture: "llama")
            await f.app.refreshModels()
            let model = try f.model("Some Model")
            let window = try TestWindow(size: Size(width: Pixels(360), height: Pixels(900))) {
                VStack { ModelSettingsView(app: f.app, model: model, onClose: {}) }
            }
            window.tick()
            window.tick()
            let note = "Context length and KV cache apply the next time the model loads. Choose the model again to reload it."
            #expect(try height(window, text: note) == 16 + 15)
        }
    }

    @Test func settingsWords() async throws {
        try await withFixture(withModels: false) { f in
            let window = try TestWindow(size: Size(width: Pixels(420), height: Pixels(1800))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            try await window.runUntil { (try? window.element(identifier: "deny-list-show")) != nil }
            try window.click(window.element(identifier: "deny-list-show"))
            window.tick()
            let lines = try height(window, text: PermissionsSettingsView.neverReachableNote)
            // Two or three lines of 12 pt text on 17.
            #expect(lines == 17 + 15 || lines == 2 * 17 + 15, "\(lines)")
        }
    }

    @Test func aLongChatOfSeveralLinesOpensAtItsEndAndFollows() async throws {
        let host = StubHost()
        for i in 0..<60 { host.log.appendUser("message \(i)\nsecond line") }
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        host.log.applyPiece("start")
        let window = try window(host)
        func settle() async throws {
            for _ in 0..<6 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
        }
        func inView(_ label: String) -> Bool {
            guard let frame = try? window.element(label: label).frame else { return false }
            return frame.minY.value >= 0 && frame.maxY.value <= 700
        }
        try await settle()
        #expect(inView("start"))
        for i in 0..<20 {
            host.log.applyPiece("  \nline \(i)")
            window.tick()
        }
        try await settle()
        let id = try #require(host.log.blocks.last?.id)
        #expect(try window.element(identifier: "block-\(id)").frame.maxY.value <= 700)
    }

    @Test func theMessageBox() throws {
        let host = StubHost()
        host.ui.composer.host = host
        let window = try window(host)
        let one = try height(window, id: "composer")
        host.ui.composer.replaceDraft("one\ntwo", caret: 0)
        window.tick()
        window.tick()
        let two = try height(window, id: "composer")
        // Drawn on 20 pt. A `TextField` ignores `lineSpacing`, in SwiftUI too, so its lines keep the font's own 17.
        #expect(two == one + 17)
    }
}
