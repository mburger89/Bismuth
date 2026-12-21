import BismuthCore
import CoreGraphics
import Foundation
import Testing
@testable import BismuthKit

/// The real `bismuth-engine-mlx` and a real MLX model (Qwen3.5 4B 4-bit) through the app: the tool loop, the local
/// server, and pictures (the attachment intake, the scaled copies, the engine client and the real helper). Gated by `BISMUTH_LIVE=1`; needs `BISMUTH_LIVE_MLX_MODEL` (the model folder). Takes the GPU, so run it under
/// the shared lock, one test at a time:
/// `swift build -c release --product bismuth-engine --product bismuth-engine-mlx &&
///  BISMUTH_LIVE=1 BISMUTH_LIVE_MLX_MODEL=<folder> swift test --no-parallel --filter LiveMLXAppTests`.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"))
struct LiveMLXAppTests {
    static var modelPath: String { ProcessInfo.processInfo.environment["BISMUTH_LIVE_MLX_MODEL"] ?? "" }

    private static func buildProduct(_ name: String, envKey: String, filePath: String) -> URL {
        if let path = ProcessInfo.processInfo.environment[envKey], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for flavour in ["release", "debug"] {
            let url = root.appendingPathComponent(".build/\(flavour)/\(name)")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return root.appendingPathComponent(".build/release/\(name)")
    }

    private static func ggufEngineURL(filePath: String = #filePath) -> URL {
        buildProduct("bismuth-engine", envKey: "BISMUTH_ENGINE_PATH", filePath: filePath)
    }

    private static func mlxEngineURL(filePath: String = #filePath) -> URL {
        buildProduct("bismuth-engine-mlx", envKey: "BISMUTH_MLX_ENGINE_PATH", filePath: filePath)
    }

    private struct Skip: Error, CustomStringConvertible { var description: String; init(_ d: String) { description = d } }

    @MainActor private struct Rig {
        let root: URL
        let app: AppModel
        let model: ModelEntry
        var recorded: URL { root.appendingPathComponent("params.jsonl") }

        func finish() async {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// An app on a temp data root whose catalog also scans the parent folder of the MLX model (read-only). With `textOnlyFake`
    /// the GGUF side is the fake engine (no model, `canSeeImages` false, every request recorded to the returned file) and the
    /// catalog also holds a made-up text-only GGUF, so a chat can be switched to a model that cannot see without a second
    /// big model. The MLX side stays the real helper.
    private func makeRig(textOnlyFake: Bool = false, tools: Bool = true) async throws -> Rig {
        guard !Self.modelPath.isEmpty else { throw Skip("set BISMUTH_LIVE_MLX_MODEL") }
        let modelURL = URL(fileURLWithPath: Self.modelPath).resolvingSymlinksInPath()
        let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-live-mlx-\(UUID().uuidString)", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        var folders = [modelURL.deletingLastPathComponent()]
        var engine = EngineClient(executable: Self.ggufEngineURL())
        let recorded = root.appendingPathComponent("params.jsonl")
        if textOnlyFake {
            let models = root.appendingPathComponent("fake-models", isDirectory: true)
            try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
            try GGUFWriter.write(to: models.appendingPathComponent("textonly-fake.gguf"), name: "Textonly Fake", fileSize: 50 << 20)
            folders.append(models)
            let script: [String: Any] = ["tokens": ["Noted."], "canSeeImages": false, "recordParamsTo": recorded.path]
            let text = String(decoding: try JSONSerialization.data(withJSONObject: script), as: UTF8.self)
            engine = EngineClient(executable: try fakeEngineURL(), environment: ["BISMUTH_FAKE_SCRIPT": text])
        }
        let roots = ModelRoots(extraFolders: folders)
        let catalog = ModelCatalog(roots: roots, cacheFile: root.appendingPathComponent("catalog.json"))
        let app = AppModel(
            engine: engine, catalog: catalog,
            chats: ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true)),
            settings: SettingsStore(file: root.appendingPathComponent("settings.json")), budget: makeMemoryBudget(),
            permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root),
            tools: ToolRegistry(tools: tools ? [ReadFileTool(), ListDirectoryTool()] : []),
            dataDirectory: data, toolHome: root, secrets: MemorySecretStore(),
            serveStore: ServeStore(file: root.appendingPathComponent("serve.json")), serveSecrets: MemorySecretStore(),
            mlxEngine: Self.mlxEngineURL())
        await app.refreshModels()
        guard let model = app.models.first(where: { $0.fileURL.resolvingSymlinksInPath().path == modelURL.path }), !model.isOffline else {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw Skip("MLX model \(modelURL.path) not found in the catalog or offline")
        }
        return Rig(root: root, app: app, model: model)
    }

    @Test func mlxRunsAToolThroughTheToolLoop() async throws {
        let rig = try await makeRig()
        var passedOn: Int?
        do {
            // A trusted session, as LiveToolTests does. Relative paths resolve in the chat's own work folder, so the
            // secret file is written there once the chat exists.
            var settings = rig.app.modelSettings(for: rig.model)
            settings.contextLength = 16_384
            settings.thinking = false
            rig.app.updateByHand(settings, for: rig.model)
            await rig.app.select(model: rig.model)
            #expect(rig.app.loadedModelID == rig.model.id, "the model should be loaded")
            for attempt in 1...3 where passedOn == nil {
                rig.app.newChat()
                let session = try #require(rig.app.current)
                session.permissionLevel = .trusted
                let work = BismuthPaths.workDirectory(chatID: session.id, environment: ["BISMUTH_DATA_DIR": rig.app.dataDirectory.path])
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                try "The secret word is MARMALADE.".write(to: work.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
                let started = ContinuousClock.now
                session.send("Read secret.txt and tell me the secret word.")
                _ = await waitUntil(timeout: .seconds(600)) { !session.isGenerating }
                if session.isGenerating { await session.stopAndWait() }
                let elapsed = ContinuousClock.now - started
                var ranRead = false
                var answer = ""
                for block in session.log.blocks {
                    switch block {
                    case .tool(_, let record):
                        print("LIVE_MLX_APP   call \(record.call.name) -> \(record.status) \((record.result ?? "").prefix(120))")
                        if record.call.name == "read_file", record.result != nil { ranRead = true }
                    case .assistantText(_, let text, _): answer = text
                    default: break
                    }
                }
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                print("LIVE_MLX_APP attempt \(attempt) took \(String(format: "%.1f", seconds)) s; answer: \(answer.prefix(300).replacingOccurrences(of: "\n", with: " | "))")
                if ranRead, answer.lowercased().contains("marmalade") { passedOn = attempt }
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
        print("LIVE_MLX_APP passedOnAttempt=\(passedOn.map(String.init) ?? "none")")
        #expect(passedOn != nil, "no read_file call plus MARMALADE in the answer within 3 attempts")
    }

    @Test func mlxServesAChatCompletion() async throws {
        let rig = try await makeRig()
        do {
            var settings = rig.app.modelSettings(for: rig.model)
            settings.contextLength = 16_384
            rig.app.updateByHand(settings, for: rig.model)
            await rig.app.select(model: rig.model)
            let port = try await rig.app.startServing(port: 0, requiredKey: nil)
            let slug = try #require(rig.app.serveSlugs()[rig.model.id])
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 600
            let body: [String: Any] = ["model": slug, "messages": [["role": "user", "content": "Say hi."]], "max_tokens": 64, "reasoning_effort": "none"]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            print("LIVE_MLX_APP serve status \(String(describing: status)) body \(String(decoding: data.prefix(400), as: UTF8.self))")
            #expect(status == 200)
            let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let choices = try #require(json["choices"] as? [[String: Any]])
            let message = try #require(choices.first?["message"] as? [String: Any])
            let content = try #require(message["content"] as? String)
            #expect(!content.isEmpty)
            await rig.app.stopServing()
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
    }

    // MARK: Pictures

    /// A text-free picture: a `shape` ("square" or "circle") in `colour` on `background`, in the middle.
    nonisolated private static func shapeFixture(_ name: String, in directory: URL, width: Int, height: Int, background: (CGFloat, CGFloat, CGFloat),
                                                 colour: (CGFloat, CGFloat, CGFloat), circle: Bool = false) throws -> URL {
        try LiveImageTests.writePNG(name, in: directory, width: width, height: height) { context in
            context.setFillColor(CGColor(red: background.0, green: background.1, blue: background.2, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(CGColor(red: colour.0, green: colour.1, blue: colour.2, alpha: 1))
            let side = CGFloat(min(width, height)) * 0.6
            let box = CGRect(x: (CGFloat(width) - side) / 2, y: (CGFloat(height) - side) / 2, width: side, height: side)
            if circle { context.fillEllipse(in: box) } else { context.fill(box) }
        }
    }

    private static let yellow: (CGFloat, CGFloat, CGFloat) = (1, 0.9, 0.1)
    private static let green: (CGFloat, CGFloat, CGFloat) = (0.05, 0.6, 0.1)
    private static let white: (CGFloat, CGFloat, CGFloat) = (1, 1, 1)
    private static let purple: (CGFloat, CGFloat, CGFloat) = (0.55, 0.1, 0.75)

    private func loadModel(_ rig: Rig, contextLength: Int = 16_384) async {
        var settings = rig.app.modelSettings(for: rig.model)
        settings.contextLength = contextLength
        settings.thinking = false
        rig.app.updateByHand(settings, for: rig.model)
        await rig.app.select(model: rig.model)
    }

    /// Attaches `images` through the composer, types `question`, sends and waits for the reply.
    private func ask(_ rig: Rig, images: [URL], question: String, newChat: Bool = true) async throws
        -> (answer: String, notices: [String], seconds: Double, session: ChatSession) {
        if newChat { rig.app.newChat() }
        let session = try #require(rig.app.current)
        let composer = session.ui.composer
        composer.host = session
        composer.attach(files: images)
        _ = await waitUntil(timeout: .seconds(120)) { !composer.isBusy }
        #expect(composer.attachments.count == images.count, "every picture should be attached")
        composer.replaceDraft(question, caret: question.count)
        let started = ContinuousClock.now
        composer.send()
        _ = await waitUntil(timeout: .seconds(30)) { session.isGenerating || !session.log.blocks.isEmpty }
        _ = await waitUntil(timeout: .seconds(150)) { !session.isGenerating }
        if session.isGenerating { print("LIVE_MLX_PICTURES reply still running after 150 s; stopping it"); await session.stopAndWait() }
        let elapsed = ContinuousClock.now - started
        var answer = "", notices: [String] = []
        for block in session.log.blocks {
            switch block {
            case .assistantText(_, let text, _): answer = text
            case .notice(_, _, let text): notices.append(text)
            default: break
            }
        }
        return (answer, notices, Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18, session)
    }

    // The picture-question tests below use a rig without tools. With tools on, Qwen3.5 sometimes answers a picture question
    // with a read_file call on a made-up path (13 of 40 at the app's own sampling); the app then waits for the user to approve
    // it, which looks like a hung reply in a test.

    /// A picture attached in the composer is answered about, and what the load reported about pictures reached the app. The
    /// pictures are text-free, so the answer can only come from looking.
    @Test func mlxAnswersAboutAnAttachedPicture() async throws {
        let rig = try await makeRig(tools: false)
        var passedOn: Int?
        do {
            await loadModel(rig)
            #expect(rig.app.loadedModelID == rig.model.id, "the model should be loaded")
            #expect(rig.app.loadedCanSeeImages, "the load result should say the model can see")
            #expect(rig.app.loadedImageMinTokens > 0, "the load result should carry the picture minimum")
            #expect(rig.app.loadedImageTokenPixels == 32, "Qwen3.5 reads 32 pixels a token on a side")
            #expect(rig.app.loadedImageMaxTokens == 1_280, "the load result should carry the picture maximum")
            print("LIVE_MLX_PICTURES load: canSee=\(rig.app.loadedCanSeeImages) minTokens=\(rig.app.loadedImageMinTokens) maxTokens=\(rig.app.loadedImageMaxTokens) tokenPixels=\(rig.app.loadedImageTokenPixels)")
            let picture = try Self.shapeFixture("green-square.png", in: rig.root, width: 448, height: 252, background: Self.yellow, colour: Self.green)
            for attempt in 1...2 where passedOn == nil {
                let result = try await ask(rig, images: [picture], question: "What colour is the square in this picture? Answer in one word.")
                print("LIVE_MLX_PICTURES attached attempt \(attempt) took \(String(format: "%.1f", result.seconds)) s, notices \(result.notices)")
                print("LIVE_MLX_PICTURES   answer: \(result.answer.prefix(300).replacingOccurrences(of: "\n", with: " | "))")
                if result.answer.lowercased().contains("green") { passedOn = attempt }
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
        #expect(passedOn != nil, "the answer did not say green in 2 attempts")
    }

    /// The app's own estimate of what a picture costs matches the counts the helper returns (within about 10 %), for a small
    /// picture (raised to the minimum), a wide one and a big square (both scaled down to 1,344 on their longest side).
    @Test func mlxPictureCostEstimateMatchesTheHelper() async throws {
        let rig = try await makeRig(tools: false)
        do {
            await loadModel(rig)
            let small = try Self.shapeFixture("small.png", in: rig.root, width: 448, height: 252, background: Self.white, colour: Self.purple, circle: true)
            let large = try Self.shapeFixture("large.png", in: rig.root, width: 1_600, height: 900, background: Self.yellow, colour: Self.green)
            let tall = try Self.shapeFixture("tall.png", in: rig.root, width: 1_500, height: 1_500, background: Self.white, colour: Self.green, circle: true)
            let result = try await ask(rig, images: [small, large, tall], question: "Say OK.")
            print("LIVE_MLX_PICTURES cost run took \(String(format: "%.1f", result.seconds)) s, answer \(result.answer.prefix(80)), notices \(result.notices)")
            // What the app priced each picture at, from its own policy, against what the helper counted for the sent path.
            let images = result.session.log.blocks.flatMap { block -> [ImageAttachment] in
                if case .user(_, _, let images) = block { return images } else { return [] }
            }
            #expect(images.count == 3)
            let costs = rig.app.currentImageCosts
            let measured = rig.app.imageCosts
            #expect(measured.count == 3, "the helper should have reported a count per picture, got \(measured)")
            let paths = await ChatSession.resolveImages(blocks: result.session.log.blocks, length: rig.app.imageContextLength, chatID: result.session.id,
                                                        costs: ImageCosts(minimum: costs.minimum, tokenPixels: costs.tokenPixels),
                                                        attachments: rig.app.attachmentStore, snapshots: nil)
            for image in images {
                let path = try #require(paths.0[image.id], "no sent path for \(image.name)")
                let side = ImagePolicy.sendLongestSide(image, contextLength: rig.app.imageContextLength, minimum: costs.minimum, tokenPixels: costs.tokenPixels)
                let estimate = max(ImagePolicy.estimatedTokens(image, longestSide: side, tokenPixels: costs.tokenPixels, maximum: costs.maximum), costs.minimum)
                let real = try #require(measured[path], "no count for \(path)")
                let off = abs(Double(estimate) - Double(real)) / Double(real)
                print("LIVE_MLX_PICTURES cost \(image.pixelWidth)x\(image.pixelHeight): estimate \(estimate), helper \(real), off \(String(format: "%.1f", off * 100)) %")
                #expect(off <= 0.10, "estimate \(estimate) against the helper's \(real)")
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
    }

    /// `read_file` on a picture shows it to the model: the answer needs the colour, and the picture has no text.
    @Test func mlxSeesAPictureReadWithReadFile() async throws {
        let rig = try await makeRig()
        var passedOn: Int?
        do {
            await loadModel(rig)
            for attempt in 1...3 where passedOn == nil {
                rig.app.newChat()
                let session = try #require(rig.app.current)
                session.permissionLevel = .trusted
                let work = BismuthPaths.workDirectory(chatID: session.id, environment: ["BISMUTH_DATA_DIR": rig.app.dataDirectory.path])
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                _ = try Self.shapeFixture("picture.png", in: work, width: 640, height: 360, background: Self.white, colour: Self.purple)
                let started = ContinuousClock.now
                session.send("Use the read_file tool on picture.png, then tell me the colour of the square in it. One word.")
                _ = await waitUntil(timeout: .seconds(600)) { !session.isGenerating }
                if session.isGenerating { await session.stopAndWait() }
                let elapsed = ContinuousClock.now - started
                var ranRead = false, shown = false, answer = ""
                for block in session.log.blocks {
                    switch block {
                    case .tool(_, let record):
                        print("LIVE_MLX_PICTURES   call \(record.call.name) -> \(record.status), modelImage \(String(describing: record.modelImage)) \((record.result ?? "").prefix(100))")
                        if record.call.name == "read_file", record.result != nil { ranRead = true; shown = shown || record.hasModelImage }
                    case .assistantText(_, let text, _): answer = text
                    default: break
                    }
                }
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                print("LIVE_MLX_PICTURES read_file attempt \(attempt) took \(String(format: "%.1f", seconds)) s; picture shown to the model \(shown); answer: \(answer.prefix(200).replacingOccurrences(of: "\n", with: " | "))")
                if ranRead, shown, answer.lowercased().contains("purple") || answer.lowercased().contains("violet") { passedOn = attempt }
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
        #expect(passedOn != nil, "no read_file call on the picture plus purple in the answer within 3 attempts")
    }

    /// A chat with a picture, answered by the MLX model, then switched to a text-only model (a made-up GGUF on the fake
    /// engine): the next request carries the text read from the picture and no picture path.
    @Test func mlxChatWithAPictureSwitchedToATextOnlyModelSendsTheText() async throws {
        let rig = try await makeRig(textOnlyFake: true, tools: false)
        do {
            await loadModel(rig)
            let screenshot = try LiveImageTests.errorFixture(in: rig.root)
            let first = try await ask(rig, images: [screenshot], question: "What error code is in this screenshot?")
            print("LIVE_MLX_PICTURES switch: MLX answered in \(String(format: "%.1f", first.seconds)) s: \(first.answer.prefix(200).replacingOccurrences(of: "\n", with: " | "))")
            #expect(!first.answer.isEmpty)
            let textOnly = try #require(rig.app.models.first { $0.fileURL.lastPathComponent == "textonly-fake.gguf" && !$0.isOffline })
            await rig.app.select(model: textOnly)
            #expect(rig.app.loadedModelID == textOnly.id)
            #expect(!rig.app.loadedCanSeeImages)
            let session = try #require(rig.app.current)
            session.send("And which part of the disk is full?")
            _ = await waitUntil(timeout: .seconds(60)) { !session.isGenerating }
            let lines = try String(contentsOf: rig.recorded, encoding: .utf8).split(separator: "\n")
            let lastLine = try #require(lines.last)
            let params = try #require(try JSONSerialization.jsonObject(with: Data(lastLine.utf8)) as? [String: Any])
            let messages = try #require(params["messages"] as? [[String: Any]])
            let user = try #require(messages.first { $0["role"] as? String == "user" })
            let content = user["content"] as? String ?? ""
            print("LIVE_MLX_PICTURES switch: text-only model got: \(content.prefix(240).replacingOccurrences(of: "\n", with: " | "))")
            #expect(content.contains("Text read from image"))
            #expect(content.contains("0xBEEF"))
            #expect(messages.allSatisfy { ($0["imagePaths"] as? [String] ?? []).isEmpty }, "no picture goes to a model that cannot see")
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
    }
}
