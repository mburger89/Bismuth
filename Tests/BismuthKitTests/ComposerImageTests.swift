import BismuthCore
@testable import BismuthKit
import CoreGraphics
import Foundation
import ImageIO
import MetalUI
import MetalUIPlatform
import MetalUITesting
import Testing
import UniformTypeIdentifiers

/// Pasting, dropping and attaching images in the composer, over a real `ChatSession` and the fake engine.
@MainActor
@Suite(.serialized) struct ComposerImageTests {
    /// A PNG with a diagonal gradient (compresses, but is real work to decode), `width` by `height`.
    static func png(width: Int = 8, height: Int = 8) -> Data {
        // Filled by CoreGraphics (a diagonal gradient), not by a per-pixel Swift loop on the main actor.
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let gradient = CGGradient(colorsSpace: space, colors: [CGColor(red: 0, green: 0, blue: 0.2, alpha: 1),
                                                               CGColor(red: 1, green: 0.5, blue: 0.8, alpha: 1)] as CFArray,
                                  locations: [0, 1])!
        ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    private func window(_ session: ChatSession) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(900), height: Pixels(650))) {
            VStack(spacing: 0) { ChatColumn(host: session).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        try window.focus(window.element(identifier: "composer"))
        return window
    }

    private func ready(_ f: AppFixture, canSee: Bool = false, context: Int? = nil) async throws -> ChatSession {
        await f.app.refreshModels()
        // A context set by hand is set before the model loads, so the load uses it.
        if let context {
            let small = try f.model(AppFixture.small)
            f.app.setByHand(small) { $0.contextLength = context }
        }
        await f.app.select(model: try f.model(AppFixture.small))
        let session = try #require(f.app.current)
        session.ui.composer.host = session   // ChatColumn does this when a window shows the chat
        return session
    }

    private func chips(_ window: TestWindow, prefix: String = "attachment-chip-") throws -> [TestElement] {
        var seen = Set<String>()
        return try window.elements(where: { $0.identifier?.hasPrefix(prefix) == true }).filter { seen.insert($0.identifier ?? "").inserted }
    }

    private func pngItem(_ data: Data) -> ClipboardItem {
        ClipboardItem(payloads: [ClipboardPayload(
            type: PasteboardType(identifier: "public.png", conformsTo: ["public.image", "public.data", "public.item"]),
            bytes: .now([UInt8](data)))])
    }

    private func urlItem(_ url: URL, file: Bool) -> DropItem {
        let type = file
            ? PasteboardType(identifier: "public.file-url", conformsTo: ["public.url", "public.data", "public.item"])
            : PasteboardType(identifier: "public.url", conformsTo: ["public.data", "public.item"])
        let bytes = [UInt8](url.absoluteString.utf8)
        return DropItem(types: [type]) { $0 == type.identifier ? bytes : nil }
    }

    private func dropPoint(_ window: TestWindow) throws -> Point<Pixels> {
        let frame = try window.element(identifier: "composer").frame
        return Point(x: frame.origin.x + Pixels(10), y: frame.origin.y + Pixels(10))
    }

    /// Waits until intake and recognition have finished.
    private func settled(_ model: ComposerModel) async {
        _ = await waitUntil { !model.isBusy }
    }

    @Test func pasteImageMakesChip() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let window = try window(session)
            #expect(window.setClipboard(items: [pngItem(Self.png())]))
            window.typeKey("v", modifierFlags: [.command])
            try await window.runUntil { ((try? self.chips(window).count) ?? 0) == 1 }
            #expect(try chips(window).count == 1)
            #expect(try chips(window, prefix: "attachment-remove-").count == 1)
            #expect(session.ui.composer.attachments.count == 1)
            #expect(try window.element(identifier: "composer").value ?? "" == "")
            let file = f.app.attachmentStore.url(chatID: session.id, file: session.ui.composer.attachments[0].file)
            #expect(FileManager.default.fileExists(atPath: file.path))
            try window.click(chips(window, prefix: "attachment-remove-")[0])
            window.tick()
            #expect(try chips(window).isEmpty)
            #expect(session.ui.composer.attachments.isEmpty)
        }
    }

    @Test func pasteTextStillPastesText() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let window = try window(session)
            window.setClipboard(text: "hello there")
            window.typeKey("v", modifierFlags: [.command])
            #expect(try chips(window).isEmpty)
            #expect(try window.element(identifier: "composer").value == "hello there")
        }
    }

    @Test func dropFileURLMakesChip() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let window = try window(session)
            let file = f.root.appendingPathComponent("shot.png")
            try Self.png().write(to: file)
            window.drop([urlItem(file, file: true)], at: try dropPoint(window))
            try await window.runUntil { ((try? self.chips(window).count) ?? 0) == 1 }
            #expect(session.ui.composer.attachments.first?.name == "shot.png")
            #expect(try window.element(identifier: "composer").value ?? "" == "")
        }
    }

    @Test func dropRemoteURLWhileNetworkOffRefused() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            f.app.updatePermissions { $0.scopes.network = false }
            _ = await f.app.currentPermissions()
            let window = try window(session)
            window.drop([urlItem(URL(string: "https://example.invalid/cat.png")!, file: false)], at: try dropPoint(window))
            try await window.runUntil { (try? window.element(identifier: "composer-error")) != nil }
            #expect(session.ui.composer.error == "Network access is off, so Bismuth can't fetch that image.")
            #expect(session.ui.composer.attachments.isEmpty)
            #expect(session.ui.composer.pending == 0)
        }
    }

    @Test func ninthImageRefused() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let window = try window(session)
            let model = session.ui.composer
            for _ in 0..<8 { model.attach(data: Self.png(), typeHint: "image/png", name: nil) }
            model.attach(data: Self.png(), typeHint: "image/png", name: nil)
            #expect(model.error == "Up to 8 pictures or videos per message.")
            await settled(model)
            #expect(model.attachments.count == 8)
            try await window.runUntil { (try? window.element(identifier: "composer-error")) != nil }
        }
    }

    @Test func unreadableImageShowsError() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let model = session.ui.composer
            model.attach(data: Data("nope".utf8), typeHint: nil, name: nil)
            await settled(model)
            #expect(model.error == "Couldn't read that image.")
            #expect(model.attachments.isEmpty)
        }
    }

    @Test func sendStoresImagesOnBlock() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let model = session.ui.composer
            model.attach(data: Self.png(), typeHint: "image/png", name: "screen.png")
            await settled(model)
            #expect(model.attachments.count == 1)
            model.draft = "what is this?"
            model.send()
            _ = await waitUntil { session.log.blocks.contains { if case .user = $0 { true } else { false } } }
            guard case .user(_, let text, let images) = session.log.blocks[0] else {
                Issue.record("no user block: \(session.log.blocks)")
                return
            }
            #expect(text == "what is this?")
            #expect(images.count == 1)
            #expect(images[0].name == "screen.png")
            #expect(images[0].recognizedText != nil, "recognition finished before send")
            #expect(model.attachments.isEmpty)
            #expect(model.draft.isEmpty)
            _ = await waitUntil { !session.isGenerating }
            await f.app.flushSaves()
            let record = try await f.chats.load(session.id)
            guard case .user(_, _, let saved) = record.blocks[0] else { Issue.record("not saved"); return }
            #expect(saved.map(\.file) == images.map(\.file))
        }
    }

    @Test func sendWaitsForRecognitionAndSendsPathsToAModelThatCanSee() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-params-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: record) }
        try await withFixture(script: ["tokens": ["ok"], "delayMs": 1, "canSeeImages": true, "recordParamsTo": record.path]) { f in
            let session = try await ready(f)
            let model = session.ui.composer
            #expect(f.app.loadedCanSeeImages)
            model.attach(data: Self.png(width: 3000, height: 2000), typeHint: "image/png", name: "big.png")
            model.draft = "look"
            model.send()   // sent while intake is still running: send waits
            _ = await waitUntil { !session.isGenerating && session.log.blocks.count >= 2 }
            let lines = (try String(contentsOf: record, encoding: .utf8)).split(separator: "\n")
            let last = try #require(lines.last)
            let json = try #require(try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
            let messages = try #require(json["messages"] as? [[String: Any]])
            let user = try #require(messages.last { $0["role"] as? String == "user" })
            let paths = try #require(user["imagePaths"] as? [String])
            #expect(paths.count == 1)
            #expect(paths[0].contains(".model"), "the 3000 px image goes as a scaled copy: \(paths[0])")
            #expect(paths[0] != f.app.attachmentStore.url(chatID: session.id, file: model.attachments.first?.file ?? "").path)
            #expect(FileManager.default.fileExists(atPath: paths[0]))
        }
    }

    @Test func twoScreenshotMessagesThenTextEndWithoutContextFull() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-params-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: record) }
        try await withFixture(script: ["tokens": ["ok"], "delayMs": 1, "canSeeImages": true, "recordParamsTo": record.path]) { f in
            let session = try await ready(f, context: 8_192)
            let model = session.ui.composer
            for round in 1...2 {
                for _ in 0..<4 { model.attach(data: Self.png(width: 1600, height: 1000), typeHint: "image/png", name: nil) }
                await settled(model)
                model.draft = "shots \(round)"
                model.send()
                #expect(await waitUntil { model.attachments.isEmpty && !session.isGenerating && session.log.blocks.count >= round * 2 })
                #expect(model.error == nil)
            }
            session.send("and a follow-up")
            #expect(await waitUntil { !session.isGenerating && session.log.blocks.count >= 6 })
            let lines = (try String(contentsOf: record, encoding: .utf8)).split(separator: "\n")
            let lastLine = try #require(lines.last)
            let json = try #require(try JSONSerialization.jsonObject(with: Data(lastLine.utf8)) as? [String: Any])
            let messages = try #require(json["messages"] as? [[String: Any]])
            let sent = messages.compactMap { $0["imagePaths"] as? [String] }
            #expect(sent.count == 1, "only the newest message keeps its images as images")
            let paths = sent.flatMap { $0 }
            let tokens = try paths.reduce(0) { total, path in
                let size = try #require(ImageScaling.displayedPixelSize(of: URL(fileURLWithPath: path)))
                return total + ImagePolicy.estimatedTokens(ImageAttachment(name: "", file: "", pixelWidth: size.width,
                                                                         pixelHeight: size.height, byteCount: 0))
            }
            #expect(tokens <= 8_192 / 2)
            let errors = session.log.blocks.contains { if case .notice(_, .error, _) = $0 { true } else { false } }
            #expect(!errors)
        }
    }

    @Test func tooBigSendRefusedKeepsDraft() async throws {
        try await withFixture(script: ["tokens": ["ok"], "delayMs": 1, "canSeeImages": true]) { f in
            let session = try await ready(f, context: 512)
            let model = session.ui.composer
            for _ in 0..<6 { model.attach(data: Self.png(width: 2000, height: 2000), typeHint: "image/png", name: nil) }
            await settled(model)
            model.draft = "keep me"
            model.send()
            _ = await waitUntil { model.error != nil }
            #expect(model.error == "These images don't fit in this model's context. Remove some, or use a model with a longer context.")
            #expect(model.draft == "keep me")
            #expect(model.attachments.count == 6)
            #expect(session.log.blocks.isEmpty)
        }
    }

    @Test func launchSweepDeletesFoldersOfChatsThatWereNeverSaved() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let store = f.app.attachmentStore
            let savedID = UUID(), orphanID = UUID()
            for id in [savedID, orphanID, session.id] { _ = try store.save(Data("x".utf8), ext: "png", chatID: id) }
            try await f.chats.save(ChatRecord(id: savedID, title: "Saved", createdAt: Date(), updatedAt: Date(),
                                              blocks: [StoredBlock(.user(id: "u", text: "hi"))]))
            // Folders just written are drafts in use: the default window keeps them.
            await f.app.sweepOrphanAttachments()
            #expect(store.chatIDs().contains(orphanID), "a folder changed in the last 60 s is left alone")
            await f.app.sweepOrphanAttachments(recentWindow: -1)
            #expect(store.chatIDs().contains(savedID), "a saved chat keeps its images")
            #expect(store.chatIDs().contains(session.id), "the open chat keeps its images")
            #expect(!store.chatIDs().contains(orphanID))
        }
    }

    @Test func launchSweepRemovesPartialProjectorDownloads() async throws {
        try await withFixture { f in
            let dir = f.app.projectorsDirectory
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let part = dir.appendingPathComponent("abc.1234.part")
            try Data("x".utf8).write(to: part)
            f.app.sweepLeftovers()
            #expect(await waitUntil { !FileManager.default.fileExists(atPath: part.path) })
        }
    }

    @Test func openingAnotherChatDeletesAnEmptyDraftsImages() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let model = session.ui.composer
            model.attach(data: Self.png(), typeHint: "image/png", name: nil)
            await settled(model)
            let folder = f.app.attachmentStore.url(chatID: session.id, file: model.attachments[0].file).deletingLastPathComponent()
            #expect(FileManager.default.fileExists(atPath: folder.path))
            let other = UUID()
            try await f.chats.save(ChatRecord(id: other, title: "Other", createdAt: Date(), updatedAt: Date(),
                                              blocks: [StoredBlock(.user(id: "u", text: "hi"))]))
            await f.app.open(other)
            // Kept while the chip is there, under its own row.
            await f.app.open(session.id)
            #expect(f.app.current === session)
            #expect(FileManager.default.fileExists(atPath: folder.path))
            model.attachments = []
            await f.app.open(other)
            #expect(await waitUntil { !FileManager.default.fileExists(atPath: folder.path) })
        }
    }

    @Test func progressThrottleLetsThroughBigStepsOrOldTicksAndTheEnd() {
        let throttle = ProgressThrottle()
        let t0 = ContinuousClock.now
        #expect(throttle.admit(0.001, now: t0))
        #expect(!throttle.admit(0.003, now: t0 + .milliseconds(10)), "small step, soon")
        #expect(throttle.admit(0.007, now: t0 + .milliseconds(20)), "grew by 0.5%")
        #expect(throttle.admit(0.008, now: t0 + .milliseconds(150)), "100 ms passed")
        #expect(throttle.admit(0.5, now: t0 + .milliseconds(151)), "a big step passes")
        #expect(throttle.admit(1, now: t0 + .milliseconds(152)), "the final value always")
    }

    @Test func deletingChatDeletesAttachments() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let model = session.ui.composer
            model.attach(data: Self.png(), typeHint: "image/png", name: nil)
            await settled(model)
            let file = f.app.attachmentStore.url(chatID: session.id, file: model.attachments[0].file)
            #expect(FileManager.default.fileExists(atPath: file.path))
            await f.app.delete(session.id)
            #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
    func pasteDuringStreamingKeepsFrames() async throws {
        let big = Self.png(width: 5120, height: 2880)
        try await withFixture(script: ["tokens": (0..<1500).map { $0 % 2 == 0 ? "word " : "ward " }, "delayMs": 4]) { f in
            let session = try await ready(f)
            let window = try window(session)
            session.send("go")
            _ = await waitUntil { session.isGenerating && session.log.blocks.count >= 2 }
            #expect(window.setClipboard(items: [pngItem(big)]))
            let clock = ContinuousClock()
            func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
            var frames: [Double] = []
            let start = clock.now
            window.typeKey("v", modifierFlags: [.command])
            frames.append(ms(clock.now - start))
            var pastedAt = 0
            while (try? chips(window).count) != 1, clock.now - start < .seconds(20) {
                let t = clock.now
                window.tick()
                frames.append(ms(clock.now - t))
                await Task.yield()
                try await Task.sleep(for: .milliseconds(4))
            }
            #expect(try chips(window).count == 1, "the chip landed while the reply streamed")
            pastedAt = frames.count
            // Keep drawing until the thumbnail is decoded and the text is read: that work is off the main actor too.
            let model = session.ui.composer
            while (model.isBusy || model.thumbnails.isEmpty), clock.now - start < .seconds(20) {
                let t = clock.now
                window.tick()
                frames.append(ms(clock.now - t))
                try await Task.sleep(for: .milliseconds(4))
            }
            #expect(!model.isBusy && model.thumbnails.count == 1)
            #expect(session.isGenerating, "the reply was still streaming when the image finished")
            let worst = frames.max() ?? 0
            print(String(format: "PERF paste-during-streaming frames=%d worst=%.2f ms median=%.2f ms (paste at frame %d)",
                         frames.count, worst, frames.sorted()[frames.count / 2], pastedAt))
            #expect(worst < 16.7, "no frame over the 60 Hz budget; worst \(worst) ms")
            await session.stopAndWait()
        }
    }

    @Test func recognitionCapSendsWithoutTextAndDoesNotHoldSend() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let model = session.ui.composer
            model.recognitionWait = .milliseconds(150)
            model.recognizer = { _ in
                try? await Task.sleep(for: .seconds(3))
                return "late text"
            }
            model.attach(data: Self.png(), typeHint: "image/png", name: "slow.png")
            _ = await waitUntil { model.pending == 0 && model.attachments.count == 1 }
            let start = ContinuousClock.now
            model.send()
            _ = await waitUntil { !session.log.blocks.isEmpty }
            let held = ContinuousClock.now - start
            #expect(held < .seconds(1), "send was held \(held)")
            guard case .user(_, _, let images) = session.log.blocks[0] else { Issue.record("no user block"); return }
            #expect(images.count == 1)
            #expect(images[0].recognizedText == nil)
            _ = await waitUntil { !session.isGenerating }
        }
    }

    @Test func aFailedReadIsKeptAsUnreadableNotAsNoText() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let model = session.ui.composer
            model.recognizer = { _ in nil }
            model.attach(data: Self.png(), typeHint: "image/png", name: "bad.png")
            await settled(model)
            let image = try #require(model.attachments.first)
            #expect(image.textUnreadable == true && image.recognizedText == nil)
            #expect(ImageThumbnail.help(image) == "The text in this picture couldn't be read.")
            model.send()
            _ = await waitUntil { !session.isGenerating && session.log.blocks.count >= 2 }
            guard case .user(_, _, let images) = session.log.blocks[0] else { Issue.record("no user block"); return }
            #expect(images.first?.textUnreadable == true)
        }
    }

    @Test func stopDuringImageScalingSendsNoRequest() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-params-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: record) }
        try await withFixture(script: ["tokens": ["ok"], "delayMs": 1, "canSeeImages": true, "recordParamsTo": record.path]) { f in
            let session = try await ready(f)
            let model = session.ui.composer
            model.attach(data: Self.png(width: 6000, height: 4000), typeHint: "image/png", name: "huge.png")
            model.recognizer = { _ in "" }
            await settled(model)
            session.paramsDelay = .milliseconds(600)   // the scaled copies take this long
            model.draft = "look"
            model.send()
            _ = await waitUntil { session.isGenerating }
            try await Task.sleep(for: .milliseconds(150))
            session.stop()   // inside the wait: the engine has not been sent the request yet
            _ = await waitUntil { !session.isGenerating }
            let notices: [String] = session.log.blocks.compactMap { if case .notice(_, _, let t) = $0 { t } else { nil } }
            #expect(notices.contains("Stopped."))
            let recorded = (try? String(contentsOf: record, encoding: .utf8)) ?? ""
            #expect(recorded.isEmpty, "no generate reached the engine")
            #expect(!session.log.blocks.contains { if case .assistantText = $0 { true } else { false } })
        }
    }

    @Test func editAndRerunKeepImages() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let model = session.ui.composer
            model.attach(data: Self.png(), typeHint: "image/png", name: "keep.png")
            await settled(model)
            model.draft = "first"
            model.send()
            _ = await waitUntil { !session.isGenerating && session.log.blocks.count >= 2 }
            guard case .user(let id, _, let before) = session.log.blocks[0] else { Issue.record("no user block"); return }
            session.edit(id, newText: "second")
            _ = await waitUntil { !session.isGenerating && session.log.blocks.count >= 2 }
            session.rerunLast()
            _ = await waitUntil { !session.isGenerating && session.log.blocks.count >= 2 }
            guard case .user(_, let text, let after) = session.log.blocks[0] else { Issue.record("no user block"); return }
            #expect(text == "second")
            #expect(after == before && after.count == 1)
        }
    }

    // MARK: Remote image fetch

    private func remoteModel(_ f: AppFixture) async throws -> (ChatSession, ComposerModel) {
        let session = try await ready(f)
        let model = session.ui.composer
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubImageProtocol.self]
        model.urlSession = URLSession(configuration: config)
        StubImageProtocol.reset()
        return (session, model)
    }

    @Test func remoteImageFetchedWhenNetworkOn() async throws {
        try await withFixture { f in
            let (_, model) = try await remoteModel(f)
            StubImageProtocol.mode = .body(Self.png(width: 16, height: 16))
            f.app.updatePermissions { $0.scopes.network = true }
            model.attach(remote: URL(string: "https://img.test/cat.png")!)
            await settled(model)
            #expect(model.attachments.count == 1)
            #expect(model.attachments.first?.name == "cat.png")
            #expect(StubImageProtocol.requests == 1)
        }
    }

    @Test func remoteImageOverCapRefusedAndFetchStopsEarly() async throws {
        try await withFixture { f in
            let (_, model) = try await remoteModel(f)
            StubImageProtocol.mode = .endless
            f.app.updatePermissions { $0.scopes.network = true }
            model.attach(remote: URL(string: "https://img.test/huge.png")!)
            await settled(model)
            #expect(model.attachments.isEmpty)
            #expect(model.error == "Couldn't read that image.")
            _ = await waitUntil { StubImageProtocol.stopped }
            #expect(StubImageProtocol.sent < 120 << 20, "fetch stopped well before the stub's 200 MB, sent \(StubImageProtocol.sent)")
        }
    }

    @Test func remoteImageNetworkOffMakesNoRequest() async throws {
        try await withFixture { f in
            let (_, model) = try await remoteModel(f)
            StubImageProtocol.mode = .body(Self.png())
            f.app.updatePermissions { $0.scopes.network = false }
            model.attach(remote: URL(string: "https://img.test/cat.png")!)
            await settled(model)
            #expect(model.error == "Network access is off, so Bismuth can't fetch that image.")
            #expect(model.attachments.isEmpty)
            #expect(StubImageProtocol.requests == 0)
        }
    }
}

/// Answers every request from a script: a small body, or an endless one with no Content-Length.
final class StubImageProtocol: URLProtocol, @unchecked Sendable {
    enum Mode: Sendable { case body(Data), endless }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _mode: Mode = .body(Data())
    nonisolated(unsafe) private static var _requests = 0
    nonisolated(unsafe) private static var _sent = 0
    nonisolated(unsafe) private static var _stopped = false
    static var mode: Mode {
        get { lock.withLock { _mode } }
        set { lock.withLock { _mode = newValue } }
    }
    static var requests: Int { lock.withLock { _requests } }
    static var sent: Int { lock.withLock { _sent } }
    static var stopped: Bool { lock.withLock { _stopped } }
    static func reset() { lock.withLock { _mode = .body(Data()); _requests = 0; _sent = 0; _stopped = false } }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.withLock { Self._requests += 1 }
        let mode = Self.mode
        let url = request.url!
        DispatchQueue.global().async { [self] in
            switch mode {
            case .body(let data):
                let head = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Length": "\(data.count)"])!
                client?.urlProtocol(self, didReceive: head, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            case .endless:
                let head = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:])!
                client?.urlProtocol(self, didReceive: head, cacheStoragePolicy: .notAllowed)
                let chunk = Data(count: 1 << 20)
                while !Self.stopped, Self.sent < 200 << 20 {
                    client?.urlProtocol(self, didLoad: chunk)
                    Self.lock.withLock { Self._sent += chunk.count }
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
        }
    }

    override func stopLoading() { Self.lock.withLock { Self._stopped = true } }
}

// MARK: - A projector that fails to load on the first image

@MainActor
extension ComposerImageTests {
    @Test func projectorFailureRetriesOnceAsTextWithOneNotice() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-params-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: record) }
        try await withFixture(script: ["tokens": ["ok"], "delayMs": 1, "canSeeImages": true, "failImages": true,
                                       "recordParamsTo": record.path]) { f in
            let session = try await ready(f)
            let model = session.ui.composer
            #expect(f.app.loadedCanSeeImages)
            model.attach(data: Self.png(width: 400, height: 300), typeHint: "image/png", name: "pic.png")
            model.draft = "look"
            model.send()
            _ = await waitUntil { !session.isGenerating && session.log.blocks.count >= 3 }
            let lines = (try String(contentsOf: record, encoding: .utf8)).split(separator: "\n")
            try #require(lines.count == 2, "one failed request and one retry, no third")
            func messages(_ line: Substring) throws -> [[String: Any]] {
                let json = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
                return try #require(json["messages"] as? [[String: Any]])
            }
            let first = try #require(try messages(lines[0]).last { $0["role"] as? String == "user" })
            #expect((first["imagePaths"] as? [String])?.count == 1)
            let second = try #require(try messages(lines[1]).last { $0["role"] as? String == "user" })
            #expect(second["imagePaths"] == nil)
            // The blank test image has no recognisable text, so the text form is the "no text found" line.
            #expect((second["content"] as? String)?.contains("[No text found in image \"pic.png\".]") == true)
            #expect((first["content"] as? String)?.contains("[No text found") == false)
            #expect(!f.app.loadedCanSeeImages)
            let notices = session.log.blocks.compactMap { block -> String? in
                if case .notice(_, _, let text) = block { return text }
                return nil
            }
            #expect(notices == ["This model's image support couldn't be loaded, so the images went as text."])
            guard case .user(_, _, let images) = session.log.blocks[0] else { Issue.record("no user block"); return }
            #expect(images[0].sentAsImage == false)
            let answered = session.log.blocks.contains { (block: ChatBlock) in if case .assistantText = block { return true } else { return false } }
            #expect(answered)
        }
    }

    @Test func stopDuringFailingProjectorLoadSaysStoppedAndGoesTextOnly() async throws {
        try await withFixture(script: ["tokens": ["ok"], "delayMs": 1, "canSeeImages": true, "failImages": true,
                                       "failDelayMs": 400]) { f in
            let session = try await ready(f)
            let model = session.ui.composer
            model.attach(data: Self.png(width: 400, height: 300), typeHint: "image/png", name: "pic.png")
            model.draft = "look"
            model.send()
            #expect(await waitUntil { session.isGenerating && session.log.blocks.count >= 1 })
            try await Task.sleep(for: .milliseconds(100))
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            let notices = session.log.blocks.compactMap { block -> String? in
                if case .notice(_, _, let text) = block { return text }
                return nil
            }
            #expect(notices == ["Stopped."])
            #expect(!f.app.loadedCanSeeImages)
        }
    }

    @Test func recognitionThatMissedTheSendReadsAsNotReadInTime() {
        let late = ImageAttachment(name: "slow.png", file: "s.png", pixelWidth: 10, pixelHeight: 10, byteCount: 1)
        let none = ImageAttachment(name: "blank.png", file: "b.png", pixelWidth: 10, pixelHeight: 10, byteCount: 1,
                                   recognizedText: "")
        let log = ChatLog(blocks: [.user(id: "u", text: "q", images: [late, none])])
        let wire = log.wireMessages(systemPrompt: "")
        #expect(wire[0].content == "[Text in image \"slow.png\" wasn't read in time.]\n\n[No text found in image \"blank.png\".]\n\nq")
    }
}
