import AppKit
@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Pictures in answers, through the whole transcript: the Markdown hook (`MarkdownImageProvider`) draws the card.
/// No network: a fake fetcher, or the real loader on a local file.
@MainActor
@Suite struct AnswerImageWiringTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-answerwire-\(UUID().uuidString)")
    static let address = "https://img.test/cat.png"
    static let markdown = "![a cat](\(address))"

    func picture(named name: String = "cat.png") throws -> AnswerImage {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try rep.representation(using: .png, properties: [:])!.write(to: url)
        return AnswerImage(file: url, mime: "image/png")
    }

    func host(_ fetcher: any AnswerImageFetching, auto: Bool = false, network: Bool = true, readable: [String] = []) -> StubHost {
        let host = StubHost()
        var settings = PermissionSettings.defaults(home: dir)
        settings.autoLoadImages = auto
        settings.scopes.network = network
        settings.scopes.readable = readable
        host.ui.answerImages.configure(loader: fetcher, settings: { settings })
        return host
    }

    func window(_ host: StubHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick(); window.tick()
        return window
    }

    func has(_ w: TestWindow, id: String) -> Bool { (try? w.element(identifier: id)) != nil }
    func has(_ w: TestWindow, label: String) -> Bool { (try? w.element(label: label)) != nil }

    @Test func anAnswerPictureIsACardWithLoadImage() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher()
        let host = host(fetcher)
        host.log.appendUser("show me")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("Here it is:\n\n\(Self.markdown)\n")
        let w = try window(host)
        #expect(has(w, id: "answer-image-load"))
        #expect(has(w, label: "Load image"))
        #expect(!has(w, label: "a cat\n"))
        #expect(fetcher.loads.isEmpty)
    }

    @Test func clickLoadsAndStreamingKeepsThePicture() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher()
        fetcher.results = [.success(try picture())]
        let host = host(fetcher)
        host.log.appendUser("show me")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("Here it is:\n\n\(Self.markdown)\n\n")
        let w = try window(host)
        try w.click(w.element(identifier: "answer-image-load"))
        try await w.runUntil { has(w, id: "answer-image-loaded") }
        #expect(fetcher.loads.count == 1)
        for piece in ["More text", " follows", " the picture.\n\nAnd a second paragraph."] {
            host.log.applyPiece(piece)
            w.tick(); w.tick()
            #expect(has(w, id: "answer-image-loaded"), "after \(piece)")
            #expect(!has(w, id: "answer-image-load"))
        }
        #expect(has(w, label: "And a second paragraph."))
        #expect(host.ui.answerImages.loadsStarted == 1)
        #expect(fetcher.loads.count == 1)
    }

    @Test func aUserMessageKeepsTheText() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = host(FakeFetcher())
        host.log.appendUser(Self.markdown)
        let w = try window(host)
        #expect(!has(w, id: "answer-image-load"))
        #expect(has(w, label: Self.markdown))
    }

    @Test func aThinkingBlockKeepsTheText() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = host(FakeFetcher())
        host.log.appendUser("q")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("<think>\(Self.markdown)")
        let w = try window(host)
        #expect(!has(w, id: "answer-image-load"))
        #expect(has(w, label: Self.markdown))
    }

    @Test func autoLoadsWithTheSettingAndTheNetwork() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher()
        fetcher.results = [.success(try picture())]
        let host = host(fetcher, auto: true, network: true)
        host.log.appendUser("show me")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece(Self.markdown)
        let w = try window(host)
        try await w.runUntil { has(w, id: "answer-image-loaded") }
        #expect(fetcher.loads.count == 1)
    }

    @Test func aLocalFileInTheReadableFoldersShowsWithoutAClick() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let pic = try picture()
        let root = dir.appendingPathComponent("attachments")
        let loader = AnswerImageLoader(store: AttachmentStore(root: root), home: dir, dataDirectory: dir.appendingPathComponent("data"),
                                       resolveHosts: false)
        let host = host(loader, readable: [dir.path])
        host.log.appendUser("show me")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("![local](file://\(pic.file.path))")
        let w = try window(host)
        try await w.runUntil { has(w, id: "answer-image-loaded") }
        #expect(!has(w, id: "answer-image-load"))
    }

    /// A reply without pictures costs what it did before the hook; pinned loosely, measured in the report.
    @Test func aReplyWithoutPicturesCostsWhatItDidBeforeTheHook() throws {
        let host = StubHost()
        host.log.appendUser("hi")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("First paragraph of text.\n\nSecond paragraph, longer, with `code` and **bold**.\n\n")
        host.isGenerating = true
        let w = try window(host)
        // The first frame drawn after a chat's opening builds is a dear one. Draw it here: it is no streamed word, and the
        // window's two ticks don't draw it when the chat has nothing left to settle.
        w.resize(to: Size(width: Pixels(800), height: Pixels(600)))
        var costs: [Int] = []
        for token in ["A", "nother", " streamed", " line", " of", " words"] {
            host.log.applyPiece(token)
            w.tick()
            costs.append(w.lastFrameWork.elementRequests)
        }
        print("ANSWERIMAGE streaming element requests per frame: \(costs)")
        // Measured with bubbles: [42, 35, 26, 26, 26, 26]: the two warm-up frames carry the message box
        // with its field and round button. One request a bubble is the layout that keeps it to its share of the chat.
        #expect(costs.allSatisfy { $0 <= Self.firstFramesBudget }, "\(costs)")
        #expect(costs.dropFirst(2).allSatisfy { $0 <= Self.laterFrameBudget }, "\(costs)")
    }

    static let firstFramesBudget = 42
    static let laterFrameBudget = 26
}
