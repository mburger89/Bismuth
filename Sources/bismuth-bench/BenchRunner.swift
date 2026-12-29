import BismuthCore
import Darwin
import Foundation

struct BismuthRep {
    var ttftMs: Double
    var tokensPerSecond: Double
    var promptTokensPerSecond: Double
    var promptTokens: Int
    var generatedTokens: Int
    var draftedTokens: Int?
    var acceptedTokens: Int?
}

/// What one Bismuth run measured.
struct BismuthRun {
    var load: Double
    var reps: [BismuthRep]
    var peakMB: Double
    var residentMB: Double
    /// Whether the engine said at load that it started MTP, why `--mtp auto` did not ask for it, and the engine's stderr
    /// (`--mtp auto` only).
    var mtpLoaded = false
    var mtpReason: String?
    var dflashLoaded = false
    var dflashReason: String?
    var stderr = ""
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

    static func runBismuth(_ options: BenchOptions, prompts: [String]) async throws -> BismuthRun {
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
        let decision = options.mtp
            ? BenchMTP.decide(modelPath: options.model, contextLength: options.ctx, kvCache: .f16, budget: .current()) : nil
        let client = EngineClient(executable: engine)
        Cleanup.shared.add { await client.stop() }
        let sampler = FootprintSampler()
        do {
            _ = try await client.start()
            guard let pid = await client.processID else { throw BenchRunError("engine has no process id") }
            sampler.start(pid: pid)
            let loaded = try await client.load(LoadParams(path: options.model, contextLength: options.ctx, kvCache: .f16, gpuLayers: -1,
                                                          mtp: decision?.params,
                                                          dflash: options.dflash.map { DFlashParams(path: $0) }))
            if options.warmup {
                _ = try await reply(client, id: "bench-warmup", prompt: "Say hello in one short sentence.",
                                    maxTokens: warmupTokens, options: options)
            }
            var reps: [BismuthRep] = []
            for (index, prompt) in prompts.enumerated() {
                let result = try await reply(client, id: "bench-\(index)", prompt: prompt, maxTokens: options.genTokens, options: options)
                reps.append(BismuthRep(ttftMs: result.timeToFirstTokenMs, tokensPerSecond: result.tokensPerSecond,
                                       promptTokensPerSecond: result.promptTokensPerSecond,
                                       promptTokens: result.promptTokens, generatedTokens: result.generatedTokens,
                                       draftedTokens: result.draftedTokens, acceptedTokens: result.acceptedTokens))
            }
            var run = BismuthRun(load: loaded.loadMilliseconds, reps: reps, peakMB: 0, residentMB: 0)
            if options.mtp || options.dflash != nil {
                run.dflashLoaded = loaded.dflashActive == true
                run.dflashReason = loaded.dflashFailure
                run.mtpLoaded = loaded.mtpActive == true
                run.mtpReason = decision?.reason
                run.stderr = await echoStderr(client)
            }
            await sampler.stop()
            await client.stop()
            run.peakMB = sampler.peakMB
            run.residentMB = sampler.peakResidentMB
            return run
        } catch {
            _ = await echoStderr(client)
            await sampler.stop()
            await client.stop()
            throw error
        }
    }

    /// Copies what the engine wrote to stderr to the bench's, and returns it. Empty once the engine is gone.
    private static func echoStderr(_ client: EngineClient) async -> String {
        // It is read on another thread: give its last lines a moment.
        try? await Task.sleep(for: .milliseconds(300))
        let text = await client.helperStderrTail
        FileHandle.standardError.write(Data("--- engine stderr ---\n\(text)--- end of engine stderr ---\n".utf8))
        return text
    }

    static let warmupTokens = 32

    private static func reply(_ client: EngineClient, id: String, prompt: String, maxTokens: Int,
                              options: BenchOptions) async throws -> GenerateResult {
        let sampled = options.sampled
        let params = GenerateParams(
            requestID: id, messages: [WireMessage(role: "user", content: prompt)],
            sampling: Sampling(temperature: sampled ? 0.7 : 0, topP: sampled ? 0.95 : 1, topK: sampled ? 20 : 1, minP: 0,
                               seed: seed, maxTokens: maxTokens, ignoreEOS: true),
            thinking: options.thinking)
        var result: GenerateResult?
        for try await event in await client.generate(params) {
            if case .finished(let finished) = event { result = finished }
        }
        guard let result else { throw BenchRunError("generate ended without a result") }
        return result
    }

    static func run(_ options: BenchOptions) async throws -> Bool {
        let load = currentLoad()
        if options.followUp { return try await runFollowUp(options, load: load) }
        let reference = LMStudioReference()
        if options.lmstudio { try reference.prepare() }
        Cleanup.shared.add { await reference.cleanup() }
        let prompts = (0..<options.reps).map { options.filePrompt(rep: $0) ?? prompt(approximateTokens: options.promptTokens, rep: $0) }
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
        let mtp = reportMTP(options, bismuth)
        metrics += mtp.metrics
        // Written now so an LM Studio failure cannot lose the Bismuth numbers; the complete line follows below.
        if options.lmstudio {
            try append(options: options, load: load, metrics: metrics, notePrefix: "phase=bismuth " + mtp.note)
        }

        var passed = mtp.passed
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
                passed = passed && verdict.passed
            } catch {
                await reference.cleanup()
                throw error
            }
        } else {
            print("no verdict (run with --lmstudio to compare)")
        }
        try append(options: options, load: load, metrics: metrics, notePrefix: (options.lmstudio ? "phase=complete lmstudio=\(lmKey) " : "") + mtp.note)
        return passed
    }

    /// Prints what MTP did, and returns it for the history line. `passed` is false when a run asked for MTP cannot stand for
    /// one with it.
    private static func reportMTP(_ options: BenchOptions, _ run: BismuthRun) -> (metrics: [(String, BenchStats)], note: String, passed: Bool) {
        // With `--dflash` the run is DFlash 2's; MTP is only its fallback.
        let dflash = options.dflash != nil
        let name = dflash ? "dflash" : "mtp"
        let verdict = options.mtp || dflash
            ? BenchMTP.verdict(active: dflash ? run.dflashLoaded : run.mtpLoaded, reason: dflash ? run.dflashReason : run.mtpReason,
                               drafted: run.reps.map(\.draftedTokens), genTokens: options.genTokens, stderr: run.stderr,
                               offPrefix: dflash ? BenchDFlash.offPrefix : BenchMTP.offPrefix)
            : nil
        let state = switch verdict {
        case nil: "off"
        case .fine: "on"
        case .missing: "MISSING"
        case .untrusted: "UNTRUSTED"
        }
        var note = "\(name)=\(state) sampling=\(options.sampled ? "0.7/20/0.95" : "greedy") thinking=\(options.thinking) warmup=\(options.warmup) "
        if let file = options.promptFile { note += "prompt=\(URL(fileURLWithPath: file).lastPathComponent) " }
        var metrics: [(String, BenchStats)] = [("\(name)Active", BenchFormat.stats([state == "on" || state == "UNTRUSTED" ? 1 : 0]))]
        guard let verdict else {
            print("mtp: off")
            return (metrics, note, true)
        }
        if dflash ? run.dflashLoaded : run.mtpLoaded {
            for (index, rep) in run.reps.enumerated() {
                print("\(name) rep \(index + 1): accepted \(rep.acceptedTokens ?? 0) of \(rep.draftedTokens ?? 0) drafted")
            }
            let drafted = run.reps.reduce(0) { $0 + ($1.draftedTokens ?? 0) }
            let accepted = run.reps.reduce(0) { $0 + ($1.acceptedTokens ?? 0) }
            let share = drafted > 0 ? String(format: " (%.1f%%)", Double(accepted) / Double(drafted) * 100) : ""
            let rereads = BenchMTP.rollbackRereads(inStderr: run.stderr)
            print("\(name): loaded, accepted \(accepted) of \(drafted) drafted\(share)")
            print("\(name) rollback re-reads: \(rereads) (expected 0)")
            metrics += [
                ("\(name)DraftedTokens", BenchFormat.stats(run.reps.map { Double($0.draftedTokens ?? 0) })),
                ("\(name)AcceptedTokens", BenchFormat.stats(run.reps.map { Double($0.acceptedTokens ?? 0) })),
                ("\(name)RollbackRereads", BenchFormat.stats([Double(rereads)])),
            ]
        }
        switch verdict {
        case .fine: return (metrics, note, true)
        case .missing(let why):
            print("WARNING: \(dflash ? "--dflash" : "--mtp auto"), but \(dflash ? "DFLASH 2" : "MTP") DID NOT RUN: \(why). "
                  + "These are not numbers with \(dflash ? "DFlash 2" : "MTP").")
        case .untrusted(let why): print("WARNING: the speed above is not to be trusted: \(why).")
        }
        return (metrics, note, false)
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
