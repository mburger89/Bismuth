import BismuthCore
@testable import BismuthKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// Image questions through the app's own path (`AppModel`, `ChatSession`, the composer: recognition and intake) on the real
/// `bismuth-engine` and real models. Gated by `BISMUTH_LIVE=1`; run one test at a time:
/// `swift build -c release -Xswiftc -enable-testing --product bismuth-engine &&
///  BISMUTH_LIVE=1 swift test -c release -Xswiftc -enable-testing --filter LiveImageTests/<test name>`.
/// `BISMUTH_ENGINE_PATH` overrides the engine. `BISMUTH_TEST_VISION_MODEL` is a path to a vision GGUF with an `mmproj*.gguf`
/// beside it (used by the small-vision-model tests). The Qwen3.6 tests need its projector: run "Get image support" in the
/// app first (the tests read Bismuth's own `Projectors/index.json`, read-only), or point `BISMUTH_TEST_PROJECTOR` at a
/// projector file. A missing model or projector skips the test.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"))
struct LiveImageTests {
    static let errorQuestion = "What error code is in this screenshot?"
    static let buttonQuestion = "What colour is the dialog's button?"

    // MARK: Fixtures, drawn at test time

    /// A PNG of `width` by `height` drawn by `draw`, written into `directory`.
    nonisolated static func writePNG(_ name: String, in directory: URL, width: Int, height: Int,
                                     draw: (CGContext) -> Void) throws -> URL {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        draw(context)
        let image = try #require(context.makeImage())
        let url = directory.appendingPathComponent(name)
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    nonisolated static func drawText(_ text: String, size: CGFloat, color: CGColor, at point: CGPoint, in context: CGContext) {
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
        let attributes: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorFromContextAttributeName: true]
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary))
        context.setFillColor(color)
        context.textPosition = point
        CTLineDraw(line, context)
    }

    /// Black text on white: `ERROR 0xBEEF: disk full`.
    nonisolated static func errorFixture(in directory: URL) throws -> URL {
        try writePNG("error-screenshot.png", in: directory, width: 960, height: 240) { context in
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 960, height: 240))
            drawText("ERROR 0xBEEF: disk full", size: 64, color: CGColor(red: 0, green: 0, blue: 0, alpha: 1),
                     at: CGPoint(x: 30, y: 90), in: context)
        }
    }

    /// A grey dialog with a title and one big red button labelled "OK".
    nonisolated static func buttonFixture(in directory: URL) throws -> URL {
        try writePNG("dialog.png", in: directory, width: 800, height: 500) { context in
            context.setFillColor(CGColor(red: 0.92, green: 0.92, blue: 0.92, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 500))
            drawText("Save changes?", size: 48, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1),
                     at: CGPoint(x: 60, y: 380), in: context)
            context.setFillColor(CGColor(red: 0.85, green: 0.05, blue: 0.05, alpha: 1))
            context.addPath(CGPath(roundedRect: CGRect(x: 250, y: 90, width: 300, height: 130), cornerWidth: 24, cornerHeight: 24,
                                   transform: nil))
            context.fillPath()
            drawText("OK", size: 64, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1), at: CGPoint(x: 355, y: 130), in: context)
        }
    }

    // MARK: Rig

    private static func engineURL(filePath: String = #filePath) -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for flavour in ["release", "debug"] {
            let url = root.appendingPathComponent(".build/\(flavour)/bismuth-engine")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return root.appendingPathComponent(".build/release/bismuth-engine")
    }

    /// The models found at test-plan time (only when `BISMUTH_LIVE=1`), with Bismuth's own projector index read-only.
    nonisolated static let liveModels: [ModelEntry] = {
        guard ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1" else { return [] }
        let temp = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-live-scan-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        return ModelCatalog(roots: ModelRoots.standard(home: FileManager.default.homeDirectoryForCurrentUser),
                            cacheFile: temp.appendingPathComponent("catalog.json"),
                            projectorIndex: realProjectorIndex).scan()
    }()

    nonisolated static var realProjectorIndex: ProjectorIndex {
        ProjectorIndex(file: BismuthPaths.projectorsDirectory().appendingPathComponent("index.json"))
    }

    nonisolated static func matches(_ model: ModelEntry, _ text: String) -> Bool {
        model.id.lowercased().contains(text) || model.displayName.lowercased().contains(text)
    }

    nonisolated static let nemotronModel: ModelEntry? = liveModels.first { matches($0, "nemotron-3-nano-4b") && !$0.isOffline }
    nonisolated static let qwen36Model: ModelEntry? = liveModels.first { matches($0, "qwen3.6-35b") && !$0.isOffline }

    /// `BISMUTH_TEST_PROJECTOR`, when it names an existing file.
    nonisolated static let projectorOverride: URL? = {
        guard let path = ProcessInfo.processInfo.environment["BISMUTH_TEST_PROJECTOR"], !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }()

    /// Qwen3.6's projector: `BISMUTH_TEST_PROJECTOR`, else the one Bismuth's index has for the model ("Get image support").
    /// Nil when the model or the projector is missing.
    nonisolated static let qwen36Projector: URL? = qwen36Model.flatMap { projectorOverride ?? $0.projectorURL }

    /// The vision model named by `BISMUTH_TEST_VISION_MODEL`, when its file and an `mmproj*.gguf` beside it exist.
    nonisolated static let smallVisionModel: URL? = {
        guard let path = ProcessInfo.processInfo.environment["BISMUTH_TEST_VISION_MODEL"], !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else { return nil }
        let url = URL(fileURLWithPath: path)
        return hasProjector(beside: url) ? url : nil
    }()

    nonisolated private static func hasProjector(beside model: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: model.deletingLastPathComponent().path)) ?? []
        return names.contains { $0.hasPrefix("mmproj") && $0.hasSuffix(".gguf") }
    }

    private struct RigError: Error, CustomStringConvertible { var description: String }

    @MainActor private struct Rig {
        let root: URL
        let app: AppModel
        let model: ModelEntry
        func finish() async {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// An app on the real engine, with `extraFolder` added to the catalog roots when given and a temp data directory.
    private func makeRig(modelMatch: String, extraFolder: URL? = nil, requireProjector: Bool = false) async throws -> Rig {
        let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var roots = ModelRoots.standard(home: FileManager.default.homeDirectoryForCurrentUser)
        if let extraFolder { roots.extraFolders = [extraFolder] }
        var index = Self.realProjectorIndex   // read-only here: nothing in this rig downloads
        if let override = Self.projectorOverride, let qwen = Self.qwen36Model, modelMatch == "qwen3.6-35b" {
            // A projector given by path goes into a throw-away index in the rig's own folder.
            index = ProjectorIndex(file: root.appendingPathComponent("projectors/index.json"))
            try index.record(override, for: qwen)
        }
        let catalog = ModelCatalog(roots: roots, cacheFile: root.appendingPathComponent("catalog.json"), projectorIndex: index)
        let app = AppModel(
            engine: EngineClient(executable: Self.engineURL()), catalog: catalog,
            chats: ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true)),
            settings: SettingsStore(file: root.appendingPathComponent("settings.json")),
            budget: makeMemoryBudget(),
            permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root),
            tools: ToolRegistry(tools: []), dataDirectory: root.appendingPathComponent("data", isDirectory: true), toolHome: root)
        await app.refreshModels()
        // The tests are gated on these conditions, so a miss here is a real failure.
        guard let model = app.models.first(where: { Self.matches($0, modelMatch) }),
              !model.isOffline, !requireProjector || model.projectorURL != nil else {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw RigError(description: "model \(modelMatch) not found, offline or without its projector")
        }
        return Rig(root: root, app: app, model: model)
    }

    /// Attaches `image` through the composer, types `question`, sends, and waits for the reply. Returns the reply, the notices
    /// and the seconds taken.
    private func ask(_ rig: Rig, image: URL, question: String, timeout: Duration = .seconds(600)) async throws
        -> (answer: String, notices: [String], badge: String, seconds: Double) {
        rig.app.newChat()
        let session = try #require(rig.app.current)
        let composer = session.ui.composer
        composer.host = session
        composer.attach(files: [image])
        _ = await waitUntil(timeout: .seconds(120)) { !composer.isBusy }
        #expect(composer.attachments.count == 1, "the image should be attached")
        composer.replaceDraft(question, caret: question.count)
        let started = ContinuousClock.now
        composer.send()
        _ = await waitUntil(timeout: .seconds(30)) { session.isGenerating || !session.log.blocks.isEmpty }
        _ = await waitUntil(timeout: timeout) { !session.isGenerating }
        if session.isGenerating { await session.stopAndWait() }
        let elapsed = ContinuousClock.now - started
        var answer = "", notices: [String] = [], badge = "none"
        for block in session.log.blocks {
            switch block {
            case .assistantText(_, let text, _): answer = text
            case .notice(_, _, let text): notices.append(text)
            case .user(_, _, let images): badge = images.first.map { "sentAsImage=\(String(describing: $0.sentAsImage)) recognised=\(($0.recognizedText ?? "nil").replacingOccurrences(of: "\n", with: " | "))" } ?? "none"
            default: break
            }
        }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return (answer, notices, badge, seconds)
    }

    /// Two attempts, each in a new chat; passes when the reply contains `expected` (case-insensitive).
    private func check(label: String, modelMatch: String, extraFolder: URL? = nil, requireProjector: Bool = false,
                       fixture: (URL) throws -> URL, question: String, expected: String) async throws {
        let rig = try await makeRig(modelMatch: modelMatch, extraFolder: extraFolder, requireProjector: requireProjector)
        var passedOn: Int?
        do {
            await rig.app.select(model: rig.model)
            #expect(rig.app.loadedModelID == rig.model.id, "the model should be loaded")
            let image = try fixture(rig.root)
            for attempt in 1...2 where passedOn == nil {
                let result = try await ask(rig, image: image, question: question)
                print("LIVE_IMAGES \(label) attempt \(attempt) took \(String(format: "%.1f", result.seconds)) s, \(result.badge), notices \(result.notices)")
                print("LIVE_IMAGES   answer: \(result.answer.prefix(400).replacingOccurrences(of: "\n", with: " | "))")
                if result.answer.lowercased().contains(expected.lowercased()) { passedOn = attempt }
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
        print("LIVE_IMAGES \(label) passedOnAttempt=\(passedOn.map(String.init) ?? "none")")
        #expect(passedOn != nil, "\(label): the reply did not contain \(expected) in 2 attempts")
    }

    // MARK: Tests

    /// A text-only model gets the text read from the screenshot.
    @Test(.enabled(if: LiveImageTests.nemotronModel != nil))
    func nemotronReadsTheErrorCodeFromRecognisedText() async throws {
        try await check(label: "nemotron-4b error code", modelMatch: "nemotron-3-nano-4b",
                        fixture: { try Self.errorFixture(in: $0) }, question: Self.errorQuestion, expected: "0xBEEF")
    }

    /// Qwen3.6 with its projector sees the image and also gets the recognised text. Needs about 26 GB free and the projector
    /// ("Get image support" in the app, or `BISMUTH_TEST_PROJECTOR`).
    @Test(.enabled(if: LiveImageTests.qwen36Projector != nil))
    func qwen36ReadsTheErrorCode() async throws {
        try await check(label: "qwen3.6-35b error code", modelMatch: "qwen3.6-35b", requireProjector: true,
                        fixture: { try Self.errorFixture(in: $0) }, question: Self.errorQuestion, expected: "0xBEEF")
    }

    @Test(.enabled(if: LiveImageTests.qwen36Projector != nil))
    func qwen36SeesTheRedButton() async throws {
        try await check(label: "qwen3.6-35b button colour", modelMatch: "qwen3.6-35b", requireProjector: true,
                        fixture: { try Self.buttonFixture(in: $0) }, question: Self.buttonQuestion, expected: "red")
    }

    /// The small vision model gets the image and the recognised text; the text should rescue its misread of the hex code.
    @Test(.enabled(if: LiveImageTests.smallVisionModel != nil))
    func smallVisionModelReadsTheErrorCode() async throws {
        let model = try #require(Self.smallVisionModel)
        try await check(label: "small-vision error code", modelMatch: model.deletingPathExtension().lastPathComponent.lowercased(),
                        extraFolder: model.deletingLastPathComponent(), requireProjector: true,
                        fixture: { try Self.errorFixture(in: $0) }, question: Self.errorQuestion, expected: "0xBEEF")
    }

    @Test(.enabled(if: LiveImageTests.smallVisionModel != nil))
    func smallVisionModelSeesTheRedButton() async throws {
        let model = try #require(Self.smallVisionModel)
        try await check(label: "small-vision button colour", modelMatch: model.deletingPathExtension().lastPathComponent.lowercased(),
                        extraFolder: model.deletingLastPathComponent(), requireProjector: true,
                        fixture: { try Self.buttonFixture(in: $0) }, question: Self.buttonQuestion, expected: "red")
    }
}
