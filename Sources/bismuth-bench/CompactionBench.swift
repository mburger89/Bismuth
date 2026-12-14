import BismuthCore
import Foundation

/// A chat that fills the context with tool steps and compacts, using the real planner, summary request, card renderer and
/// engine. Each step reads a file of `--file-chars` characters. Per compaction it prints the real prompt before and after,
/// the summary's prefill (time to first token), generation and total time, and how many steps ran between compactions.
///
/// `bismuth-bench compact --model <gguf> --context 8192 --steps 14 --file-chars 5600 [--run compaction] [--note <text>] [--out <file>]`
enum CompactionBench {
    struct Compaction { var stepBefore: Int; var before: Int; var after: Int; var prefillMs: Double; var generateMs: Double; var summaryTokens: Int; var totalMs: Double; var chunks: Int }

    static func run(_ arguments: [String]) async throws {
        var model = "", context = 8192, steps = 14, fileChars = 5_600, run = "compaction", note = "", out = "Bench/results/perf-history.jsonl"
        var index = 2
        func value() throws -> String {
            index += 1
            guard index < arguments.count else { throw BenchRunError("missing value") }
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--model": model = try value()
            case "--context": context = Int(try value()) ?? context
            case "--steps": steps = Int(try value()) ?? steps
            case "--file-chars": fileChars = Int(try value()) ?? fileChars
            case "--run": run = try value()
            case "--note": note = try value()
            case "--out": out = try value()
            default: throw BenchRunError("unknown argument \(arguments[index])")
            }
            index += 1
        }
        guard !model.isEmpty else { throw BenchRunError("--model is required") }
        guard let engine = EngineLocator.engineURL() else { throw BenchRunError("bismuth-engine not found; set BISMUTH_ENGINE_PATH") }
        let load = BenchRunner.currentLoad()
        var tools = await BenchRunner.offeredToolSpecs()
        let client = EngineClient(executable: engine)
        Cleanup.shared.add { await client.stop() }
        _ = try await client.start()
        _ = try await client.load(LoadParams(path: model, contextLength: context, kvCache: .f16, gpuLayers: -1))
        let system = "You are a helpful assistant that works with files on the user's Mac."
        let sampling = Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: BenchRunner.seed, maxTokens: 8, ignoreEOS: true)
        var log = ChatLog()
        let tag = String(UUID().uuidString.prefix(8))
        log.appendUser("Run \(tag). Read the notes in the project files one by one and summarise them.")
        // Real prose: the project's own docs, cut into files of `fileChars` characters (about 1,400 tokens each at 5,600).
        let docs = URL(fileURLWithPath: "docs/superpowers/specs")
        let files = ((try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "md" }.sorted { $0.path < $1.path }
        let corpus = files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
        guard corpus.count > fileChars * 4 else { throw BenchRunError("run from the repository root: docs/superpowers/specs has too little text") }
        var compactions: [Compaction] = []
        var lastCompactionStep = 0
        var previousMessages: [WireMessage]?
        var stepMs: [Double] = []

        func pinned(card: TaskCard) -> String? {
            let facts = TaskFacts.facts(from: log.blocks, covering: Self.newest(log.blocks)?.covered)
            return TaskCardRenderer.renderPinned(card, facts: facts, contextLength: context)
        }
        func params(_ id: String, card: TaskCard, tools: [ToolSpec]) -> GenerateParams {
            GenerateParams(requestID: id, messages: log.wireMessages(systemPrompt: system, images: .textOnly(contextLength: context), pinned: pinned(card: card)),
                           sampling: sampling, thinking: false, tools: tools, toolGrammar: true,
                           taskCard: TaskCardRenderer.renderLive(card, contextLength: context))
        }
        func generate(_ p: GenerateParams) async throws -> (GenerateResult, String, Double) {
            let start = ContinuousClock.now
            var result: GenerateResult?
            var text = ""
            for try await event in await client.generate(p) {
                switch event {
                case .text(let piece): text += piece
                case .finished(let finished): result = finished
                }
            }
            let parts = start.duration(to: .now).components
            guard let result else { throw BenchRunError("generate ended without a result") }
            return (result, text, Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15)
        }

        for step in 1...steps {
            if step > 1 {
                let id = "call-\(step - 1)"
                // The model's short reply before each call, as in the app: it keeps every call in its own assistant message.
                log.beginReply(modelName: "bench")
                log.applyPiece("I will read the next file.")
                log.finishReply(nil)
                let block = log.appendToolCall(ToolCall(id: id, name: "read_file", arguments: ["path": .string("notes/\(step - 1).txt")]))
                let offset = ((step - 2) * fileChars) % max(1, corpus.count - fileChars)
                let text = String(corpus[corpus.index(corpus.startIndex, offsetBy: offset)...].prefix(fileChars))
                log.updateTool(block) { $0.status = .done; $0.result = text }
            }
            var card = Self.card(step: step)
            let baseTools = tools
            var p = params("c-\(step)", card: card, tools: tools)
            let estimate = PromptEstimate.estimate(messages: p.messages, newMessagesFrom: nil, baseline: nil, toolsChars: PromptEstimate.toolsChars(tools),
                                                   card: p.taskCard, compactionID: log.blocks.reversed().compactMap { b -> String? in if case .compaction(let i, _) = b { i } else { nil } }.first,
                                                   blockCount: log.blocks.count, contextLength: context)
            if PromptEstimate.needsCompaction(estimate, contextLength: context), let plan = CompactionPlanner.plan(blocks: log.blocks, contextLength: context) {
                // The real prompt before: a one-token generate on the uncompacted chat.
                var beforeParams = p
                beforeParams.requestID = "before-\(step)"
                let before = try await generate(beforeParams).0.promptTokens
                let (chunks, dropped) = SummaryRequest.transcript(blocks: log.blocks, coveredIDs: plan.coveredIDs, contextLength: context)
                let facts = TaskFacts.facts(from: log.blocks, covering: plan.covered)
                let cardText = [TaskCardRenderer.renderLive(card, contextLength: context), TaskCardRenderer.renderPinned(card, facts: facts, contextLength: context)]
                    .compactMap { $0 }.joined(separator: "\n")
                var previous = Self.newest(log.blocks).flatMap { SummaryRequest.withoutStandIn($0.summary) }
                let cap = CompactionPlanner.summaryCapTokens(contextLength: context)
                var prefill = 0.0, generating = 0.0, total = 0.0, summaryTokens = 0
                var failed = chunks.isEmpty
                for (number, chunk) in chunks.enumerated() {
                    let messages = SummaryRequest.messages(chunk: chunk, previousSummary: previous, card: cardText, hint: nil, capTokens: cap, droppedOldest: dropped)
                    let (result, raw, ms) = try await generate(SummaryRequest.params(requestID: "sum-\(step)-\(number)", messages: messages,
                                                                                       base: Sampling(temperature: 0.3, topP: 0.95, topK: 40, minP: 0, seed: BenchRunner.seed, maxTokens: cap), contextLength: context))
                    prefill += result.timeToFirstTokenMs
                    generating += ms - result.timeToFirstTokenMs
                    total += ms
                    summaryTokens += result.generatedTokens
                    guard let accepted = SummaryRequest.accept(raw, capTokens: cap) else { failed = true; break }
                    previous = accepted
                }
                _ = log.appendCompaction(CompactionRecord(summary: failed ? SummaryRequest.failedSummary(keeping: previous) : (previous ?? SummaryRequest.standIn), summarySkipped: failed,
                                                          covered: plan.covered, clipped: plan.clipped, coveredSteps: plan.coveredSteps, trigger: .auto,
                                                          modelName: "bench", at: Date()))
                if !tools.contains(where: { $0.name == Recall.spec.name }) { tools.append(Recall.spec) }
                card = Self.card(step: step)
                p = params("c-\(step)-after", card: card, tools: tools)
                let after = try await generate(p).0.promptTokens
                compactions.append(Compaction(stepBefore: step, before: before, after: after, prefillMs: prefill, generateMs: generating, summaryTokens: summaryTokens, totalMs: total, chunks: chunks.count))
                print(String(format: "step %d: COMPACTED (%d chunks%@) prompt %d -> %d (%.1f%% of ctx), freed %d tokens (%.1f%% of ctx); summary %d tokens (%.1f tok/s), prefill %.0f ms, generate %.0f ms, total %.0f ms; steps since last compaction %d",
                             step, chunks.count, failed ? ", summary failed" : "", before, after, Double(after) * 100 / Double(context), before - after,
                             Double(before - after) * 100 / Double(context), summaryTokens, Double(summaryTokens) * 1000 / max(generating, 1), prefill, generating, total, step - lastCompactionStep))
                lastCompactionStep = step
                _ = baseTools
            }
            if let previous = previousMessages {
                let firstDiff = zip(previous, p.messages).enumerated().first { $0.element.0 != $0.element.1 }?.offset
                if let firstDiff { print("  (messages differ from the previous step at index \(firstDiff) of \(previous.count))") }
            }
            previousMessages = p.messages
            let (result, _, _) = try await generate(p)
            stepMs.append(result.timeToFirstTokenMs)
            print(String(format: "step %d: prompt %d (%.1f%%), cached %d, ttft %.0f ms", step, result.promptTokens, Double(result.promptTokens) * 100 / Double(context), result.cachedPromptTokens ?? 0, result.timeToFirstTokenMs))
        }
        await client.stop()
        guard !compactions.isEmpty else { print("no compaction happened"); return }
        let gaps = zip([0] + compactions.map(\.stepBefore), compactions.map(\.stepBefore)).map { Double($1 - $0) }
        let freed = compactions.map { Double($0.before - $0.after) }
        let metrics: [(String, BenchStats)] = [
            ("compactionPrefillMs", BenchFormat.stats(compactions.map(\.prefillMs))), ("compactionGenerateMs", BenchFormat.stats(compactions.map(\.generateMs))),
            ("compactionTotalMs", BenchFormat.stats(compactions.map(\.totalMs))), ("summaryTokens", BenchFormat.stats(compactions.map { Double($0.summaryTokens) })),
            ("summaryTokPerSec", BenchFormat.stats(compactions.map { Double($0.summaryTokens) * 1000 / max($0.generateMs, 1) })), ("compactionFreedTokens", BenchFormat.stats(freed)),
            ("compactionAfterPromptPercent", BenchFormat.stats(compactions.map { Double($0.after) * 100 / Double(context) })),
            ("stepsBetweenCompactions", BenchFormat.stats(gaps)), ("stepTtftMs", BenchFormat.stats(stepMs)),
        ]
        for (name, stats) in metrics { print(String(format: "%@: median %.2f [min %.2f, max %.2f]", name, stats.median, stats.min, stats.max)) }
        let short = URL(fileURLWithPath: model).deletingPathExtension().lastPathComponent.lowercased()
        try BenchRunner.appendHistory(out: out, scenario: "compact-\(short)", run: run, load: load, metrics: metrics,
                                      note: "compact ctx=\(context) steps=\(steps) fileChars=\(fileChars) compactions=\(compactions.count) \(note)")
    }

    private static func newest(_ blocks: [ChatBlock]) -> CompactionRecord? {
        for block in blocks.reversed() { if case .compaction(_, let record) = block { return record } }
        return nil
    }

    private static func card(step: Int) -> TaskCard {
        TaskCard(goal: CardLine(text: "Read the project notes one by one and summarise them for the user.", by: .model),
                 plan: [PlanItem(text: "Read the notes in order", status: .doing), PlanItem(text: "Summarise them", status: .todo)], planBy: .model,
                 now: CardLine(text: "Reading note \(step) of the project files.", by: .model),
                 next: CardLine(text: "Read note \(step + 1).", by: .model))
    }
}
