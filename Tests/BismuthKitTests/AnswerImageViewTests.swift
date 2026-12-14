import AppKit
@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

/// A loader that never touches the network or disk beyond a prepared picture file.
final class FakeFetcher: AnswerImageFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var _loads: [AnswerImageAddress] = []
    private var _scopes: [Scopes] = []
    var results: [Result<AnswerImage, AnswerImageError>] = []
    var cache: [URL: AnswerImage] = [:]
    var loads: [AnswerImageAddress] { lock.withLock { _loads } }

    func cached(_ url: URL, chatID: UUID) -> AnswerImage? { cache[url] }

    func load(_ address: AnswerImageAddress, chatID: UUID, scopes: Scopes) async throws -> AnswerImage {
        let next: Result<AnswerImage, AnswerImageError> = lock.withLock {
            _loads.append(address)
            return results.isEmpty ? .failure(.failed) : (results.count > 1 ? results.removeFirst() : results[0])
        }
        return try next.get()
    }
}

@MainActor @Observable final class Parent { var tick = 0 }

@MainActor
@Suite struct AnswerImageViewTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-answerview-\(UUID().uuidString)")
    let chat = UUID()
    static let address = "https://img.test/cat.png"

    func picture() throws -> AnswerImage {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("cat.png")
        // 8x8 PNG made with AppKit.
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try rep.representation(using: .png, properties: [:])!.write(to: url)
        return AnswerImage(file: url, mime: "image/png")
    }

    func setup(_ fetcher: FakeFetcher, auto: Bool = false, network: Bool = true,
               readable: [String] = []) -> ChatUIState {
        let ui = ChatUIState()
        var settings = PermissionSettings.defaults(home: dir)
        settings.autoLoadImages = auto
        settings.scopes.network = network
        settings.scopes.readable = readable
        ui.answerImages.configure(loader: fetcher, settings: { settings })
        return ui
    }

    func window(_ ui: ChatUIState, address: String = address, alt: String = "A cat",
                parent: Parent? = nil) throws -> TestWindow {
        let chat = chat
        let window = try TestWindow(size: Size(width: Pixels(600), height: Pixels(700))) {
            VStack(alignment: .leading, spacing: 0) {
                if let parent { Text(verbatim: "tick \(parent.tick)") }
                AnswerImageView(url: address, alt: alt, title: "", chatID: chat, ui: ui)
            }
        }
        window.tick()
        window.tick()
        return window
    }

    func has(_ w: TestWindow, id: String) -> Bool { (try? w.element(identifier: id)) != nil }
    func has(_ w: TestWindow, label: String) -> Bool { (try? w.element(label: label)) != nil }

    @Test func webPictureStartsAsACardAndFetchesNothing() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher()
        let w = try window(setup(fetcher))
        #expect(has(w, label: "A cat"))
        #expect(has(w, label: "img.test"))
        #expect(has(w, id: "answer-image-load"))
        #expect(fetcher.loads.isEmpty)
    }

    @Test func emptyAltSaysPicture() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = try window(setup(FakeFetcher()), alt: "  ")
        #expect(has(w, label: "Picture"))
        #expect(AnswerImageView.heading(alt: "") == "Picture")
    }

    @Test func clickLoadsThePicture() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher()
        fetcher.results = [.success(try picture())]
        let w = try window(setup(fetcher))
        try w.click(w.element(identifier: "answer-image-load"))
        try await w.runUntil { has(w, id: "answer-image-loaded") }
        #expect(fetcher.loads.count == 1)
        #expect(!has(w, id: "answer-image-load"))
    }

    @Test func failureShowsReasonAndTryAgainWorks() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher()
        let good = try picture()
        fetcher.results = [.failure(.timedOut), .success(good)]
        let w = try window(setup(fetcher))
        try w.click(w.element(identifier: "answer-image-load"))
        try await w.runUntil { has(w, id: "answer-image-retry") }
        #expect(has(w, label: "The picture didn\u{2019}t load in time."))
        try w.click(w.element(identifier: "answer-image-retry"))
        try await w.runUntil { has(w, id: "answer-image-loaded") }
        #expect(fetcher.loads.count == 2)
    }

    @Test func refusalsHaveNoTryAgain() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher()
        fetcher.results = [.failure(.localNetwork)]
        let w = try window(setup(fetcher))
        try w.click(w.element(identifier: "answer-image-load"))
        try await w.runUntil { has(w, label: "This address is on your local network.") }
        #expect(!has(w, id: "answer-image-retry"))
    }

    @Test func autoLoadNeedsTheSettingAndTheNetworkSwitch() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = try picture()
        let on = FakeFetcher(); on.results = [.success(good)]
        let w = try window(setup(on, auto: true, network: true))
        try await w.runUntil { has(w, id: "answer-image-loaded") }
        #expect(on.loads.count == 1)

        for (auto, network) in [(false, true), (true, false), (false, false)] {
            let fetcher = FakeFetcher(); fetcher.results = [.success(good)]
            let w = try window(setup(fetcher, auto: auto, network: network))
            try await Task.sleep(for: .milliseconds(50))
            w.tick()
            #expect(has(w, id: "answer-image-load"), "auto \(auto), network \(network)")
            #expect(fetcher.loads.isEmpty)
            // A click always works.
            try w.click(w.element(identifier: "answer-image-load"))
            try await w.runUntil { has(w, id: "answer-image-loaded") }
        }
    }

    @Test func aSavedCopyShowsWithoutAClickOrTheNetwork() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher()
        let good = try picture()
        fetcher.cache[URL(string: Self.address)!] = good
        fetcher.results = [.success(good)]
        let w = try window(setup(fetcher, auto: false, network: false))
        try await w.runUntil { has(w, id: "answer-image-loaded") }
    }

    @Test func localAndInlinePicturesShowAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = try picture()
        let fetcher = FakeFetcher(); fetcher.results = [.success(good)]
        let w = try window(setup(fetcher), address: good.file.path)
        try await w.runUntil { has(w, id: "answer-image-loaded") }
        #expect(!has(w, id: "answer-image-load"))
        let data = try Data(contentsOf: good.file).base64EncodedString()
        let inline = FakeFetcher(); inline.results = [.success(good)]
        let w2 = try window(setup(inline), address: "data:image/png;base64,\(data)")
        try await w2.runUntil { has(w2, id: "answer-image-loaded") }
    }

    @Test func outsideTheReadableFoldersSaysSo() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher(); fetcher.results = [.failure(.outsideFolders)]
        let w = try window(setup(fetcher), address: "/etc/hosts.png")
        try await w.runUntil { has(w, label: "This picture is outside the folders Bismuth may read.") }
        #expect(!has(w, id: "answer-image-retry") && !has(w, id: "answer-image-load"))
    }

    @Test func stateSurvivesParentRedrawsAndANewView() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher(); fetcher.results = [.success(try picture())]
        let ui = setup(fetcher)
        let parent = Parent()
        let w = try window(ui, parent: parent)
        try w.click(w.element(identifier: "answer-image-load"))
        try await w.runUntil { has(w, id: "answer-image-loaded") }
        for _ in 0..<5 { parent.tick += 1; w.tick() }
        #expect(has(w, id: "answer-image-loaded"))
        // A fresh view over the same chat state (a rebuilt answer) shows it with no new fetch.
        let again = try window(ui)
        try await again.runUntil { has(again, id: "answer-image-loaded") }
        #expect(fetcher.loads.count == 1)
    }

    @Test func menuActions() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = try picture()
        let board = NSPasteboard(name: NSPasteboard.Name("bismuth-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        AnswerImageActions.copy(good.file, to: board)
        #expect(board.canReadObject(forClasses: [NSImage.self], options: nil))
        let ui = ChatUIState()
        _ = ui
        func loaded(_ web: String?) -> AnswerImages.Loaded {
            AnswerImages.Loaded(bitmap: ImageBitmap(width: 1, height: 1, rgba: [0, 0, 0, 0]), file: good.file,
                                mime: "image/png", webURL: web.flatMap { URL(string: $0) })
        }
        #expect(AnswerImageActions.suggestedName(loaded("https://img.test/a/cat.png")) == "cat.png")
        #expect(AnswerImageActions.suggestedName(loaded("https://img.test/a/")) == "picture.png")
        #expect(AnswerImageActions.suggestedName(loaded(nil)) == "cat.png")
    }

    // MARK: cleanup

    @Test func chatDeletionAndLaunchSweepTreatSavedPicturesLikeAttachments() async throws {
        try await withFixture { f in
            let store = f.app.attachmentStore
            let savedID = UUID(), orphanID = UUID()
            var files: [UUID: URL] = [:]
            for id in [savedID, orphanID] {
                files[id] = try store.saveAnswerImage(Data("x".utf8), key: Self.address, ext: "png", chatID: id)
            }
            try await f.chats.save(ChatRecord(id: savedID, title: "Saved", createdAt: Date(), updatedAt: Date(),
                                              blocks: [StoredBlock(.user(id: "u", text: "hi"))]))
            await f.app.sweepOrphanAttachments(recentWindow: -1)
            #expect(FileManager.default.fileExists(atPath: files[savedID]!.path), "a saved chat keeps its pictures")
            #expect(!FileManager.default.fileExists(atPath: files[orphanID]!.path))
            await f.app.delete(savedID)
            #expect(await waitUntil { !FileManager.default.fileExists(atPath: files[savedID]!.path) })
        }
    }
}
