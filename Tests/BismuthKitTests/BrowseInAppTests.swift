import BismuthBrowse
@testable import BismuthCore
@testable import BismuthKit
import CoreGraphics
import Foundation
import ImageIO
import MetalUI
import MetalUITesting
import Testing
import UniformTypeIdentifiers

/// Opens when told to; callers wait until then.
private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// A web tool that answers with a fixed output, after an optional hook.
private final class StubWebTool: BismuthTool, @unchecked Sendable {
    let spec = ToolSpec(name: "web_open", description: "stub", parameters: .object(["type": .string("object")]),
                        isReadOnly: true, group: .web)
    let output: ToolOutput
    var hook: (@Sendable (ToolContext) async -> Void)?

    init(output: ToolOutput) { self.output = output }

    func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        await hook?(context)
        return output
    }
}

/// A solid 10 x 10 JPEG.
private func tinyJPEG() -> Data {
    let space = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(data: nil, width: 10, height: 10, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

private func openCall(_ url: String = "https://example.com/") throws -> String {
    let data = try JSONSerialization.data(withJSONObject: ["name": "web_open", "arguments": ["url": url]])
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

@MainActor
@Suite struct BrowseInAppTests {
    private func present(_ window: TestWindow, id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    private func records(_ session: ChatSession) -> [(id: String, record: ToolBlockRecord)] {
        session.log.blocks.compactMap { if case .tool(let id, let r) = $0 { (id, r) } else { nil } }
    }

    /// A fixture whose model calls `web_open` once and then answers.
    private func rig(_ tool: StubWebTool) async throws -> (f: AppFixture, session: ChatSession) {
        let f = try AppFixture(script: ["replies": [[openCall()], ["done"]], "delayMs": 1],
                               tools: ToolRegistry(tools: [tool]))
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.permissionLevel = .trusted
            return (f, session)
        } catch {
            await f.tearDown()
            throw error
        }
    }

    private func chatWindow(_ session: ChatSession) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: session).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    @Test func registryBuildCreatesNoBrowser() async throws {
        try await withFixture { f in
            await f.app.start()
            #expect(HiddenBrowser.liveInstances == 0)
            let names = f.app.tools.specs.map(\.name)
            #expect(["web_search", "web_open", "web_read", "web_follow", "web_back"].allSatisfy(names.contains))
            await f.app.select(model: try f.model(AppFixture.small))
            await f.send("hello")
            #expect(HiddenBrowser.liveInstances == 0)
        }
    }

    @Test func snapshotSavedAndShown() async throws {
        let tool = StubWebTool(output: ToolOutput(text: "page text", url: "https://example.com/", snapshot: tinyJPEG()))
        let (f, session) = try await rig(tool)
        let window = try chatWindow(session)
        session.send("open it")
        _ = await waitUntil { !session.isGenerating }
        await f.app.flushSaves()
        let (id, record) = try #require(records(session).first)
        let file = try #require(record.snapshotFile)
        let folder = f.root.appendingPathComponent("data/Snapshots/\(session.id.uuidString)")
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(file).path))
        let saved = try await f.chats.load(session.id)
        #expect(saved.blocks.contains { if case .tool(_, let r) = $0 { r.snapshotFile == file } else { false } })
        // The block stays collapsed: the thumbnail shows under the header all the same, the button in the opened step.
        try await window.runUntil { present(window, id: "snapshot-\(id)") }
        #expect(!present(window, id: "open-in-safari-\(id)"))
        #expect(!present(window, id: "tool-result-\(id)"), "the result text stays in the expanded body")
        // The decode lands off the main actor; the placeholder gives way to the image, and a click opens the sheet.
        try await window.runUntil { (try? window.element(label: "Page snapshot")) != nil }
        var opened: [URL] = []
        session.ui.openURL = { opened.append($0) }
        try window.click(window.element(identifier: "snapshot-\(id)"))
        try await window.runUntil { present(window, id: "snapshot-url-\(id)") }
        try window.click(window.element(identifier: "sheet-open-in-safari-\(id)"))
        #expect(opened == [URL(string: "https://example.com/")!])
        window.typeKey(.escape)
        try await window.runUntil { !present(window, id: "snapshot-url-\(id)") }
        #expect(session.ui.snapshotSheet == nil)
        await f.tearDown()
    }

    @Test func deletingChatDeletesSnapshots() async throws {
        let tool = StubWebTool(output: ToolOutput(text: "page text", url: "https://example.com/", snapshot: tinyJPEG()))
        let (f, session) = try await rig(tool)
        session.send("open it")
        _ = await waitUntil { !session.isGenerating }
        await f.app.flushSaves()
        let chatID = session.id
        let folder = f.root.appendingPathComponent("data/Snapshots/\(chatID.uuidString)")
        #expect(FileManager.default.fileExists(atPath: folder.path))
        await f.app.delete(chatID)
        #expect(await waitUntil { !FileManager.default.fileExists(atPath: folder.path) })
        await f.tearDown()
    }

    @Test func blockedBlockOffersOpenInSafari() async throws {
        let tool = StubWebTool(output: ToolOutput(text: "blocked: captcha (https://example.com/)", url: "https://example.com/",
                                                  blockedReason: "captcha"))
        let (f, session) = try await rig(tool)
        let window = try chatWindow(session)
        session.send("open it")
        _ = await waitUntil { !session.isGenerating }
        let (id, record) = try #require(records(session).first)
        #expect(record.status == .blocked)
        try await window.runUntil { present(window, id: "block-header-\(id)") }
        #expect(!present(window, id: "snapshot-\(id)"))
        try window.click(window.element(identifier: "block-header-\(id)"))
        try await window.runUntil { present(window, id: "open-in-safari-\(id)") }
        await f.tearDown()
    }

    @Test func secondChatShowsWaitingForBrowser() async throws {
        let tool = StubWebTool(output: ToolOutput(text: "page text", url: "https://example.com/"))
        let (f, session) = try await rig(tool)
        let queued = Gate(), granted = Gate()
        let app = f.app
        tool.hook = { context in
            await MainActor.run { app.browseSession.onWait?(context.chatID) }
            await queued.wait()
            await MainActor.run { app.browseSession.onGranted?(context.chatID) }
            await granted.wait()
        }
        session.send("open it")
        #expect(await waitUntil { records(session).first?.record.status == .waitingForBrowser })
        await queued.open()
        #expect(await waitUntil { records(session).first?.record.status == .running })
        await granted.open()
        #expect(await waitUntil { !session.isGenerating })
        #expect(records(session).first?.record.status == .done)
        await f.tearDown()
    }

    @Test func levelChangeInSettingsReachesTheChatMenu() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let window = try TestWindow(size: Size(width: Pixels(1000), height: Pixels(700))) { rootView(app: f.app) }
            window.tick()
            window.tick()
            try await window.runUntil { present(window, id: "permission-level") }
            #expect(!present(window, id: "full-access-badge"))
            f.app.updatePermissions { $0.level = .fullAccess }
            try await window.runUntil { present(window, id: "full-access-badge") }
            try window.click(window.element(identifier: "permission-level"))
            try window.chooseMenuItem("Use default (Full access)")
        }
    }

    @Test func clearBrowserDataIsAvailable() async throws {
        try await withFixture { f in
            #expect(f.app.clearBrowserData != nil)
        }
    }
}
