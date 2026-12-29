import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Thumbnails and their badges on user messages, the eye mark, the composer notice and getting a missing projector.
@MainActor
@Suite(.serialized) struct ImageViewTests {
    private func png() -> Data { ComposerImageTests.png(width: 400, height: 300) }

    private func ready(_ f: AppFixture, context: Int? = nil) async throws -> ChatSession {
        await f.app.refreshModels()
        if let context {
            let small = try f.model(AppFixture.small)
            f.app.setByHand(small) { $0.contextLength = context }
        }
        await f.app.select(model: try f.model(AppFixture.small))
        let session = try #require(f.app.current)
        session.ui.composer.host = session
        return session
    }

    private func chatWindow(_ session: ChatSession) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(900), height: Pixels(650))) {
            VStack(spacing: 0) { ChatColumn(host: session).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    private func has(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    private func text(_ window: TestWindow, _ id: String) throws -> String {
        let element = try window.element(identifier: id)
        return element.value ?? element.label ?? ""
    }

    private func attachment(_ f: AppFixture, _ session: ChatSession, name: String = "pic.png",
                            text: String? = "HELLO") async throws -> ImageAttachment {
        var a = try await ImageIntake.ingest(png(), typeHint: "image/png", name: name, chatID: session.id,
                                             store: f.app.attachmentStore)
        a.recognizedText = text
        return a
    }

    // MARK: - Thumbnails and badges

    @Test(arguments: [(true, "seen"), (false, "text only")])
    func thumbnailShowsBadge(canSee: Bool, badge: String) async throws {
        try await withFixture(script: ["tokens": ["ok"], "delayMs": 1, "canSeeImages": canSee]) { f in
            let session = try await ready(f)
            let window = try chatWindow(session)
            let image = try await attachment(f, session, text: "RECOGNISED WORDS")
            #expect(session.send("look", images: [image]) == nil)
            _ = await waitUntil { !session.isGenerating && session.log.blocks.count >= 2 }
            let thumb = "image-thumb-\(image.id.uuidString)", mark = "image-badge-\(image.id.uuidString)"
            try await window.runUntil { has(window, thumb) && has(window, mark) }
            #expect(try text(window, mark) == badge)
            // The tooltip is the recognised text.
            #expect(try window.element(identifier: thumb).hint == "RECOGNISED WORDS")
            // The badge is stored with the image, so it survives reopening.
            await f.app.flushSaves()
            let saved = try await f.chats.load(session.id)
            guard case .user(_, _, let images) = saved.blocks[0] else { Issue.record("no user block"); return }
            #expect(images[0].sentAsImage == canSee)
            // A click opens the sheet with the image; Close shuts it.
            try window.click(window.element(identifier: thumb))
            try await window.runUntil { has(window, "image-full-\(image.id.uuidString)") }
            #expect(try window.element(identifier: "image-sheet-close").hint == "Close")
            try window.click(window.element(identifier: "image-sheet-close"))
            try await window.runUntil { !has(window, "image-full-\(image.id.uuidString)") }
            // Escape closes it too.
            try window.click(window.element(identifier: thumb))
            try await window.runUntil { has(window, "image-full-\(image.id.uuidString)") }
            window.typeKey(.escape)
            try await window.runUntil { !has(window, "image-full-\(image.id.uuidString)") }
            #expect(session.ui.imageSheet == nil)
        }
    }

    @Test func oldestPictureGoesAsTextPastHalfTheContext() async throws {
        try await withFixture(script: ["tokens": ["ok"], "delayMs": 1, "canSeeImages": true,
                                         "loadImageMinTokens": 1_500]) { f in
            // The projector's minimum makes each picture cost 1,500: two fit half of 8,192, three do not.
            let session = try await ready(f, context: 8_192)
            var all: [ImageAttachment] = []
            for n in 0..<3 {
                let image = try await attachment(f, session, name: "p\(n).png")
                all.append(image)
                #expect(session.send("m\(n)", images: [image]) == nil)
                _ = await waitUntil { !session.isGenerating }
            }
            var flags: [Bool?] = []
            for case .user(_, _, let images) in session.log.blocks { flags.append(images[0].sentAsImage) }
            #expect(flags == [false, true, true], "the last send decides: the oldest message now goes as text, as pictures outgrow half the context")
        }
    }

    @Test func thumbnailCacheKeepsForty() async throws {
        #expect(ImageThumbnails.capacity == 40)
        #expect(ImageThumbnails.thumbnailSide == 120)
        #expect(ImageThumbnails.fullPixels == 960)
    }

    // MARK: - Eye mark

    @Test func eyeMarkOnlyOnProjectorModels() async throws {
        try await withFixture { f in
            let eyes = f.modelsDirectory.appendingPathComponent("eyes", isDirectory: true)
            try FileManager.default.createDirectory(at: eyes, withIntermediateDirectories: true)
            try GGUFWriter.write(to: eyes.appendingPathComponent("eyes.gguf"), name: "Eyes Model")
            try Data().write(to: eyes.appendingPathComponent("mmproj-F16.gguf"))
            await f.app.refreshModels()
            let seeing = f.app.models.filter { $0.projectorURL != nil }
            let blind = f.app.models.filter { $0.projectorURL == nil }
            #expect(seeing.map(\.displayName) == ["Eyes Model"])
            #expect(blind.count == 3)
            let window = try TestWindow(size: Size(width: Pixels(500), height: Pixels(500))) { VStack { ModelPickerView(app: f.app) } }
            window.tick()
            window.tick()
            for model in seeing { #expect(has(window, "model-can-see-\(model.id)"), "\(model.displayName) shows the eye") }
            for model in blind { #expect(!has(window, "model-can-see-\(model.id)"), "\(model.displayName) shows none") }
        }
    }

    @Test func eyeMarkOnASightedMLXFolder() async throws {
        try await withFixture { f in
            try MLXFolderWriter.writeSighted(to: f.modelsDirectory.appendingPathComponent("Eyes-MLX", isDirectory: true))
            await f.app.refreshModels()
            let eyes = try f.model("Eyes-MLX")
            #expect(eyes.projectorURL == nil && eyes.canSee)
            let window = try TestWindow(size: Size(width: Pixels(500), height: Pixels(500))) { VStack { ModelPickerView(app: f.app) } }
            window.tick()
            window.tick()
            #expect(has(window, "model-can-see-\(eyes.id)"))
            #expect(!has(window, "model-can-see-\(try f.model(AppFixture.small).id)"))
        }
    }

    @Test func aSightedMLXModelIsSuggestedInTheNotice() async throws {
        try await withFixture(mlxEngine: true) { f in
            try MLXFolderWriter.writeSighted(to: f.modelsDirectory.appendingPathComponent("Eyes-MLX", isDirectory: true))
            let session = try await ready(f)
            let eyes = try f.model("Eyes-MLX")
            #expect(f.app.currentModelCanSee == false)
            #expect(eyes.projectorURL == nil && eyes.canSee)
            #expect(f.app.imageNotice()?.hasSuffix("Switch to Eyes-MLX to show it the image.") == true)
            _ = session
        }
    }

    // MARK: - Composer notice

    @Test func noticeOnceForTextOnlyModel() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let composer = session.ui.composer
            #expect(composer.imageNotice == nil)
            composer.attach(data: png(), typeHint: "image/png", name: "a.png")
            _ = await waitUntil { !composer.isBusy }
            #expect(composer.imageNotice == "This model can't see images; it will get the text in them.",
                    "no model in the library can see: the line ends after \"them.\"")
            composer.remove(composer.attachments[0].id)
            #expect(composer.imageNotice == nil, "gone with the image")
            composer.attach(data: png(), typeHint: "image/png", name: "b.png")
            _ = await waitUntil { !composer.isBusy }
            #expect(composer.imageNotice == nil, "shown once per chat")
        }
    }

    @Test func noticeNamesTheFirstModelThatCanSee() async throws {
        try await withFixture { f in
            let lone = f.modelsDirectory.appendingPathComponent("eyes", isDirectory: true)
            try FileManager.default.createDirectory(at: lone, withIntermediateDirectories: true)
            try GGUFWriter.write(to: lone.appendingPathComponent("eyes.gguf"), name: "Eyes Model")
            try Data().write(to: lone.appendingPathComponent("mmproj-F16.gguf"))
            let session = try await ready(f)
            await f.app.refreshModels()
            let composer = session.ui.composer
            composer.attach(data: png(), typeHint: "image/png", name: "a.png")
            _ = await waitUntil { !composer.isBusy }
            #expect(composer.imageNotice == "This model can't see images; it will get the text in them. "
                + "Switch to Eyes Model to show it the image.")
            let window = try chatWindow(session)
            try await window.runUntil { has(window, "image-notice") }
        }
    }

    @Test func noNoticeWhenTheModelCanSee() async throws {
        try await withFixture(script: ["tokens": ["ok"], "delayMs": 1, "canSeeImages": true]) { f in
            let session = try await ready(f)
            let small = try f.model(AppFixture.small)
            try Data().write(to: f.modelsDirectory.appendingPathComponent("mmproj-F16.gguf"))
            await f.app.refreshModels()
            await f.app.select(model: try f.model(small.displayName))
            let composer = session.ui.composer
            composer.attach(data: png(), typeHint: "image/png", name: "a.png")
            _ = await waitUntil { !composer.isBusy }
            #expect(composer.imageNotice == nil)
        }
    }

    // MARK: - Loading with the projector

    @Test func loadParamsCarryTheProjector() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let before = try f.model(AppFixture.small)
            #expect(await f.app.loadParams(for: before).projectorPath == nil)
            let projector = f.modelsDirectory.appendingPathComponent("mmproj-F16.gguf")
            try Data().write(to: projector)
            await f.app.refreshModels()
            let after = try f.model(AppFixture.small)
            #expect(await f.app.loadParams(for: after).projectorPath == projector.path)
        }
    }

    // MARK: - Get image support

    private func knownModel(_ f: AppFixture) async throws -> ModelEntry {
        try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("qwen.gguf"), name: "Qwen3.6-35B-A3B")
        await f.app.refreshModels()
        let model = try f.model("Qwen3.6-35B-A3B")
        #expect(model.knownVisionModel != nil && model.projectorURL == nil)
        return model
    }

    private final class Attempts: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    }

    @Test func getImageSupportFailureRecovers() async throws {
        try await withFixture { f in
            let model = try await knownModel(f)
            let projectors = f.root.appendingPathComponent("projectors", isDirectory: true)
            let attempts = Attempts()
            f.app.projectorFetcher = { known, entry, progress in
                progress(0.5)
                if attempts.next() == 1 { throw URLError(.notConnectedToInternet) }
                try FileManager.default.createDirectory(at: projectors, withIntermediateDirectories: true)
                let file = projectors.appendingPathComponent("\(known.sha256).gguf")
                try Data("p".utf8).write(to: file)
                try ProjectorIndex(file: projectors.appendingPathComponent("index.json")).record(file, for: entry)
                return file
            }
            let window = try TestWindow(size: Size(width: Pixels(500), height: Pixels(700))) {
                VStack { ModelSettingsView(app: f.app, model: f.app.models.first { $0.id == model.id } ?? model, onClose: {}) }
            }
            window.tick()
            window.tick()
            #expect(try text(window, "get-image-support").contains("Get image support")
                    || (try window.element(identifier: "get-image-support")).label == "Get image support")
            try window.click(window.element(identifier: "get-image-support"))
            try await window.runUntil { has(window, "image-support-failed") }
            #expect(try text(window, "image-support-failed") == "Download failed. Try again.")
            let again = try window.element(identifier: "get-image-support")
            #expect(again.isEnabled, "the button is active again")
            try window.click(again)
            // The model list is refreshed a moment before the download state is cleared.
            _ = await waitUntil {
                f.app.models.first { $0.id == model.id }?.projectorURL != nil && f.app.projectorStates[model.id] == nil
            }
            #expect(f.app.models.first { $0.id == model.id }?.projectorURL != nil)
            #expect(f.app.projectorStates[model.id] == nil)
            #expect(attempts.next() == 3)
        }
    }

    @Test func getImageSupportReloadsTheCurrentModel() async throws {
        try await withFixture { f in
            let model = try await knownModel(f)
            await f.app.select(model: model)
            #expect(f.app.loadedModelID == model.id)
            let loads = f.app.loadHistory.count
            let projectors = f.root.appendingPathComponent("projectors", isDirectory: true)
            f.app.projectorFetcher = { known, entry, _ in
                try FileManager.default.createDirectory(at: projectors, withIntermediateDirectories: true)
                let file = projectors.appendingPathComponent("\(known.sha256).gguf")
                try Data("p".utf8).write(to: file)
                try ProjectorIndex(file: projectors.appendingPathComponent("index.json")).record(file, for: entry)
                return file
            }
            f.app.getImageSupport(for: model)
            _ = await waitUntil { f.app.loadHistory.count > loads && f.app.loadState == .idle && f.app.projectorStates.isEmpty }
            #expect(f.app.loadHistory.count == loads + 1, "reloaded once, with the projector")
            #expect(f.app.models.first { $0.id == model.id }?.projectorURL?.path.hasPrefix(projectors.path) == true)
        }
    }

    @Test func getImageSupportCanBeCancelled() async throws {
        try await withFixture { f in
            let model = try await knownModel(f)
            f.app.projectorFetcher = { _, _, progress in
                progress(0.25)
                try await Task.sleep(for: .seconds(60))
                throw URLError(.timedOut)
            }
            let window = try TestWindow(size: Size(width: Pixels(500), height: Pixels(700))) {
                VStack { ModelSettingsView(app: f.app, model: f.app.models.first { $0.id == model.id } ?? model, onClose: {}) }
            }
            window.tick()
            window.tick()
            try window.click(window.element(identifier: "get-image-support"))
            try await window.runUntil { has(window, "cancel-image-support") }
            try window.click(window.element(identifier: "cancel-image-support"))
            try await window.runUntil { has(window, "get-image-support") && !has(window, "cancel-image-support") }
            #expect(!has(window, "image-support-failed"), "a cancel is not a failure")
            #expect(f.app.projectorStates[model.id] == nil)
        }
    }

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var started = 0
        func begin() -> Int { lock.lock(); defer { lock.unlock() }; started += 1; return started }
        var count: Int { lock.lock(); defer { lock.unlock() }; return started }
    }

    @Test func cancelThenRestartKeepsTheNewDownload() async throws {
        try await withFixture { f in
            let model = try await knownModel(f)
            let gate = Gate()
            f.app.projectorFetcher = { _, _, _ in
                _ = gate.begin()
                // Slow to notice a cancel: the old task ends after the new one has started.
                do { try await Task.sleep(for: .seconds(60)) } catch { try? await Task.sleep(for: .milliseconds(300)); throw error }
                throw URLError(.timedOut)
            }
            f.app.getImageSupport(for: model)
            _ = await waitUntil { gate.count == 1 }
            f.app.cancelImageSupport(for: model)
            f.app.getImageSupport(for: model)
            f.app.getImageSupport(for: model)   // a click while downloading starts nothing
            _ = await waitUntil { gate.count >= 2 }
            try await Task.sleep(for: .milliseconds(600))   // the old task has ended by now
            #expect(gate.count == 2, "one download per start")
            guard case .downloading? = f.app.projectorStates[model.id] else { Issue.record("state cleared by the old task"); return }
            f.app.getImageSupport(for: model)
            try await Task.sleep(for: .milliseconds(100))
            #expect(gate.count == 2)
            f.app.cancelImageSupport(for: model)
        }
    }

    @Test func switchingModelsDuringTheReplyCancelsTheReload() async throws {
        try await withFixture(script: ["tokens": (0..<400).map { $0 % 2 == 0 ? "w " : "v " }, "delayMs": 10]) { f in
            let model = try await knownModel(f)
            await f.app.select(model: model)
            let session = try #require(f.app.current)
            let projectors = f.root.appendingPathComponent("projectors", isDirectory: true)
            f.app.projectorFetcher = { known, entry, _ in
                try FileManager.default.createDirectory(at: projectors, withIntermediateDirectories: true)
                let file = projectors.appendingPathComponent("\(known.sha256).gguf")
                try Data("p".utf8).write(to: file)
                try ProjectorIndex(file: projectors.appendingPathComponent("index.json")).record(file, for: entry)
                return file
            }
            session.send("go")
            _ = await waitUntil { session.isGenerating }
            f.app.getImageSupport(for: model)
            _ = await waitUntil { f.app.models.first { $0.id == model.id }?.projectorURL != nil }
            // The user picks another model while the reply runs (selecting stops the reply, then loads the other model).
            let other = try f.model(AppFixture.small)
            let loads = f.app.loadHistory.filter { $0 == model.id }.count
            await f.app.select(model: other)
            try await Task.sleep(for: .milliseconds(500))
            #expect(f.app.loadHistory.filter { $0 == model.id }.count == loads, "no reload of the old model")
            #expect(f.app.selectedModelID == other.id)
        }
    }

    // MARK: - A projector that went away

    @Test func reopenAfterProjectorRemovedSendsText() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-params-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: record) }
        try await withFixture(script: ["tokens": ["ok"], "delayMs": 1, "canSeeImages": false, "recordParamsTo": record.path]) { f in
            let projector = f.modelsDirectory.appendingPathComponent("mmproj-F16.gguf")
            try Data().write(to: projector)
            await f.app.refreshModels()
            #expect(try f.model(AppFixture.small).projectorURL != nil)
            // A chat made when the model could see: its image was sent as an image then.
            let chatID = UUID()
            var image = try await ImageIntake.ingest(png(), typeHint: "image/png", name: "pic.png", chatID: chatID,
                                                    store: f.app.attachmentStore)
            image.recognizedText = "HELLO TEXT"
            image.sentAsImage = true
            try await f.chats.save(ChatRecord(id: chatID, title: "Old", createdAt: Date(), updatedAt: Date(), blocks: [
                .user(id: "u1", text: "what is this", images: [image]), .assistant(id: "a2", text: "A sign.", modelName: "m"),
            ]))
            // Now the projector is gone, and the model loads text-only.
            try FileManager.default.removeItem(at: projector)
            await f.app.refreshModels()
            #expect(try f.model(AppFixture.small).projectorURL == nil)
            await f.app.select(model: try f.model(AppFixture.small))
            #expect(!f.app.loadedCanSeeImages)
            await f.app.refreshChatList()
            await f.app.open(chatID)
            let session = try #require(f.app.current)
            #expect(session.id == chatID)
            session.send("and now?")
            _ = await waitUntil { !session.isGenerating }
            let lines = (try String(contentsOf: record, encoding: .utf8)).split(separator: "\n")
            let last = try #require(lines.last)
            let json = try #require(try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
            let messages = try #require(json["messages"] as? [[String: Any]])
            for message in messages { #expect(message["imagePaths"] == nil, "no images go to a model that cannot see") }
            let first = try #require(messages.first { $0["role"] as? String == "user" })
            #expect((first["content"] as? String)?.contains("[Text read from image \"pic.png\":]\nHELLO TEXT") == true)
            // And the badge now says what that send carried.
            guard case .user(_, _, let images) = session.log.blocks[0] else { Issue.record("no user block"); return }
            #expect(images[0].sentAsImage == false)
        }
    }
}
