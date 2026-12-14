import BismuthCore
import Foundation

/// One tool run, step by step: a user request, then per step an assistant call and a ~600-token tool result, with a task
/// card of `--card` tokens (its `Now:` line changing every step) after the last message. Every rep starts a fresh engine
/// so no cache survives it. Prints per-step time to first token and cached prompt tokens.
///
/// `bismuth-bench steps --model <gguf> --context 8192 --steps 6 --card <tokens> | --live-card --reps 3 [--gen-tokens 16] [--run compaction] [--note <text>] [--out <file>]`
enum StepsBench {
    struct Options {
        var model = ""
        var context = 8192
        var steps = 6
        var card = 0
        var liveCard = false
        var reps = 3
        var genTokens = 16
        var run = "compaction"
        var note = ""
        var out = "Bench/results/perf-history.jsonl"

        static func parse(_ arguments: [String]) throws -> Options {
            var options = Options()
            var index = 2
            func value(_ flag: String) throws -> String {
                index += 1
                guard index < arguments.count else { throw BenchRunError("\(flag) needs a value") }
                return arguments[index]
            }
            func integer(_ flag: String, minimum: Int) throws -> Int {
                guard let number = Int(try value(flag)), number >= minimum else { throw BenchRunError("\(flag) needs an integer >= \(minimum)") }
                return number
            }
            while index < arguments.count {
                let flag = arguments[index]
                switch flag {
                case "--model": options.model = try value(flag)
                case "--context": options.context = try integer(flag, minimum: 512)
                case "--steps": options.steps = try integer(flag, minimum: 2)
                case "--live-card": options.liveCard = true
                case "--card": options.card = try integer(flag, minimum: 0)
                case "--reps": options.reps = try integer(flag, minimum: 1)
                case "--gen-tokens": options.genTokens = try integer(flag, minimum: 1)
                case "--run": options.run = try value(flag)
                case "--note": options.note = try value(flag)
                case "--out": options.out = try value(flag)
                default: throw BenchRunError("unknown argument \(flag)")
                }
                index += 1
            }
            guard !options.model.isEmpty else { throw BenchRunError("--model is required") }
            return options
        }
    }

    struct Step { var ttftMs: Double; var cached: Int; var prompt: Int }

    static func run(_ arguments: [String]) async throws {
        let options = try Options.parse(arguments)
        let load = BenchRunner.currentLoad()
        let specs = await BenchRunner.offeredToolSpecs()
        print(String(format: "load %.2f, card %d tokens (0 with --live-card), %d steps, %d reps, context %d", load ?? -1, options.card, options.steps,
                     options.reps, options.context))
        var reps: [[Step]] = []
        for index in 0..<options.reps {
            let steps = try await oneRun(options, tools: specs, index: index)
            for (number, step) in steps.enumerated() {
                print(String(format: "rep %d step %d: ttft %.1f ms, prompt %d, cached %d", index + 1, number + 1, step.ttftMs, step.prompt, step.cached))
            }
            reps.append(steps)
        }
        for number in 0..<options.steps {
            let ttft = BenchFormat.stats(reps.map { $0[number].ttftMs })
            let cached = BenchFormat.stats(reps.map { Double($0[number].cached) })
            print(String(format: "step %d: median ttft %.1f ms, median cached %.0f of %d, decoded %.0f", number + 1, ttft.median, cached.median, reps[0][number].prompt, Double(reps[0][number].prompt) - cached.median))
        }
        let later = reps.flatMap { $0.dropFirst() }
        let metrics: [(String, BenchStats)] = [
            ("stepTtftMs", BenchFormat.stats(later.map(\.ttftMs))),
            ("stepCachedTokens", BenchFormat.stats(later.map { Double($0.cached) })),
            ("stepFirstTtftMs", BenchFormat.stats(reps.map { $0[0].ttftMs })),
        ]
        for (name, stats) in metrics { print(String(format: "%@: median %.2f [min %.2f, max %.2f]", name, stats.median, stats.min, stats.max)) }
        let short = URL(fileURLWithPath: options.model).deletingPathExtension().lastPathComponent.lowercased()
        try BenchRunner.appendHistory(
            out: options.out, scenario: "steps-\(short)-card=\(options.liveCard ? "live" : String(options.card))", run: options.run, load: load, metrics: metrics,
            note: "steps card=\(options.liveCard ? "live(real renderLive)" : String(options.card)) ctx=\(options.context) steps=\(options.steps) reps=\(options.reps) fresh engine per rep " + options.note)
    }

    private static func oneRun(_ options: Options, tools: [ToolSpec], index: Int) async throws -> [Step] {
        guard let engine = EngineLocator.engineURL() else { throw BenchRunError("bismuth-engine not found; set BISMUTH_ENGINE_PATH") }
        let client = EngineClient(executable: engine)
        Cleanup.shared.add { await client.stop() }
        do {
            _ = try await client.start()
            _ = try await client.load(LoadParams(path: options.model, contextLength: options.context, kvCache: .f16, gpuLayers: -1))
            let tag = UUID().uuidString.prefix(8)
            var messages = [WireMessage(role: "user", content: "Run \(index + 1)-\(tag). Read the notes in the project files one by one and summarise them.")]
            var steps: [Step] = []
            for number in 1...options.steps {
                if number > 1 {
                    let id = "call-\(number - 1)"
                    messages.append(WireMessage(role: "assistant", content: "",
                                                toolCalls: [WireToolCall(id: id, name: "read_file", arguments: ["path": .string("notes/\(number - 1).txt")])]))
                    messages.append(WireMessage(role: "tool", content: toolResult(step: number - 1, tag: String(tag)), toolCallID: id, name: "read_file"))
                }
                let card = options.liveCard ? Self.liveCard(step: number, contextLength: options.context)
                    : options.card > 0 ? Self.card(tokens: options.card, step: number) : nil
                let params = GenerateParams(
                    requestID: "steps-\(index)-\(number)", messages: messages,
                    sampling: Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: BenchRunner.seed, maxTokens: options.genTokens, ignoreEOS: true),
                    thinking: false, tools: tools, toolGrammar: true, taskCard: card)
                var result: GenerateResult?
                for try await event in await client.generate(params) {
                    if case .finished(let finished) = event { result = finished }
                }
                guard let result else { throw BenchRunError("generate ended without a result") }
                steps.append(Step(ttftMs: result.timeToFirstTokenMs, cached: result.cachedPromptTokens ?? 0, prompt: result.promptTokens))
            }
            await client.stop()
            return steps
        } catch {
            await client.stop()
            throw error
        }
    }

    /// About 600 tokens of distinct text per step (about 4 characters a token).
    static func toolResult(step: Int, tag: String) -> String {
        var lines: [String] = []
        var number = 0
        while lines.joined(separator: "\n").count < 1_300 {
            number += 1
            lines.append("Note \(step).\(number) [\(tag)]: the \(["harbour", "orchard", "quarry", "library", "foundry"][number % 5]) ledger lists \(step * 97 + number * 13) items.")
        }
        return lines.joined(separator: "\n")
    }

    /// A card of about `tokens` tokens: the wrapper, a goal, a `Now:` line that changes with the step, and filler lines.
    static func card(tokens: Int, step: Int) -> String {
        var lines = ["[Task card — kept by Bismuth for this chat. Not a message from the user.]",
                     "Goal: read the project notes one by one and summarise them.",
                     "Now: reading note \(step) of the project files."]
        var number = 0
        let tail = "[End of task card]"
        while (lines.joined(separator: "\n").count + tail.count) / 4 < tokens {
            number += 1
            lines.append("Done: read note \(number), recorded its ledger total for the final summary.")
        }
        lines.append(tail)
        return lines.joined(separator: "\n")
    }

    /// A realistic live card from the real renderer: a goal, a 7-step plan with 3 done, now and next, 2 decisions and the
    /// line of the three newest facts (128-character temp paths, as the live tests make). `Now:` and the facts change each step.
    static func liveCard(step: Int, contextLength: Int) -> String? {
        let folder = "/private/var/folders/67/mp31lvkj38b4dbjrq20qyjlw0000gn/T/bismuth-live-cmp-592ACE7D-1F2E-4C3B-9A8D-0123456789AB/notes"
        let recent = (max(1, step - 2)...max(1, step)).map {
            TaskFact(step: $0, tool: "read_file", target: folder + String(format: "/note-%02d.md", $0), outcome: .ok, chars: 5_000 + $0)
        }
        let plan = [("Find the project notes folder", PlanStatus.done), ("Read the first three notes", .done),
                    ("Record each note's ledger total", .done), ("Read the remaining notes one by one", .doing),
                    ("Check the totals against each other", .todo), ("Write a short summary of every note", .todo),
                    ("Send the summary to the user", .todo)]
        let card = TaskCard(
            goal: CardLine(text: "Read the project notes one by one and summarise them for the user.", by: .model),
            plan: plan.map { PlanItem(text: $0.0, status: $0.1) }, planBy: .model,
            now: CardLine(text: "Reading note \(step) of the project files and recording its ledger total.", by: .model),
            next: CardLine(text: "Read note \(step + 1), then compare the totals.", by: .model),
            decisions: [CardLine(text: "Read the notes in order; do not skip any.", by: .model),
                        CardLine(text: "Keep the summary under 200 words.", by: .user)])
        return TaskCardRenderer.renderLive(card, contextLength: contextLength, recent: recent)
    }
}
