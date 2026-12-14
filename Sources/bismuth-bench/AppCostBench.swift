import BismuthCore
import Foundation

/// Per-step cost of the compaction work on a 1,000-block chat, in a release build: the live card render, the planner's check,
/// the cheap (baseline) estimate, the full recount, and building the wire messages. The app runs the planner and the full
/// recount off the main actor; the others run on it.
///
/// `bismuth-bench appcost [--blocks 1000] [--reps 200] [--context 8192] [--run compaction] [--out <file>]`
enum AppCostBench {
    static func run(_ arguments: [String]) throws {
        var blocks = 1_000, reps = 200, context = 8_192, run = "compaction", out = "Bench/results/perf-history.jsonl"
        var index = 2
        while index + 1 < arguments.count {
            switch arguments[index] {
            case "--blocks": blocks = Int(arguments[index + 1]) ?? blocks
            case "--reps": reps = Int(arguments[index + 1]) ?? reps
            case "--context": context = Int(arguments[index + 1]) ?? context
            case "--run": run = arguments[index + 1]
            case "--out": out = arguments[index + 1]
            default: throw BenchRunError("unknown argument \(arguments[index])")
            }
            index += 2
        }
        let load = BenchRunner.currentLoad()
        var log = ChatLog()
        log.appendUser("Read the notes one by one and summarise them.")
        var step = 0
        while log.blocks.count < blocks {
            step += 1
            let block = log.appendToolCall(ToolCall(id: "c\(step)", name: "read_file", arguments: ["path": .string("notes/\(step).txt")]))
            log.updateTool(block) { $0.status = .done; $0.result = StepsBench.toolResult(step: step, tag: "cost") + String(repeating: " x", count: 2_000) }
        }
        let card = StepsBench.liveCard(step: step, contextLength: context)
        let cardState = TaskCard(goal: CardLine(text: "Read the notes.", by: .model), now: CardLine(text: "Reading note \(step).", by: .model))
        let tools = [ReadFileTool().spec, ListDirectoryTool().spec, ShellTool().spec]
        let system = "You are a helpful assistant that works with files on the user's Mac."
        let wire = log.wireMessages(systemPrompt: system)
        let baseline = PromptBaseline(promptTokens: 6_000, blockCount: log.blocks.count - 1, cardChars: card?.count ?? 0, compactionID: nil)

        func time(_ name: String, _ body: () -> Void) -> (String, BenchStats) {
            body()
            var samples: [Double] = []
            for _ in 0..<reps {
                let start = DispatchTime.now().uptimeNanoseconds
                body()
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            let stats = BenchFormat.stats(samples)
            print(String(format: "%@: median %.4f ms [min %.4f, max %.4f]", name, stats.median, stats.min, stats.max))
            return (name, stats)
        }
        var sink = 0
        let metrics = [
            time("cardRenderMs") { sink &+= TaskCardRenderer.renderLive(cardState, contextLength: context)?.count ?? 0 },
            time("estimateBaselineMs") {
                sink &+= PromptEstimate.estimate(messages: wire, newMessagesFrom: wire.count - 2, baseline: baseline, toolsChars: 3_000, card: card,
                                                 compactionID: nil, blockCount: log.blocks.count, contextLength: context)
            },
            time("wireMessagesMs") { sink &+= log.wireMessages(systemPrompt: system).count },
            time("plannerCheckMs") { sink &+= CompactionPlanner.plan(blocks: log.blocks, contextLength: context)?.coveredSteps ?? 0 },
            time("estimateFullRecountMs") {
                sink &+= PromptEstimate.estimate(messages: wire, newMessagesFrom: nil, baseline: nil, toolsChars: PromptEstimate.toolsChars(tools), card: card,
                                                 compactionID: nil, blockCount: log.blocks.count, contextLength: context)
            },
        ]
        let mainActor = metrics.filter { ["cardRenderMs", "estimateBaselineMs", "wireMessagesMs"].contains($0.0) }.reduce(0) { $0 + $1.1.median }
        print(String(format: "main-actor total per step (card render + baseline estimate + wire messages): %.4f ms (sink %d)", mainActor, sink))
        try BenchRunner.appendHistory(out: out, scenario: "appcost-blocks=\(blocks)", run: run, load: load, metrics: metrics,
                                      note: "release, ctx=\(context), reps=\(reps); main actor in the app: cardRender, estimateBaseline, wireMessages; off main: plannerCheck, estimateFullRecount")
    }
}
