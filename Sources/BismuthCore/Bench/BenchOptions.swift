import Foundation

/// The options of `bismuth-bench run`.
public struct BenchOptions: Sendable {
    public var model = ""
    public var ctx = 4096
    public var promptTokens = 512
    public var genTokens = 128
    public var reps = 5
    public var lmstudio = false
    public var run = "A"
    public var note = ""
    public var name: String?
    public var lmstudioModel: String?
    public var out = "Bench/results/perf-history.jsonl"
    /// Offer the tools (Ask first, all eight) to the model, as the app does.
    public var tools = false
    /// Measure a two-message chat: a cold first message, then a second one with the cache warm. Every rep starts a fresh engine.
    public var followUp = false
    /// Which helper runs the model: `gguf` (bismuth-engine) or `mlx` (bismuth-engine-mlx).
    public var engine = "gguf"

    /// Ask for MTP when the app would (`--mtp auto`).
    public var mtp = false
    /// The DFlash 2 drafter to ask for (`--dflash`); with `--mtp auto` too, MTP is the engine's fallback.
    public var dflash: String?
    /// The file the prompt comes from instead of the filler, and what is in it.
    public var promptFile: String?
    public var promptText: String?
    /// One short unmeasured reply before the first measured one.
    public var warmup = false
    public var thinking = false
    /// Temperature 0.7, top-k 20, top-p 0.95 (what the MTP bar was measured with) instead of greedy.
    public var sampled = false

    public static let usage = """
    usage: bismuth-bench run --model <path> [--ctx 4096] [--prompt-tokens 512] [--gen-tokens 128] [--reps 5] [--lmstudio]
                             [--run <label>] [--note <text>] [--name <short name>] [--lmstudio-model <key>] [--out <history file>]
                             [--tools] [--followup] [--engine gguf|mlx]
                             [--mtp auto|off] [--prompt-file <path>] [--warmup] [--thinking] [--sampled]
                             [--dflash <drafter.gguf>]
           bismuth-bench steps --model <path> [--context 8192] [--steps 6] [--card <tokens>] [--reps 3] [--gen-tokens 16]
                             [--run compaction] [--note <text>] [--out <history file>]
           bismuth-bench launch --app <label>,<path to Bismuth.app>,<git sha> [--app ...] --model <path> [--reps 5] [--settle 15]
                             [--run <label>] [--note <text>] [--out <history file>]
           bismuth-bench browse [--sites ddg,wikipedia,swift-docs,news,js-heavy|all] [--throttle] [--run <label>] [--note <text>]
                             [--out <history file>]
    """

    public struct ParseError: Error, CustomStringConvertible { public var description: String }

    public static func parse(_ arguments: [String]) throws -> BenchOptions {
        guard arguments.first == "run" else { throw ParseError(description: "expected the `run` command") }
        var options = BenchOptions()
        var index = 1
        var gavePromptTokens = false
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
            case "--prompt-tokens":
                options.promptTokens = try integer(flag)
                gavePromptTokens = true
            case "--mtp":
                let mode = try value(flag)
                guard mode == "auto" || mode == "off" else { throw ParseError(description: "--mtp must be auto or off") }
                options.mtp = mode == "auto"
            case "--dflash": options.dflash = (try value(flag) as NSString).expandingTildeInPath
            case "--prompt-file": options.promptFile = (try value(flag) as NSString).expandingTildeInPath
            case "--warmup": options.warmup = true
            case "--thinking": options.thinking = true
            case "--sampled": options.sampled = true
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
        guard !(options.engine == "mlx" && options.mtp) else { throw ParseError(description: "--mtp auto runs on the GGUF engine only") }
        guard !(options.engine == "mlx" && options.dflash != nil) else { throw ParseError(description: "--dflash runs on the GGUF engine only") }
        guard !(options.dflash != nil && (options.followUp || options.lmstudio)) else {
            throw ParseError(description: "--dflash takes neither --followup nor --lmstudio")
        }
        let oneMessageOnly = options.mtp || options.promptFile != nil || options.warmup || options.thinking || options.sampled
        guard !(options.followUp && oneMessageOnly) else {
            throw ParseError(description: "--followup takes none of --mtp auto, --prompt-file, --warmup, --thinking, --sampled")
        }
        guard !(options.lmstudio && (options.warmup || options.thinking || options.sampled)) else {
            throw ParseError(description: "--lmstudio takes none of --warmup, --thinking, --sampled")
        }
        if let file = options.promptFile {
            guard !gavePromptTokens else {
                throw ParseError(description: "--prompt-file and --prompt-tokens do not combine: the file is sent as it is")
            }
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else {
                throw ParseError(description: "cannot read the prompt file \(file)")
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ParseError(description: "the prompt file \(file) is empty")
            }
            options.promptText = text
        }
        return options
    }

    /// The `--prompt-file` prompt of one rep, nil without one. The number keeps a rep from reusing the one before it; it is
    /// the same in every run, so a run with MTP and one without send the same text.
    public func filePrompt(rep: Int) -> String? { promptText.map { "Run \(rep + 1).\n" + $0 } }

    public var scenarioName: String {
        let short = name ?? URL(fileURLWithPath: model).deletingPathExtension().lastPathComponent
        let base = (engine == "mlx" ? "mlx-chat-" : "gguf-chat-") + short.lowercased().replacingOccurrences(of: " ", with: "-")
        return followUp ? base + (tools ? "-turns-tools" : "-turns-chatonly") : base
    }
}

/// What the bench needs to know about DFlash 2. Its verdict is `BenchMTP.verdict` with its own line.
public enum BenchDFlash {
    /// How the engine's stderr line starts when it gives up on DFlash 2.
    public static let offPrefix = "DFlash is off"
}

/// What the bench needs to know about MTP.
public enum BenchMTP {
    /// What the engine writes to stderr when it had to read the chat again inside an MTP round.
    public static let rollbackLine = "MTP: a rollback failed, reading the chat again"

    public static func rollbackRereads(inStderr text: String) -> Int { text.components(separatedBy: rollbackLine).count - 1 }

    /// How the engine's stderr line starts when it gives up on MTP.
    public static let offPrefix = "MTP is off"
    /// A reply shorter than this may end without a round that drafts.
    public static let minTokensToDraft = 8

    /// Whether the numbers of an `--mtp auto` run are MTP's.
    public enum Verdict: Sendable, Equatable {
        case fine
        /// MTP did not run, or stopped: these are not numbers with MTP.
        case missing(String)
        /// MTP ran, but the speed cannot be trusted.
        case untrusted(String)
    }

    /// `drafted` is what each measured reply reported, `stderr` what is left of the engine's, of at most `stderrLimit` bytes.
    public static func verdict(active: Bool, reason: String?, drafted: [Int?], genTokens: Int, stderr: String,
                               stderrLimit: Int = ServerProcess.stderrLimit, offPrefix: String = BenchMTP.offPrefix) -> Verdict {
        let what = offPrefix == BenchMTP.offPrefix ? "MTP" : "DFlash 2"
        guard active else { return .missing(reason ?? "the engine could not start it (see its stderr above)") }
        if stderr.contains(offPrefix) { return .missing("the engine turned \(what) off (see its stderr above)") }
        // The engine reports a count, even 0, for every reply it had a drafter for.
        if let index = drafted.firstIndex(where: { $0 == nil || ($0 == 0 && genTokens >= minTokensToDraft) }) {
            return .missing("nothing was drafted in rep \(index + 1): the drafter dropped out, or it chose not to guess")
        }
        let rereads = rollbackRereads(inStderr: stderr)
        if rereads > 0 { return .untrusted("the chat was read again \(rereads) times after a failed rollback") }
        if stderr.utf8.count >= stderrLimit { return .untrusted("the engine's stderr was cut, so lines about \(what) may be lost") }
        return .fine
    }

    /// Whether `--mtp auto` asks the engine for MTP, and why not when it doesn't.
    public struct Decision: Sendable, Equatable {
        public var params: MTPParams?
        public var reason: String?
        public init(params: MTPParams?, reason: String?) {
            self.params = params
            self.reason = reason
        }
    }

    public static func decide(modelPath: String, contextLength: Int, kvCache: KVCacheType, budget: MemoryBudget) -> Decision {
        guard let entry = ModelCatalog.inspect(modelAt: URL(fileURLWithPath: modelPath)), let info = entry.info else {
            return Decision(params: nil, reason: "the model file cannot be read")
        }
        guard let source = entry.mtp else {
            return Decision(params: nil, reason: "no layer built in and no matching mtp-*.gguf beside the model")
        }
        var estimate = FitEstimator.estimate(info, contextLength: contextLength, kvCache: kvCache)
        estimate.addProjector(fileBytes: entry.projectorURL.map { ModelCatalog.fileBytes(at: $0) } ?? 0)
        guard let params = FitEstimator.mtpParams(info, source: source, beside: estimate, contextLength: contextLength,
                                                  kvCache: kvCache, budget: budget) else {
            return Decision(params: nil, reason: "it does not fit in memory beside the model at context \(contextLength), so the app leaves it off")
        }
        return Decision(params: params, reason: nil)
    }
}
