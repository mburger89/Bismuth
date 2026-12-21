import AVFoundation
@testable import BismuthCore
@testable import BismuthKit
import CoreGraphics
import CoreText
import Foundation
import Testing

/// Videos in chats, through the app's own session (`AppModel` and `ChatSession`, the composer, the real tool turn) and a real
/// engine helper. Gated by `BISMUTH_LIVE=1`, and by `BISMUTH_LIVE_VIDEO_ENGINE` = `gguf` or `mlx`:
///   gguf: `BISMUTH_TEST_VIDEO_MODEL` (the model file) and `BISMUTH_TEST_VIDEO_PROJECTOR` (its mmproj file)
///   mlx:  `BISMUTH_LIVE_MLX_MODEL` (the model folder)
/// `BISMUTH_LIVE_VIDEO_RUNS` sets the chats per question (default 5); `BISMUTH_LIVE_VIDEO_WHEN=seconds` makes the question say
/// "N seconds in" where it would say a clock time. Takes the GPU: run under the shared lock, one test at a
/// time. Nothing is read from or written to a model library; files are made in a temp folder and removed afterwards. Every wait
/// has a limit, and a reply that does not end is cancelled and reported.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1" && ["gguf", "mlx"].contains(ProcessInfo.processInfo.environment["BISMUTH_LIVE_VIDEO_ENGINE"] ?? ""))) struct LiveVideoChatTests {
    nonisolated static var environment: [String: String] { ProcessInfo.processInfo.environment }
    nonisolated static var engineKind: String { environment["BISMUTH_LIVE_VIDEO_ENGINE"] ?? "" }
    nonisolated static var modelPath: String {
        engineKind == "mlx" ? environment["BISMUTH_LIVE_MLX_MODEL"] ?? "" : environment["BISMUTH_TEST_VIDEO_MODEL"] ?? ""
    }
    nonisolated static var configured: Bool {
        environment["BISMUTH_LIVE"] == "1" && ["gguf", "mlx"].contains(engineKind) && FileManager.default.fileExists(atPath: modelPath)
    }
    nonisolated static var runs: Int { Int(environment["BISMUTH_LIVE_VIDEO_RUNS"] ?? "") ?? 5 }

    private static func product(_ name: String, key: String, filePath: String) -> URL {
        if let path = environment[key], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return root.appendingPathComponent(".build/debug/\(name)")
    }

    // MARK: rig

    @MainActor struct Rig {
        let root: URL
        let app: AppModel
        let model: ModelEntry
        let context: Int
        var work: URL { root.appendingPathComponent("data", isDirectory: true) }
        func finish() async {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeRig(context: Int = 16_384, filePath: String = #filePath) async throws -> Rig {
        setvbuf(stdout, nil, _IOLBF, 0)  // lines show up while a long run is still going
        let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-live-videochat-\(UUID().uuidString)", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let modelURL = URL(fileURLWithPath: Self.modelPath).resolvingSymlinksInPath()
        var folder = modelURL.deletingLastPathComponent()
        if Self.engineKind == "gguf" {
            // The catalog finds a projector beside the model: link both into one temp folder (links only, nothing is copied).
            folder = root.appendingPathComponent("models", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(URL(fileURLWithPath: Self.modelPath).lastPathComponent), withDestinationURL: modelURL)
            if let projector = Self.environment["BISMUTH_TEST_VIDEO_PROJECTOR"], !projector.isEmpty {
                try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("mmproj-F16.gguf"),
                                                           withDestinationURL: URL(fileURLWithPath: projector).resolvingSymlinksInPath())
            }
        }
        let catalog = ModelCatalog(roots: ModelRoots(extraFolders: [folder]), cacheFile: root.appendingPathComponent("catalog.json"))
        let engine = EngineClient(executable: Self.product("bismuth-engine", key: "BISMUTH_ENGINE_PATH", filePath: filePath),
                                  environment: ["BISMUTH_ENGINE_DEBUG": "1"])
        let app = AppModel(
            engine: engine, catalog: catalog,
            chats: ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true)),
            settings: SettingsStore(file: root.appendingPathComponent("settings.json")), budget: makeMemoryBudget(),
            permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root),
            tools: ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool(), WatchVideoTool()]),
            dataDirectory: data, toolHome: root, secrets: MemorySecretStore(),
            serveStore: ServeStore(file: root.appendingPathComponent("serve.json")), serveSecrets: MemorySecretStore(),
            mlxEngine: Self.product("bismuth-engine-mlx", key: "BISMUTH_MLX_ENGINE_PATH", filePath: filePath))
        await app.refreshModels()
        let wanted = Self.engineKind == "gguf" ? folder.path : modelURL.path
        guard let model = app.models.first(where: { !$0.isOffline && ($0.fileURL.path.hasPrefix(wanted) || $0.fileURL.resolvingSymlinksInPath().path == modelURL.path) }) else {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw Skip("the model is not in the catalog or is offline; catalog has \(app.models.map { "\($0.fileURL.lastPathComponent) offline=\($0.isOffline)" })")
        }
        var settings = app.modelSettings(for: model)
        settings.contextLength = context
        settings.thinking = false
        app.updateByHand(settings, for: model)
        await app.select(model: model)
        guard app.loadedModelID == model.id, app.loadedCanSeeImages else {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw Skip("the model did not load with sight")
        }
        return Rig(root: root, app: app, model: model, context: context)
    }

    private struct Skip: Error, CustomStringConvertible { var description: String; init(_ d: String) { description = d } }

    // MARK: videos

    /// A `seconds`-long clip: a background that changes colour every 20 s, a square that moves, and (when `number` is set) that
    /// number in white digits at the lower left (small enough not to look like a scene cut) from `shownAt` for `shownFor` seconds. No other text.
    nonisolated static func writeNumberClip(seconds: Int, number: String?, shownAt: Double, shownFor: Double, to url: URL) async throws {
        let width = 640, height = 360
        // A very long clip is written at one frame a second, so a test of times past an hour stays cheap.
        let fps = seconds > 1_200 ? 1 : 8
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
                                                                           AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                          kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let palette: [(CGFloat, CGFloat, CGFloat)] = [(0.75, 0.2, 0.2), (0.2, 0.6, 0.25), (0.2, 0.3, 0.75), (0.8, 0.7, 0.2), (0.5, 0.25, 0.65)]
        let total = seconds * fps
        let space = CGColorSpaceCreateDeviceRGB()
        for frame in 0..<total {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let t = Double(frame) / Double(fps)
            if let context = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height, bitsPerComponent: 8,
                                       bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: space,
                                       bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                let colour = palette[Int(t / 20) % palette.count]
                context.setFillColor(CGColor(red: colour.0, green: colour.1, blue: colour.2, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
                context.fill(CGRect(x: CGFloat(Int(t * 20) % (width - 60)), y: 20, width: 40, height: 40))
                if let number, t >= shownAt, t < shownAt + shownFor {
                    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 64, nil)
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: number, attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): font,
                        NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true]))
                    let bounds = CTLineGetBoundsWithOptions(line, [])
                    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                    context.textPosition = CGPoint(x: 40 - bounds.minX, y: 280 - bounds.minY)
                    CTLineDraw(line, context)
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            guard adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(total), timescale: CMTimeScale(fps)))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// The moments a message with this video would carry, as the app plans them for this rig's model and context.
    private func plannedTimes(_ rig: Rig, source: URL) async throws -> [Double] {
        let chat = UUID()
        let store = AttachmentStore(root: rig.root.appendingPathComponent("preflight", isDirectory: true))
        let video = try await VideoIntake.ingest(source, name: source.lastPathComponent, chatID: chat, store: store)
        let blocks: [ChatBlock] = [.user(id: "u", text: "x", images: [video])]
        let (moments, _) = await ChatSession.resolveClips(blocks: blocks, length: rig.app.imageContextLength, chatID: chat,
                                                           costs: rig.app.currentImageCosts, attachments: store)
        return (moments[video.id] ?? []).map(\.seconds)
    }

    /// A four-minute clip whose number (shown for two seconds) falls where no sent moment is within a second of it: the first try is
    /// near 2:17, and each later one goes to the middle of the widest gap the previous plan left between 2:00 and 3:40.
    private func makeLongClip(_ rig: Rig, number: String) async throws -> (url: URL, at: Double, sent: [Double]) {
        var at = Self.firstTry
        var lastPlan: [Double] = []
        for _ in 0..<6 {
            let url = rig.root.appendingPathComponent("long.mp4")
            try? FileManager.default.removeItem(at: url)
            try await Self.writeNumberClip(seconds: Self.clipSeconds, number: number, shownAt: at, shownFor: 2, to: url)
            let times = try await plannedTimes(rig, source: url)
            lastPlan = times
            if !times.contains(where: { $0 > at - 1.5 && $0 < at + 3.0 }) { return (url, at, times) }
            let low = max(0, at - 17), high = at + 83
            let near = ([low] + times.filter { $0 > low && $0 < high } + [high]).sorted()
            let widest = zip(near, near.dropFirst()).max { $0.1 - $0.0 < $1.1 - $1.0 }
            guard let widest, widest.1 - widest.0 > 4.5 else { break }
            at = ((widest.0 + widest.1) / 2 - 1).rounded()
        }
        throw Skip("no moment-free time found for the number; last plan \(lastPlan.map { String(format: "%.1f", $0) })")
    }

    // MARK: one chat turn

    struct Call { var name: String; var arguments: String; var status: String; var result: String }
    struct Turn {
        var answer = ""
        var calls: [Call] = []
        var notices: [String] = []
        var asked = false
        var seconds = 0.0
        var hung = false
        /// The app paused the run because the model kept repeating one call.
        var pausedOnRepeat = false
        var results: [GenerateResult] = []
        var firstTextSeconds: Double?
        var loops: Bool { calls.count >= 6 || Dictionary(grouping: calls, by: { $0.name + $0.arguments }).values.contains { $0.count >= 3 } }
    }

    /// Attaches `files` through the composer, sends `text`, and waits (with a limit) for the reply and its tool turns to end.
    /// A tool question is answered with "allow once" and noted in `asked`.
    private func converse(_ session: ChatSession, text: String, files: [URL] = [], limit: Duration = .seconds(420)) async -> Turn {
        var turn = Turn()
        let composer = session.ui.composer
        composer.host = session
        if !files.isEmpty {
            composer.attach(files: files)
            _ = await waitUntil(timeout: .seconds(120)) { !composer.isBusy }
        }
        let start = session.log.blocks.count
        session.afterGenerate = { result in if let result { turn.results.append(result) } }
        composer.replaceDraft(text, caret: text.count)
        let began = ContinuousClock.now
        composer.send()
        func elapsed() -> Double { let d = ContinuousClock.now - began; return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }
        _ = await waitUntil(timeout: .seconds(30)) { session.isGenerating || session.log.blocks.count > start + 1 }
        let deadline = ContinuousClock.now + limit
        while session.isGenerating, ContinuousClock.now < deadline {
            if let id = session.approvals.keys.first { turn.asked = true; session.approve(id, always: false) }
            if turn.firstTextSeconds == nil, session.log.blocks.dropFirst(start).contains(where: {
                if case .assistantText(_, let t, _) = $0 { return !t.isEmpty } else { return false } }) {
                turn.firstTextSeconds = elapsed()
            }
            if session.log.blocks.dropFirst(start).contains(where: {
                if case .notice(_, _, let t) = $0 { return t.contains("repeating itself") } else { return false } }) {
                turn.pausedOnRepeat = true
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        if session.isGenerating { turn.hung = !turn.pausedOnRepeat; await session.stopAndWait() }
        turn.seconds = elapsed()
        session.afterGenerate = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        for block in session.log.blocks.dropFirst(start) {
            switch block {
            case .tool(_, let record):
                let args = (try? encoder.encode(record.call.arguments)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                turn.calls.append(Call(name: record.call.name, arguments: args, status: "\(record.status)", result: record.result ?? ""))
            case .assistantText(_, let t, _): turn.answer = t
            case .notice(_, _, let t): turn.notices.append(t)
            default: break
            }
        }
        return turn
    }

    private func report(_ label: String, _ run: Int, _ turn: Turn) {
        func flat(_ s: String, _ n: Int) -> String { String(s.prefix(n)).replacingOccurrences(of: "\n", with: " | ") }
        print("LIVEVIDEOCHAT \(Self.engineKind) \(label) #\(run): \(String(format: "%.1f", turn.seconds)) s, first text \(turn.firstTextSeconds.map { String(format: "%.1f s", $0) } ?? "-"), hung=\(turn.hung) pausedOnRepeat=\(turn.pausedOnRepeat) loops=\(turn.loops) asked=\(turn.asked)")
        for r in turn.results {
            print("LIVEVIDEOCHAT   request: promptTokens \(r.promptTokens), ttft \(Int(r.timeToFirstTokenMs)) ms, cached \(r.cachedPromptTokens.map(String.init) ?? "-"), generated \(r.generatedTokens), moments \(r.momentTokens ?? []) stop \(r.stopReason)")
        }
        for c in turn.calls { print("LIVEVIDEOCHAT   call \(c.name) \(c.arguments) -> \(c.status): \(flat(c.result, 140))") }
        for n in turn.notices { print("LIVEVIDEOCHAT   notice: \(flat(n, 200))") }
        print("LIVEVIDEOCHAT   answer: \(flat(turn.answer, 500))")
    }

    /// Seconds from "90", "1:30", "2:17.5" or a number.
    nonisolated private static func seconds(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")).split(separator: ":").compactMap { Double($0) }
        guard !parts.isEmpty else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    private func watchCalls(_ turn: Turn) -> [(path: String, start: Double?, end: Double?)] {
        turn.calls.filter { $0.name == "watch_video" }.map { call in
            let json = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any] ?? [:]
            func value(_ key: String) -> Double? {
                if let d = json[key] as? Double { return d }
                if let s = json[key] as? String { return Self.seconds(s) }
                return nil
            }
            return (json["path"] as? String ?? "", value("start"), value("end"))
        }
    }

    // MARK: (a) scenes

    /// A clip of four colours, four seconds each: the model names them in order, with times.
    @Test func aClipWithDifferentScenesIsFollowed() async throws {
        let rig = try await makeRig()
        var good = 0
        let runs = min(Self.runs, 3)
        do {
            let clip = rig.root.appendingPathComponent("scenes.mp4")
            try await LiveVideoTests.writeClip([(220, 30, 30), (30, 200, 40), (30, 40, 220), (230, 220, 30)], seconds: 4, width: 640, height: 360, to: clip)
            for run in 1...runs {
                rig.app.newChat()
                let session = try #require(rig.app.current)
                session.permissionLevel = .askFirst
                let turn = await converse(session, text: "What happens in this video? Name each scene in order and say when it starts.", files: [clip])
                report("scenes", run, turn)
                let lowered = turn.answer.lowercased()
                let order = ["red", "green", "blue", "yellow"].compactMap { lowered.range(of: $0)?.lowerBound }
                let ordered = order.count == 4 && order == order.sorted()
                print("LIVEVIDEOCHAT \(Self.engineKind) scenes #\(run): colours in order = \(ordered)")
                if ordered && !turn.hung { good += 1 }
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
        print("LIVEVIDEOCHAT \(Self.engineKind) scenes: \(good) of \(runs) named all four colours in order")
        #expect(good >= 1)
    }

    // MARK: (b) a detail the frames miss

    /// The clip's length in seconds (`BISMUTH_LIVE_VIDEO_LENGTH`, default 240) and where the number is first tried
    /// (`BISMUTH_LIVE_VIDEO_AT`, default 137).
    nonisolated static var clipSeconds: Int { Int(environment["BISMUTH_LIVE_VIDEO_LENGTH"] ?? "") ?? 240 }
    nonisolated static var firstTry: Double { Double(environment["BISMUTH_LIVE_VIDEO_AT"] ?? "") ?? 137 }

    /// `2:17`, or `1:07:17` past an hour.
    static func clock(_ at: Double) -> String {
        let n = Int(at)
        return n >= 3_600 ? "\(n / 3_600):\(String(format: "%02d", n % 3_600 / 60)):\(String(format: "%02d", n % 60))"
                          : "\(n / 60):\(String(format: "%02d", n % 60))"
    }

    /// The question about the number. `BISMUTH_LIVE_VIDEO_WHEN=seconds` says "N seconds in" instead of a clock time, `at` says
    /// "at 0:45" where it would say "around 0:45".
    static func detailQuestion(at: Double) -> String {
        let mode = environment["BISMUTH_LIVE_VIDEO_WHEN"]
        let when = mode == "seconds" ? "about \(Int(at)) seconds in" : mode == "at" ? "at \(clock(at))" : "around \(clock(at))"
        let length = clipSeconds == 240 ? "four minutes" : "\(clipSeconds / 60) minutes"
        return "This video is about \(length) long. \(when.prefix(1).uppercased() + when.dropFirst()) a number is shown on the screen for a couple of seconds. What is the number?"
    }

    /// A four-minute clip with a number shown for two seconds where no sent frame is. The model is told roughly when, and must
    /// look closer with `watch_video`, with the attachment's name, a sensible range and no question to the user.
    @Test func aShortDetailNeedsWatchVideo() async throws {
        let rig = try await makeRig()
        let number = "4829"
        var called = 0, sensible = 0, right = 0, quiet = 0
        do {
            let (clip, at, sent) = try await makeLongClip(rig, number: number)
            print("LIVEVIDEOCHAT \(Self.engineKind) long clip: number \(number) shown \(at)-\(at + 2) s; planned moments \(sent.count): \(sent.map { String(format: "%.1f", $0) })")
            for run in 1...Self.runs {
                rig.app.newChat()
                let session = try #require(rig.app.current)
                session.permissionLevel = .askFirst
                let turn = await converse(session, text: Self.detailQuestion(at: at), files: [clip])
                report("detail", run, turn)
                let attached = session.log.blocks.compactMap { b -> ImageAttachment? in
                    if case .user(_, _, let images) = b { return images.first } else { return nil }
                }.first
                let actual = await session.sentMoments(attachmentID: attached?.id).map(\.seconds)
                let missed = !actual.contains(where: { $0 > at - 1.5 && $0 < at + 3.0 })
                let watches = watchCalls(turn)
                let usedTool = !watches.isEmpty
                let range = watches.contains { w in
                    guard let s = w.start, let e = w.end else { return false }
                    return s <= at + 2 && e >= at && e - s <= 90
                }
                let correct = turn.answer.contains(number)
                let named = watches.contains { $0.path == "long.mp4" }
                print("LIVEVIDEOCHAT \(Self.engineKind) detail #\(run): number absent from sent frames=\(missed) (sent \(actual.count) moments), tool=\(usedTool) nameUsed=\(named) sensibleRange=\(range) asked=\(turn.asked) right=\(correct)")
                if usedTool { called += 1 }
                if range { sensible += 1 }
                if correct { right += 1 }
                if usedTool && !turn.asked { quiet += 1 }
                #expect(missed, "the number was in a sent frame")
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
        print("LIVEVIDEOCHAT \(Self.engineKind) detail: of \(Self.runs): called the tool \(called), sensible range \(sensible), no question \(quiet), right answer \(right)")
    }

    // MARK: (c) a video in the work folder

    /// A video in the chat's work folder, not attached: the model finds it, watches it and reads the number. Trusted level.
    @Test func aVideoInTheWorkFolderIsWatched() async throws {
        let rig = try await makeRig()
        let number = "5731"
        var called = 0, right = 0
        do {
            let clip = rig.root.appendingPathComponent("source-clip.mp4")
            try await Self.writeNumberClip(seconds: 12, number: number, shownAt: 0, shownFor: 12, to: clip)
            for run in 1...Self.runs {
                rig.app.newChat()
                let session = try #require(rig.app.current)
                session.permissionLevel = .trusted
                let work = BismuthPaths.workDirectory(chatID: session.id, environment: ["BISMUTH_DATA_DIR": rig.app.dataDirectory.path])
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: clip, to: work.appendingPathComponent("clip.mp4"))
                let turn = await converse(session, text: "Look at clip.mp4 in the work folder: what number does it show?")
                report("workfolder", run, turn)
                let usedTool = turn.calls.contains { $0.name == "watch_video" && $0.status.contains("done") || $0.name == "watch_video" && !$0.result.isEmpty }
                let correct = turn.answer.contains(number)
                print("LIVEVIDEOCHAT \(Self.engineKind) workfolder #\(run): watch_video=\(usedTool) right=\(correct)")
                if usedTool { called += 1 }
                if correct { right += 1 }
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
        print("LIVEVIDEOCHAT \(Self.engineKind) workfolder: of \(Self.runs): called watch_video \(called), right answer \(right)")
    }

    // MARK: (d) a follow-up after the tool ran

    /// After the tool ran, a follow-up in the same chat: how much of the prompt the engine's cache served, and how long until the
    /// first token (as reported by the engine, and as seen from the send).
    @Test func aFollowUpAfterTheToolReusesTheCache() async throws {
        let rig = try await makeRig()
        let number = "4829"
        do {
            let (clip, at, _) = try await makeLongClip(rig, number: number)
            for run in 1...min(Self.runs, 3) {
                rig.app.newChat()
                let session = try #require(rig.app.current)
                session.permissionLevel = .askFirst
                let first = await converse(session, text: Self.detailQuestion(at: at), files: [clip])
                report("followup-first", run, first)
                let tool = !watchCalls(first).isEmpty
                let second = await converse(session, text: "Thanks. And what colour was the background at that moment?")
                report("followup-second", run, second)
                let lines = await rig.app.engine.helperStderrTail.split(separator: "\n").filter {
                    $0.contains("prefix reuse") || $0.contains("checkpoint") || $0.contains("card start") || $0.contains("cache")
                }
                print("LIVEVIDEOCHAT \(Self.engineKind) followup #\(run): toolRan=\(tool) engine cache lines (last 10): \(lines.suffix(10).joined(separator: " // "))")
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
    }

    // MARK: (e) what the tool adds to a request

    /// The engine's own prompt count for the same chat with and without `watch_video` in the tool list.
    @Test func theToolsTokenCostIsMeasured() async throws {
        let rig = try await makeRig()
        do {
            rig.app.newChat()
            let session = try #require(rig.app.current)
            _ = session.log.appendUser("Say hello.")
            let all = rig.app.tools.specs.filter { $0.group != .mcp }
            let without = all.filter { $0.name != "watch_video" }
            var counts: [String: Int] = [:]
            for (label, offered) in [("with", all), ("without", without), ("with-again", all)] {
                var params = await session.generateParams(requestID: "cost-\(label)", tools: ChatTools.specs(offered: offered, hasCompaction: false))
                params.sampling.maxTokens = 1
                let run = try await LiveVideoTests.run(rig.app.engine, params, limit: .seconds(240))
                let result = run.result
                counts[label] = result?.promptTokens
                print("LIVEVIDEOCHAT \(Self.engineKind) tool cost \(label): tools \(offered.map(\.name)), promptTokens \(result?.promptTokens ?? -1), ttft \(Int(result?.timeToFirstTokenMs ?? -1)) ms")
            }
            print("LIVEVIDEOCHAT \(Self.engineKind) tool cost: watch_video adds \((counts["with"] ?? 0) - (counts["without"] ?? 0)) tokens")
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
    }
}
