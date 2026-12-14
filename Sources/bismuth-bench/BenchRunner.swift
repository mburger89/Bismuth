import BismuthCore
import Darwin
import Foundation

struct BenchOptions {
    var model = ""
    var ctx = 4096
    var promptTokens = 512
    var genTokens = 128
    var reps = 5
    var lmstudio = false
    var run = "A"
    var note = ""
    var name: String?
    var lmstudioModel: String?
    var out = "Bench/results/perf-history.jsonl"
    /// Offer the tools (Ask first, all eight) to the model, as the app does.
    var tools = false
    /// Measure a two-message chat: a cold first message, then a second one with the cache warm. Every rep starts a fresh engine.
    var followUp = false
    /// Which helper runs the model: `gguf` (bismuth-engine) or `mlx` (bismuth-engine-mlx).
    var engine = "gguf"

    static let usage = """
    usage: bismuth-bench run --model <path> [--ctx 4096] [--prompt-tokens 512] [--gen-tokens 128] [--reps 5] [--lmstudio]
                             [--run <label>] [--note <text>] [--name <short name>] [--lmstudio-model <key>] [--out <history file>]
                             [--tools] [--followup] [--engine gguf|mlx]
           bismuth-bench steps --model <path> [--context 8192] [--steps 6] [--card <tokens>] [--reps 3] [--gen-tokens 16]
                             [--run compaction] [--note <text>] [--out <history file>]
           bismuth-bench launch --app <label>,<path to Bismuth.app>,<git sha> [--app ...] --model <path> [--reps 5] [--settle 15]
                             [--run <label>] [--note <text>] [--out <history file>]
           bismuth-bench browse [--sites ddg,wikipedia,swift-docs,news,js-heavy|all] [--throttle] [--run <label>] [--note <text>]
                             [--out <history file>]
    """

    struct ParseError: Error, CustomStringConvertible { var description: String }

    static func parse(_ arguments: [String]) throws -> BenchOptions {
        guard arguments.first == "run" else { throw ParseError(description: "expected the `run` command") }
        var options = BenchOptions()
        var index = 1
        func value(_ flag: String) throws -> String {
            index += 1
            guard index < arguments.count else { throw ParseError(description: "\(flag) needs a value") }
            return arguments[index]
        }
        func integer(_ flag: String) throws -> Int {
            guard let number = Int(try value(flag)), number > 0 else { throw ParseError(description: "\(flag) needs a positive integer") }
            return number
        }
        while index < arguments.count {
            let flag = arguments[index]
            switch flag {
            case "--model": options.model = (try value(flag) as NSString).expandingTildeInPath
            case "--ctx": options.ctx = try integer(flag)
            case "--prompt-tokens": options.promptTokens = try integer(flag)
            case "--gen-tokens": options.genTokens = try integer(flag)
            case "--reps": options.reps = try integer(flag)
            case "--lmstudio": options.lmstudio = true
            case "--run": options.run = try value(flag)
            case "--note": options.note = try value(flag)
            case "--name": options.name = try value(flag)
            case "--lmstudio-model": options.lmstudioModel = try value(flag)
            case "--out": options.out = try value(flag)
            case "--tools": options.tools = true
            case "--followup": options.followUp = true
            case "--engine":
                let engine = try value(flag)
                guard engine == "gguf" || engine == "mlx" else { throw ParseError(description: "--engine must be gguf or mlx") }
                options.engine = engine
            default: throw ParseError(description: "unknown argument \(flag)")
            }
            index += 1
        }
        guard !options.model.isEmpty else { throw ParseError(description: "--model is required") }
        guard !(options.engine == "mlx" && options.followUp) else { throw ParseError(description: "--followup runs on the GGUF engine only") }
        return options
    }

    var scenarioName: String {
        let short = name ?? URL(fileURLWithPath: model).deletingPathExtension().lastPathComponent
        let base = (engine == "mlx" ? "mlx-chat-" : "gguf-chat-") + short.lowercased().replacingOccurrences(of: " ", with: "-")
        return followUp ? base + (tools ? "-turns-tools" : "-turns-chatonly") : base
    }
}

struct BismuthRep {
    var ttftMs: Double
    var tokensPerSecond: Double
    var promptTokensPerSecond: Double
    var promptTokens: Int
    var generatedTokens: Int
}

/// Highest `ri_phys_footprint` (excludes mmapped weights) and `ri_resident_size` seen for one process, sampled on a timer.
final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private var peakResident: UInt64 = 0
    private var task: Task<Void, Never>?

    func start(pid: Int32) {
        task = Task.detached { [self] in
            while !Task.isCancelled {
                record(Self.usage(pid: pid))
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func stop() async {
        task?.cancel()
        await task?.value
    }

    var peakResidentMB: Double { lock.lock(); defer { lock.unlock() }; return Double(peakResident) / 1_048_576 }
    var peakMB: Double { lock.lock(); defer { lock.unlock() }; return Double(peak) / 1_048_576 }

    private func record(_ usage: (footprint: UInt64, resident: UInt64)) {
        lock.lock(); peak = max(peak, usage.footprint); peakResident = max(peakResident, usage.resident); lock.unlock()
    }

    static func usage(pid: Int32) -> (footprint: UInt64, resident: UInt64) {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? (info.ri_phys_footprint, info.ri_resident_size) : (0, 0)
    }
}

enum BenchRunner {
    static let seed: UInt32 = 42

    /// Roughly `tokens` tokens of fixed filler text ending in a request that keeps the model generating.
    /// `rep` and a random tag open the prompt, so no prefix cache on either side can hit across reps.
    static func prompt(approximateTokens tokens: Int, rep: Int) -> String {
        let sentence = "The quick brown fox jumps over the lazy dog while the river runs past the old stone mill. "
        let repeats = max(1, tokens / 20)
        let tag = UUID().uuidString.prefix(8)
        return "Run \(rep + 1)-\(tag).\n" + String(repeating: sentence, count: repeats) + "Now write a very long story about the fox."
    }

    static func runBismuth(_ options: BenchOptions, prompts: [String]) async throws -> (load: Double, reps: [BismuthRep], peakMB: Double, residentMB: Double) {
        let engine: URL
        if options.engine == "mlx" {
            guard let url = EngineLocator.mlxEngineURL() else {
                throw BenchRunError("bismuth-engine-mlx not found; set BISMUTH_MLX_ENGINE_PATH")
            }
            engine = url
        } else {
            guard let url = EngineLocator.engineURL() else {
                throw BenchRunError("bismuth-engine not found; set BISMUTH_ENGINE_PATH")
            }
            engine = url
        }
        let client = EngineClient(executable: engine)
        Cleanup.shared.add { await client.stop() }
        let sampler = FootprintSampler()
        do {
            _ = try await client.start()
            guard let pid = await client.processID else { throw BenchRunError("engine has no process id") }
            sampler.start(pid: pid)
            let loaded = try await client.load(LoadParams(path: options.model, contextLength: options.ctx, kvCache: .f16, gpuLayers: -1))
            var reps: [BismuthRep] = []
            for (index, prompt) in prompts.enumerated() {
                let params = GenerateParams(
                    requestID: "bench-\(index)", messages: [WireMessage(role: "user", content: prompt)],
                    sampling: Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: seed, maxTokens: options.genTokens, ignoreEOS: true),
                    thinking: false)
                var result: GenerateResult?
                for try await event in await client.generate(params) {
                    if case .finished(let finished) = event { result = finished }
                }
                guard let result else { throw BenchRunError("generate ended without a result") }
                reps.append(BismuthRep(ttftMs: result.timeToFirstTokenMs, tokensPerSecond: result.tokensPerSecond,
                                       promptTokensPerSecond: result.promptTokensPerSecond,
                                       promptTokens: result.promptTokens, generatedTokens: result.generatedTokens))
            }
            await sampler.stop()
            await client.stop()
            return (loaded.loadMilliseconds, reps, sampler.peakMB, sampler.peakResidentMB)
        } catch {
            await sampler.stop()
            await client.stop()
            throw error
        }
    }

    static func run(_ options: BenchOptions) async throws -> Bool {
        let load = currentLoad()
        if options.followUp { return try await runFollowUp(options, load: load) }
        let reference = LMStudioReference()
        if options.lmstudio { try reference.prepare() }
        Cleanup.shared.add { await reference.cleanup() }
        let prompts = (0..<options.reps).map { prompt(approximateTokens: options.promptTokens, rep: $0) }
        let bismuth = try await runBismuth(options, prompts: prompts)
        let ttft = BenchFormat.stats(bismuth.reps.map(\.ttftMs))
        let cold = BenchFormat.coldSplit(bismuth.reps.map(\.ttftMs)).cold
        let tps = BenchFormat.stats(bismuth.reps.map(\.tokensPerSecond))
        let promptTps = BenchFormat.stats(bismuth.reps.map(\.promptTokensPerSecond))
        let bismuthPrompt = BenchFormat.stats(bismuth.reps.map { Double($0.promptTokens) })
        let bismuthGenerated = BenchFormat.stats(bismuth.reps.map { Double($0.generatedTokens) })
        var metrics: [(String, BenchStats)] = [
            ("bismuthLoadMs", BenchFormat.stats([bismuth.load])), ("bismuthTtftMs", ttft),
            ("bismuthTtftColdMs", BenchFormat.stats([cold])), ("bismuthTps", tps),
            ("bismuthPromptTps", promptTps), ("bismuthFootprintExclMmapMB", BenchFormat.stats([bismuth.peakMB])),
            ("bismuthResidentMB", BenchFormat.stats([bismuth.residentMB])),
            ("bismuthPromptTokens", bismuthPrompt), ("bismuthGeneratedTokens", bismuthGenerated),
        ]
        print("bismuth: prompt \(Int(bismuthPrompt.median)) tok, generated \(Int(bismuthGenerated.median)) tok, reps \(options.reps)")
        report("bismuth load ms", BenchFormat.stats([bismuth.load]))
        report("bismuth ttft ms (all reps)", ttft)
        print(String(format: "bismuth ttft ms (cold rep 1): %.2f", cold))
        report("bismuth tok/s", tps)
        report("bismuth prompt tok/s", promptTps)
        report("bismuth footprint excl. mmap MB", BenchFormat.stats([bismuth.peakMB]))
        report("bismuth resident MB", BenchFormat.stats([bismuth.residentMB]))
        // Written now so an LM Studio failure cannot lose the Bismuth numbers; the complete line follows below.
        if options.lmstudio {
            try append(options: options, load: load, metrics: metrics, notePrefix: "phase=bismuth ")
        }

        var passed = true
        var lmKey = ""
        if options.lmstudio {
            do {
                let lm = try await reference.measure(options: options, prompts: prompts)
                await reference.cleanup()
                lmKey = lm.modelKey
                let lmTtft = BenchFormat.stats(lm.reps.map(\.ttftMs))
                let lmCold = BenchFormat.coldSplit(lm.reps.map(\.ttftMs)).cold
                let lmTps = BenchFormat.stats(lm.reps.map(\.tokensPerSecond))
                let lmPrompt = BenchFormat.stats(lm.reps.map { Double($0.promptTokens) })
                let lmGenerated = BenchFormat.stats(lm.reps.map { Double($0.generatedTokens) })
                metrics += [
                    ("lmstudioLoadMs", BenchFormat.stats([lm.load])), ("lmstudioTtftMs", lmTtft),
                    ("lmstudioTtftColdMs", BenchFormat.stats([lmCold])), ("lmstudioTps", lmTps),
                    ("lmstudioPromptTokens", lmPrompt), ("lmstudioGeneratedTokens", lmGenerated),
                ]
                print("lmstudio: prompt \(Int(lmPrompt.median)) tok, generated \(Int(lmGenerated.median)) tok, reps \(options.reps)")
                report("lmstudio load ms", BenchFormat.stats([lm.load]))
                report("lmstudio ttft ms (all reps)", lmTtft)
                print(String(format: "lmstudio ttft ms (cold rep 1): %.2f", lmCold))
                report("lmstudio tok/s", lmTps)
                if Int(lmGenerated.min) < options.genTokens {
                    print("NOTE: LM Studio completion_tokens min \(Int(lmGenerated.min)) < requested \(options.genTokens); it may not honour ignore_eos")
                }
                for warning in [
                    BenchFormat.mismatchWarning(label: "prompt", bismuth: Int(bismuthPrompt.median), lmstudio: Int(lmPrompt.median)),
                    BenchFormat.mismatchWarning(label: "generated", bismuth: Int(bismuthGenerated.median), lmstudio: Int(lmGenerated.median)),
                ].compactMap({ $0 }) { print(warning) }
                let verdict = BenchFormat.verdict(bismuthTTFT: ttft.median, bismuthTPS: tps.median,
                                                  lmstudioTTFT: lmTtft.median, lmstudioTPS: lmTps.median)
                print(verdict.line)
                passed = verdict.passed
            } catch {
                await reference.cleanup()
                throw error
            }
        } else {
            print("no verdict (run with --lmstudio to compare)")
        }
        try append(options: options, load: load, metrics: metrics, notePrefix: options.lmstudio ? "phase=complete lmstudio=\(lmKey) " : "")
        return passed
    }

    /// 1-minute load average, sampled before the run starts.
    static func currentLoad() -> Double? {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 1) >= 1 ? loads[0] : nil
    }

    private static func report(_ label: String, _ stats: BenchStats) {
        let text = String(format: "%@: median %.2f [min %.2f, max %.2f]", label, stats.median, stats.min, stats.max)
        print(text)
    }

    private static func append(options: BenchOptions, load: Double?, metrics: [(String, BenchStats)], notePrefix: String) throws {
        try appendHistory(out: options.out, scenario: options.scenarioName, run: options.run, load: load, metrics: metrics,
                          note: notePrefix + options.note)
    }

    /// Appends one history line. `bismuth` and `metalui` default to the SHAs of the working directory and `../MetalUI`.
    static func appendHistory(out: String, scenario: String, run: String, bismuth: String? = nil, load: Double?,
                              metrics: [(String, BenchStats)], note: String) throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let line = BenchFormat.historyLine(
            date: formatter.string(from: Date()), scenario: scenario, run: run,
            bismuth: bismuth ?? gitSHA(at: "."), metalui: gitSHA(at: "../MetalUI"), load: load, metrics: metrics, note: note)
        let url = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: url)
        }
        print("appended to \(out)")
    }

    static func gitSHA(at directory: String) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory, "rev-parse", "--short", "HEAD"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "unknown" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return process.terminationStatus == 0 && !text.isEmpty ? text : "unknown"
    }
}

struct BenchRunError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// Async cleanups run on SIGINT/SIGTERM so an interrupted bench leaves no engine, server or loaded model behind.
final class Cleanup: @unchecked Sendable {
    static let shared = Cleanup()
    private let lock = NSLock()
    private var actions: [@Sendable () async -> Void] = []
    private var sources: [DispatchSourceSignal] = []

    func add(_ action: @escaping @Sendable () async -> Void) {
        lock.lock(); actions.append(action); lock.unlock()
    }

    private func snapshot() -> [@Sendable () async -> Void] {
        lock.lock(); defer { lock.unlock() }
        return actions
    }

    func installSignalHandlers() {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [self] in
                let all = snapshot()
                Task {
                    for action in all.reversed() { await action() }
                    exit(128 + number)
                }
            }
            source.resume()
            sources.append(source)
        }
    }
}
