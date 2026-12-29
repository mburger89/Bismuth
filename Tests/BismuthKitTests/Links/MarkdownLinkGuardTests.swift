import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUIMarkdown
import MetalUITesting
import Testing

/// Where a click on a link in drawn Markdown may go.
@MainActor
@Suite struct MarkdownLinkGuardTests {
    /// What the opener was told to refuse.
    private final class Refusals {
        var urls: [String] = []
    }

    nonisolated static let places = ["reply", "list", "quote", "table", "summary", "notes"]

    /// `link` as it stands in each place Bismuth draws Markdown.
    private static func markdown(_ place: String, _ link: String) -> String {
        switch place {
        case "list": "- one\n- \(link)"
        case "quote": "> \(link)"
        case "table": "| a |\n| - |\n| \(link) |"
        default: link
        }
    }

    private static func window(_ content: @escaping @MainActor () -> some ElementGroup) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { content() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        for _ in 0..<4 { window.tick() }
        return window
    }

    private static func record(_ opener: LinkOpener, in refusals: Refusals) {
        opener.refuse = { refusals.urls.append($0.absoluteString) }
    }

    private static func reply(_ text: String, refusals: Refusals) -> StubHost {
        let host = StubHost()
        host.log.appendUser("go")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece(text)
        record(host.ui.linkOpener, in: refusals)
        return host
    }

    /// Clicks the link in `place`; returns what the window was asked to open and what was refused.
    private func click(_ place: String, address: String) throws -> (opened: [String], refused: [String]) {
        let text = Self.markdown(place, "see [open me](\(address))")
        let refusals = Refusals()
        let window: TestWindow
        if place == "notes" {
            let model = UpdateModel()
            model.notes = text
            model.showingNotes = true
            let opener = LinkOpener()
            Self.record(opener, in: refusals)
            window = try Self.window { UpdateNotesOverlay(model: model, opener: opener) }
        } else if place == "summary" {
            let host = StubHost()
            let record = CompactionRecord(summary: text, summarySkipped: false, covered: [], clipped: [], coveredSteps: 0,
                                          trigger: .manual, modelName: "m", at: Date())
            host.log = ChatLog(blocks: [.user(id: "u1", text: "go")])
            host.ui.summariesShown = [host.log.appendCompaction(record)]
            Self.record(host.ui.linkOpener, in: refusals)
            window = try Self.window { ChatColumn(host: host).equatable() }
        } else {
            let host = Self.reply(text, refusals: refusals)
            window = try Self.window { ChatColumn(host: host).equatable() }
        }
        try window.click(window.element(label: "open me"))
        window.tick()
        return (window.platformWindow.openedURLs, refusals.urls)
    }

    @Test(arguments: places) func onlyWebAndMailLeaveAReply(place: String) throws {
        let file = try click(place, address: "file:///tmp/x.command")
        #expect(file.opened == [])
        #expect(file.refused == ["file:///tmp/x.command"])
        let page = try click(place, address: "https://a.example/x")
        #expect(page.opened == ["https://a.example/x"])
        #expect(page.refused == [])
    }

    @Test(arguments: ["http://a.example", "https://a.example/x", "HTTPS://a.example", "mailto:a@b.example"])
    func allowed(address: String) throws {
        let url = try #require(URL(string: address))
        #expect(SafeLink.opens(url) == url)
    }

    @Test(arguments: ["file:///x", "FILE:///x", "file://server/x", "javascript:1", "x-app://y", "ftp://a.example",
                      "tel:1", "https:///x", "https:x", "mailto:", "a/b.swift"])
    func refused(address: String) throws {
        #expect(SafeLink.opens(try #require(URL(string: address))) == nil)
    }

    @Test func thePageButtonOpensOnlyPages() throws {
        let ui = ChatUIState()
        let refusals = Refusals()
        var opened: [String] = []
        ui.linkOpener.openPage = { opened.append($0.absoluteString) }
        Self.record(ui.linkOpener, in: refusals)
        let others = ["file:///tmp/x.command", "x-app://y", "mailto:a@b.example"]
        for address in ["https://a.example/x", "http://a.example"] + others {
            ui.openURL(try #require(URL(string: address)))
        }
        #expect(opened == ["https://a.example/x", "http://a.example"])
        #expect(refusals.urls == others)
    }

    /// Ways of writing a link; each one gives MetalUI a link run.
    nonisolated static let forms = [
        "[a](file:///tmp/x)", "[a](<file:///tmp/x y>)", "<file:///tmp/x>", "<x-app://y>", "<HTTPS://a.example>",
        "see https://a.example now", "see HTTPS://A.EXAMPLE now", "see ftp://a.example now", "see www.a.example now",
        "write someone@b.example now", "<someone@b.example>", "<mailto:someone@b.example>",
        "write someone&#64;b.example now", "write someone\\@b.example now",
        "[a][1]\n\n[1]: https://a.example", "[a](file:///x \"title\")", "[a](file:///x 'title')",
        "[a](file:///x (title))", "[a](FILE:///x)", "[a](file:%2F%2F%2Fx)", "[a](&#102;ile:///x)", "[a](javascript&#58;1)",
        "[a](x.command)", "[a](//server/x)", "[a](\nfile:///x)", "*[a](file:///x)*", "**[a](file:///x)**",
        "~~[a](file:///x)~~", "# [a](file:///x)", "[a](file:///x)\n===", "- [a](file:///x)", "1. [a](file:///x)",
        "> [a](file:///x)", "> - > [a](file:///x)", "| [a](file:///x) |\n| - |", "| h |\n| - |\n| [a](file:///x) |",
        "[`a`](file:///x)", "[![a](https://a.example/i.png)](file:///x)"
    ]

    /// MetalUI makes no link of a scheme written with `%`, so there is nothing to click.
    @Test func aPercentWrittenSchemeIsNoLink() throws {
        let host = Self.reply("see [a](%66ile:///x)", refusals: Refusals())
        let window = try Self.window { ChatColumn(host: host).equatable() }
        #expect(try window.elements(role: .link).isEmpty)
    }

    /// The guard costs a rebuild every frame, so plain text and code go without it.
    @Test(arguments: [("plain words. And more: 1/2", false), ("```\n[a](file:///x) <b> @c\n```", false), ("---", false),
                      ("see WWW.a.example", true), ("> - a@b.example", true), ("| a |\n| - |\n| <x> |", true)])
    func onlyWhereALinkMayBe(source: String, guarded: Bool) throws {
        let blocks = MarkdownDocument(parsing: source).blocks
        #expect(blocks.contains(where: SafeLink.mayHoldLink) == guarded)
    }

    /// Every link MetalUI makes is asked about before it opens: with an opener that allows nothing, nothing opens.
    @Test(arguments: forms) func everyLinkIsGuarded(form: String) throws {
        let refusals = Refusals()
        let host = Self.reply(form, refusals: refusals)
        host.ui.linkOpener.decide = { _ in nil }
        let window = try Self.window { ChatColumn(host: host).equatable() }
        let links = try window.elements(role: .link)
        #expect(!links.isEmpty, "no link in \(form)")
        for link in links { try window.click(link) }
        window.tick()
        #expect(window.platformWindow.openedURLs == [])
        #expect(refusals.urls.count == links.count, "\(refusals.urls)")
    }
}
