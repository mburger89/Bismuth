import AppKit
import BismuthCore
import Darwin
import Foundation
import ImageIO

/// `bismuth-bench images <step>`: the image-input measurements, inside an AppKit run loop (the OCR step renders HTML in WebKit).
///   fixture  writes a generated screenshot            intake  paste to thumbnail and to recognised text, 5K screenshot
///   ttft     time to first token with and without an image, cold and warm, on a vision model
///   memory   the helper's footprint and load time with the projector loaded against without it
///   ocr      Vision text recognition on generated debugging screenshots, error lines checked exactly
///   record   appends a hand-measured line (the real-app frame run, a not-run note)
@MainActor
enum ImagesBench {
    struct Options {
        var step = ""
        var run = "images"
        var note = ""
        var out = "Bench/results/perf-history.jsonl"
        var model = ""
        var projector = ""
        var image = ""
        var image2 = ""
        var reps = 5
        var width = 5120
        var height = 2880
        var font = 22.0
        var path = ""
        var keep = ""
        var scenario = ""
        var metrics: [(String, Double)] = []
        var maxLoad = 3.0
        var bands = 1
    }

    private static let delegate = KeepAlive()
    private final class KeepAlive: NSObject, NSApplicationDelegate {
        func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    }

    static func start(_ arguments: [String]) -> Never {
        var options = Options()
        func fail(_ message: String) -> Never {
            FileHandle.standardError.write(Data("error: \(message)\n".utf8))
            exit(2)
        }
        guard arguments.count >= 3 else { fail("images needs a step: fixture|intake|ttft|memory|ocr|record") }
        options.step = arguments[2]
        var index = 3
        while index < arguments.count {
            let flag = arguments[index]
            func value() -> String {
                index += 1
                guard index < arguments.count else { fail("\(flag) needs a value") }
                return arguments[index]
            }
            switch flag {
            case "--run": options.run = value()
            case "--note": options.note = value()
            case "--out": options.out = value()
            case "--model": options.model = (value() as NSString).expandingTildeInPath
            case "--projector": options.projector = (value() as NSString).expandingTildeInPath
            case "--image": options.image = (value() as NSString).expandingTildeInPath
            case "--image2": options.image2 = (value() as NSString).expandingTildeInPath
            case "--reps": options.reps = Int(value()) ?? 5
            case "--width": options.width = Int(value()) ?? 5120
            case "--height": options.height = Int(value()) ?? 2880
            case "--font": options.font = Double(value()) ?? 22
            case "--path": options.path = (value() as NSString).expandingTildeInPath
            case "--keep": options.keep = (value() as NSString).expandingTildeInPath
            case "--scenario": options.scenario = value()
            case "--bands": options.bands = Int(value()) ?? 1
            case "--max-load": options.maxLoad = Double(value()) ?? 3
            case "--metric":
                let parts = value().split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2, let number = Double(parts[1]) else { fail("--metric needs name=number") }
                options.metrics.append((parts[0], number))
            default: fail("unknown argument \(flag)")
            }
            index += 1
        }
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do {
                switch options.step {
                case "fixture": try fixture(options)
                case "intake": try await intake(options)
                case "ttft": try await ttft(options)
                case "memory": try await memory(options)
                case "ocr": try await ocr(options)
                case "record": try record(options)
                default: fail("unknown step \(options.step)")
                }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("error: \(error)\n".utf8))
                exit(1)
            }
        }
        app.run()
        exit(0)
    }

    private static func one(_ value: Double) -> BenchStats { BenchStats(median: value, min: value, max: value) }
    private static func fmt(_ stats: BenchStats) -> String { String(format: "%.1f [%.1f, %.1f]", stats.median, stats.min, stats.max) }
    private static func ms(_ from: UInt64, _ to: UInt64) -> Double { Double(to - from) / 1_000_000 }
    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    // MARK: fixture / record

    private static func fixture(_ o: Options) throws {
        guard !o.path.isEmpty else { throw BenchRunError("fixture needs --path") }
        guard let image = ScreenshotFixtures.codeScreenshot(width: o.width, height: o.height, fontPixels: CGFloat(o.font)) else {
            throw BenchRunError("could not draw the screenshot")
        }
        try ScreenshotFixtures.writePNG(image, to: URL(fileURLWithPath: o.path))
        let bytes = (try? FileManager.default.attributesOfItem(atPath: o.path)[.size] as? Int) ?? 0
        print("wrote \(o.path): \(image.width)x\(image.height), \(bytes) bytes")
    }

    private static func record(_ o: Options) throws {
        guard !o.scenario.isEmpty else { throw BenchRunError("record needs --scenario") }
        try BenchRunner.appendHistory(out: o.out, scenario: o.scenario, run: o.run, load: BenchRunner.currentLoad(),
                                      metrics: o.metrics.map { ($0.0, one($0.1)) }, note: o.note)
    }

    // MARK: intake

    /// The chip thumbnail decode as the composer does it (SnapshotThumbnails.decode, 96 px wide), without MetalUI's bitmap type.
    nonisolated static func decodeThumbnail(_ url: URL, maxPixels: Int) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        var longest = maxPixels
        if let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int {
            longest = w > maxPixels ? Int((Double(maxPixels) * Double(max(w, h)) / Double(w)).rounded()) : max(w, h)
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: longest]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let width = image.width, height = image.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (width, height) : nil
    }

    /// Paste to chip thumbnail, and paste to recognised text, for a 5K PNG: `ImageIntake.ingest` (store the file), then thumbnail decode
    /// and `TextRecognizer.recognize` in parallel, as the composer starts them. The Vision warm-up starts with the first paste.
    private static func intake(_ o: Options) async throws {
        let load = BenchRunner.currentLoad()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-images-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("shot5k.png")
        guard let image = ScreenshotFixtures.codeScreenshot(width: o.width, height: o.height, fontPixels: CGFloat(o.font)) else {
            throw BenchRunError("could not draw the screenshot")
        }
        try ScreenshotFixtures.writePNG(image, to: source)
        let data = try Data(contentsOf: source)
        print("fixture \(image.width)x\(image.height), \(data.count) bytes, load \(load.map { String(format: "%.2f", $0) } ?? "n/a")")
        let store = AttachmentStore(root: scratch.appendingPathComponent("Attachments"))
        var ingestMs: [Double] = [], thumbMs: [Double] = [], textMs: [Double] = [], chars: [Double] = []
        for rep in 0..<o.reps {
            let chat = UUID()
            let start = now()
            if rep == 0 { Task.detached(priority: .utility) { await TextRecognizer.warmUp() } }
            let attachment = try await ImageIntake.ingest(data, typeHint: "public.png", name: "Screenshot", chatID: chat, store: store)
            let stored = now()
            let url = store.url(chatID: chat, file: attachment.file)
            async let thumb: UInt64 = Task.detached(priority: .utility) { _ = decodeThumbnail(url, maxPixels: 96); return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }.value
            async let text: (UInt64, Int) = Task.detached(priority: .userInitiated) {
                let read = await TextRecognizer.recognize(url) ?? ""
                return (clock_gettime_nsec_np(CLOCK_UPTIME_RAW), read.count)
            }.value
            let thumbDone = await thumb
            let (textDone, count) = await text
            ingestMs.append(ms(start, stored)); thumbMs.append(ms(start, thumbDone)); textMs.append(ms(start, textDone)); chars.append(Double(count))
            print(String(format: "rep %d%@: stored %.0f ms, thumbnail %.0f ms, text %.0f ms (%d chars)", rep + 1, rep == 0 ? " (first paste, Vision warm-up concurrent)" : "",
                         ingestMs[rep], thumbMs[rep], textMs[rep], count))
        }
        let metrics: [(String, BenchStats)] = [
            ("pasteToStoredMs", BenchFormat.stats(ingestMs)), ("pasteToThumbnailMs", BenchFormat.stats(thumbMs)),
            ("pasteToTextMs", BenchFormat.stats(textMs)), ("pasteToThumbnailFirstMs", one(thumbMs[0])), ("pasteToTextFirstMs", one(textMs[0])),
            ("recognizedChars", BenchFormat.stats(chars)),
        ]
        for (name, stats) in metrics { print("\(name): \(fmt(stats))") }
        try BenchRunner.appendHistory(out: o.out, scenario: "images-intake-5k", run: o.run, load: load, metrics: metrics,
                                      note: "\(image.width)x\(image.height) generated PNG \(data.count) bytes, reps=\(o.reps), release; ingest then thumbnail(96 px)+Vision in parallel off main; first rep includes Vision warm-up. " + o.note)
    }

    // MARK: engine steps

    /// Waits for the 1-minute load to drop under the bar (up to 5 minutes). False when it never does.
    private static func waitForLoad(_ limit: Double) async -> Double? {
        var load = BenchRunner.currentLoad() ?? 0
        for _ in 0..<20 where load >= limit {
            print(String(format: "load %.2f >= %.1f, waiting", load, limit))
            try? await Task.sleep(for: .seconds(15))
            load = BenchRunner.currentLoad() ?? 0
        }
        return load < limit ? load : nil
    }

    private static func notRun(_ o: Options, scenario: String, reason: String, load: Double?) throws {
        print("not run (\(reason))")
        try BenchRunner.appendHistory(out: o.out, scenario: scenario, run: o.run, load: load, metrics: [], note: "not run (\(reason)) " + o.note)
    }

    private static func startEngine(env: [String: String] = [:]) async throws -> (EngineClient, Int32) {
        guard let engine = EngineLocator.engineURL() else { throw BenchRunError("bismuth-engine not found; set BISMUTH_ENGINE_PATH") }
        let client = EngineClient(executable: engine, environment: ProcessInfo.processInfo.environment.merging(env) { $1 })
        Cleanup.shared.add { await client.stop() }
        _ = try await client.start()
        guard let pid = await client.processID else { throw BenchRunError("engine has no process id") }
        return (client, pid)
    }

    private static func generate(_ client: EngineClient, tag: String, prompt: String, images: [String]) async throws -> GenerateResult {
        let message = WireMessage(role: "user", content: "Run \(tag).\n" + prompt, imagePaths: images.isEmpty ? nil : images)
        let params = GenerateParams(requestID: "img-\(tag)", messages: [message],
                                    sampling: Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: BenchRunner.seed, maxTokens: 16, ignoreEOS: true),
                                    thinking: false)
        var result: GenerateResult?
        for try await event in await client.generate(params) { if case .finished(let f) = event { result = f } }
        guard let result else { throw BenchRunError("generate ended without a result") }
        return result
    }

    /// The last `media chunk N evaluated in X ms` the helper printed, as milliseconds (needs BISMUTH_ENGINE_DEBUG=1).
    private static func lastMediaMs(_ client: EngineClient) async -> Double? {
        try? await Task.sleep(for: .milliseconds(300))
        let tail = await client.helperStderrTail
        var found: Double?
        for line in tail.split(separator: "\n") {
            guard let r = line.range(of: "evaluated in ") else { continue }
            found = Double(line[r.upperBound...].prefix { $0.isNumber || $0 == "." })
        }
        return found
    }

    /// Time to first token with one image and without, on a vision model: cold (the first request after a fresh load) and warm (the next).
    /// Each rep uses two fresh engines: one whose cold request has no image, one whose cold request has the image.
    private static func ttft(_ o: Options) async throws {
        let scenario = "images-ttft-" + URL(fileURLWithPath: o.model).deletingPathExtension().lastPathComponent.lowercased()
        guard !o.model.isEmpty, !o.projector.isEmpty, !o.image.isEmpty else { throw BenchRunError("ttft needs --model --projector --image") }
        guard let load = await waitForLoad(o.maxLoad) else {
            try notRun(o, scenario: scenario, reason: "load \(String(format: "%.1f", BenchRunner.currentLoad() ?? 0))", load: BenchRunner.currentLoad())
            return
        }
        let prompt = "Say in one short sentence what this is."
        var coldText: [Double] = [], warmText: [Double] = [], coldImage: [Double] = [], warmImage: [Double] = []
        var evalCold: [Double] = [], evalWarm: [Double] = [], promptTokensImage: [Double] = [], promptTokensText: [Double] = []
        for rep in 0..<o.reps {
            let tag = "\(rep + 1)-\(UUID().uuidString.prefix(6))"
            do {  // engine A: no image first
                let (client, _) = try await startEngine()
                _ = try await client.load(LoadParams(path: o.model, contextLength: 8192, kvCache: .f16, gpuLayers: -1, projectorPath: o.projector))
                let a = try await generate(client, tag: "A1-\(tag)", prompt: prompt, images: [])
                let b = try await generate(client, tag: "A2-\(tag)", prompt: prompt, images: [])
                coldText.append(a.timeToFirstTokenMs); warmText.append(b.timeToFirstTokenMs); promptTokensText.append(Double(b.promptTokens))
                await client.stop()
            }
            do {  // engine B: the image first
                let (client, _) = try await startEngine(env: ["BISMUTH_ENGINE_DEBUG": "1"])
                _ = try await client.load(LoadParams(path: o.model, contextLength: 8192, kvCache: .f16, gpuLayers: -1, projectorPath: o.projector))
                let a = try await generate(client, tag: "B1-\(tag)", prompt: prompt, images: [o.image])
                if let m = await lastMediaMs(client) { evalCold.append(m) }
                let b = try await generate(client, tag: "B2-\(tag)", prompt: prompt, images: [o.image2.isEmpty ? o.image : o.image2])
                if let m = await lastMediaMs(client) { evalWarm.append(m) }
                coldImage.append(a.timeToFirstTokenMs); warmImage.append(b.timeToFirstTokenMs); promptTokensImage.append(Double(b.promptTokens))
                await client.stop()
            }
            print(String(format: "rep %d: no image cold %.0f warm %.0f | image cold %.0f warm %.0f ms; image eval cold %@ warm %@ ms; load %.2f", rep + 1,
                         coldText[rep], warmText[rep], coldImage[rep], warmImage[rep],
                         evalCold.count > rep ? String(format: "%.0f", evalCold[rep]) : "n/a", evalWarm.count > rep ? String(format: "%.0f", evalWarm[rep]) : "n/a",
                         BenchRunner.currentLoad() ?? 0))
        }
        let delta = zip(warmImage, warmText).map { $0 - $1 }
        var metrics: [(String, BenchStats)] = [
            ("ttftNoImageColdMs", BenchFormat.stats(coldText)), ("ttftNoImageWarmMs", BenchFormat.stats(warmText)),
            ("ttftImageColdMs", BenchFormat.stats(coldImage)), ("ttftImageWarmMs", BenchFormat.stats(warmImage)),
            ("imageCostWarmMs", BenchFormat.stats(delta)),
            ("promptTokensNoImage", BenchFormat.stats(promptTokensText)), ("promptTokensImage", BenchFormat.stats(promptTokensImage)),
        ]
        if !evalCold.isEmpty { metrics.append(("imageEvalColdMs", BenchFormat.stats(evalCold))) }
        if !evalWarm.isEmpty { metrics.append(("imageEvalWarmMs", BenchFormat.stats(evalWarm))) }
        for (name, stats) in metrics { print("\(name): \(fmt(stats))") }
        try BenchRunner.appendHistory(out: o.out, scenario: scenario, run: o.run, load: load, metrics: metrics,
                                      note: "reps=\(o.reps) ctx 8192 f16 maxTokens 16 temp 0; cold = first request after a fresh engine+load (separate engines for the image and no-image cold request), warm = the second request; unique tag line per request so no prefix cache hits; imageEval = helper's `media chunk evaluated` (BISMUTH_ENGINE_DEBUG=1), encode plus decode of the image tokens; image \(URL(fileURLWithPath: o.image).lastPathComponent), warm request uses \(o.image2.isEmpty ? "the same image (its chunk is served from the KV cache: the marker comes first in the prompt)" : "a different image of the same size"). " + o.note)
    }

    /// The helper's footprint and resident size after load, idle, with the projector and without; and the load time of each.
    private static func memory(_ o: Options) async throws {
        let scenario = "images-memory-" + URL(fileURLWithPath: o.model).deletingPathExtension().lastPathComponent.lowercased()
        guard !o.model.isEmpty, !o.projector.isEmpty else { throw BenchRunError("memory needs --model --projector") }
        guard let load = await waitForLoad(o.maxLoad) else {
            try notRun(o, scenario: scenario, reason: "load \(String(format: "%.1f", BenchRunner.currentLoad() ?? 0))", load: BenchRunner.currentLoad())
            return
        }
        var results: [String: (load: [Double], foot: [Double], resident: [Double], baseFoot: [Double])] = [
            "without": ([], [], [], []), "with": ([], [], [], []),
        ]
        for rep in 0..<o.reps {
            for label in ["without", "with"] {
                let (client, pid) = try await startEngine()
                let base = FootprintSampler.usage(pid: pid)
                let loaded = try await client.load(LoadParams(path: o.model, contextLength: 8192, kvCache: .f16, gpuLayers: -1,
                                                              projectorPath: label == "with" ? o.projector : nil))
                if label == "with", !loaded.canSeeImages { throw BenchRunError("projector did not load") }
                try await Task.sleep(for: .seconds(3))
                let usage = FootprintSampler.usage(pid: pid)
                results[label, default: ([], [], [], [])].load.append(loaded.loadMilliseconds)
                results[label, default: ([], [], [], [])].foot.append(Double(usage.footprint) / 1_048_576)
                results[label, default: ([], [], [], [])].resident.append(Double(usage.resident) / 1_048_576)
                results[label, default: ([], [], [], [])].baseFoot.append(Double(base.footprint) / 1_048_576)
                await client.stop()
                print(String(format: "rep %d %@: load %.0f ms, footprint %.0f MB, resident %.0f MB (idle 3 s after load)", rep + 1, label, loaded.loadMilliseconds,
                             Double(usage.footprint) / 1_048_576, Double(usage.resident) / 1_048_576))
            }
        }
        var metrics: [(String, BenchStats)] = []
        for label in ["without", "with"] {
            let r = results[label, default: ([], [], [], [])]
            metrics += [("\(label)LoadMs", BenchFormat.stats(r.load)), ("\(label)FootprintMB", BenchFormat.stats(r.foot)), ("\(label)ResidentMB", BenchFormat.stats(r.resident))]
        }
        let w = results["with", default: ([], [], [], [])], wo = results["without", default: ([], [], [], [])]
        let footDelta = BenchFormat.stats(zip(w.foot, wo.foot).map { $0 - $1 })
        let residentDelta = BenchFormat.stats(zip(w.resident, wo.resident).map { $0 - $1 })
        let loadPct = BenchFormat.stats(zip(w.load, wo.load).map { ($0 - $1) / $1 * 100 })
        metrics += [("footprintDeltaMB", footDelta), ("residentDeltaMB", residentDelta), ("loadDeltaPct", loadPct)]
        for (name, stats) in metrics { print("\(name): \(fmt(stats))") }
        let eager = footDelta.median > 300 || loadPct.median > 10
        print("rule (eager costs > 300 MB idle or > 10% load time -> lazy): footprint delta \(Int(footDelta.median)) MB, load delta \(String(format: "%.1f", loadPct.median)) % -> \(eager ? "LAZY" : "EAGER stays")")
        try BenchRunner.appendHistory(out: o.out, scenario: scenario, run: o.run, load: load, metrics: metrics,
                                      note: "reps=\(o.reps) alternating without/with, fresh engine each, ctx 8192 f16, footprint=ri_phys_footprint and resident=ri_resident_size of the helper 3 s after load, idle; rule 300 MB/10% -> \(eager ? "lazy" : "eager stays"). " + o.note)
    }

    // MARK: ocr

    /// Renders the four debugging screens at 2x, reads each with `TextRecognizer`, and checks every expected error line exactly.
    private static func ocr(_ o: Options) async throws {
        let load = BenchRunner.currentLoad()
        let scratch = o.keep.isEmpty
            ? FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-ocr-\(UUID().uuidString.prefix(8))")
            : URL(fileURLWithPath: o.keep)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { if o.keep.isEmpty { try? FileManager.default.removeItem(at: scratch) } }
        var metrics: [(String, BenchStats)] = []
        var totalLines = 0, exactLines = 0, containedLines = 0
        var notes: [String] = []
        for replica in ScreenshotFixtures.replicas() {
            let url = scratch.appendingPathComponent(replica.name + ".png")
            let size = try await ScreenshotFixtures.render(html: replica.html, to: url)
            let start = now()
            var text = await TextRecognizer.recognize(url) ?? ""
            if o.bands > 1 { text = await recognizeInBands(url, bands: o.bands, scratch: scratch) }
            let elapsed = ms(start, now())
            let rows = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            print("== \(replica.name): \(size.pixelWidth)x\(size.pixelHeight) px, \(rows.count) recognised rows, \(String(format: "%.0f", elapsed)) ms")
            var pass = 0
            for expected in replica.expected {
                totalLines += 1
                let exactRow = rows.contains { $0.trimmingCharacters(in: .whitespaces) == expected }
                let contained = rows.contains { $0.contains(expected) }
                if exactRow { exactLines += 1; containedLines += 1; pass += 1; print("  PASS (whole row)  \(expected)") }
                else if contained {
                    containedLines += 1; pass += 1
                    let row = rows.first { $0.contains(expected) } ?? ""
                    print("  PASS (inside row) \(expected)\n      row: \(row)")
                } else {
                    let best = rows.min { distance($0, expected) < distance($1, expected) } ?? ""
                    print("  FAIL              \(expected)\n      closest: \(best)\n      edit distance \(distance(best, expected))")
                }
            }
            metrics.append(("\(replica.name)Pass", one(Double(pass)))); metrics.append(("\(replica.name)Expected", one(Double(replica.expected.count))))
            metrics.append(("\(replica.name)RecognizeMs", one(elapsed)))
            notes.append("\(replica.name)=\(pass)/\(replica.expected.count)")
            try text.write(to: scratch.appendingPathComponent(replica.name + ".txt"), atomically: true, encoding: .utf8)
        }
        metrics.append(("linesExact", one(Double(containedLines)))); metrics.append(("linesTotal", one(Double(totalLines))))
        print("expected lines reproduced exactly: \(containedLines)/\(totalLines) (\(exactLines) as whole rows)")
        try BenchRunner.appendHistory(out: o.out, scenario: "images-ocr-quality", run: o.run, load: load, metrics: metrics,
                                      note: "bands=\(o.bands) HTML replicas rendered in WKWebView at 2x (3024x1964 px), Vision accurate, no language correction; exact = expected string found verbatim in a recognised row; \(notes.joined(separator: " ")). " + o.note)
    }

    /// Experiment, not product code: reads the image as `bands` full-width horizontal strips (5% overlap) and joins the rows.
    private static func recognizeInBands(_ url: URL, bands: Int, scratch: URL) async -> String {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return "" }
        let h = image.height, overlap = h / bands / 20
        var rows: [String] = []
        for i in 0..<bands {
            let y0 = max(0, i * h / bands - overlap), y1 = min(h, (i + 1) * h / bands + overlap)
            guard let strip = image.cropping(to: CGRect(x: 0, y: y0, width: image.width, height: y1 - y0)) else { continue }
            let file = scratch.appendingPathComponent("band-\(i).png")
            try? ScreenshotFixtures.writePNG(strip, to: file)
            rows += (await TextRecognizer.recognize(file) ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            try? FileManager.default.removeItem(at: file)
        }
        return rows.joined(separator: "\n")
    }

    private static func distance(_ a: String, _ b: String) -> Int {
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [i] + [Int](repeating: 0, count: y.count)
            for j in 1...y.count { cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1)) }
            prev = cur
        }
        return prev[y.count]
    }
}
