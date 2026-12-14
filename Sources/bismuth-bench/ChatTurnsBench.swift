import BismuthBrowse
import BismuthCore
import Foundation

/// The cost of offering tools: the first message of a chat with a cold cache and the second with the cache warm, with or
/// without the eight tools in the prompt (`--tools`, Ask first). Every rep starts a fresh engine so no cache survives it.
extension BenchRunner {
    struct TurnRep {
        var coldTtftMs: Double
        var warmTtftMs: Double
        var coldPromptTokens: Int
        var warmPromptTokens: Int
        var warmCachedTokens: Int
        var loadMs: Double
    }

    /// The eight tools the app offers at Ask first: the file tools, the shell tool and the five web tools.
    @MainActor
    static func offeredToolSpecs() -> [ToolSpec] {
        let session = BrowseSession(dataStoreID: UUID())
        let all = [ReadFileTool().spec, ListDirectoryTool().spec, ShellTool().spec]
            + BrowseTools.all(session: session, engine: { .duckDuckGo }).map(\.spec)
        let home = FileManager.default.homeDirectoryForCurrentUser
        return PermissionPolicy.offeredTools(all, settings: .defaults(home: home), level: .askFirst)
    }

    static func runFollowUp(_ options: BenchOptions, load: Double?) async throws -> Bool {
        let specs: [ToolSpec]? = options.tools ? await offeredToolSpecs() : nil
        if let specs { print("offering \(specs.count) tools: \(specs.map(\.name).joined(separator: ", "))") }
        var reps: [TurnRep] = []
        for index in 0..<options.reps {
            let rep = try await oneChat(options, tools: specs, index: index)
            print(String(format: "rep %d: cold ttft %.1f ms (%d prompt tok), warm ttft %.1f ms (%d prompt tok, %d cached)",
                         index + 1, rep.coldTtftMs, rep.coldPromptTokens, rep.warmTtftMs, rep.warmPromptTokens, rep.warmCachedTokens))
            reps.append(rep)
        }
        let metrics: [(String, BenchStats)] = [
            ("bismuthLoadMs", BenchFormat.stats(reps.map(\.loadMs))),
            ("bismuthTtftMs", BenchFormat.stats(reps.map(\.coldTtftMs))),
            ("bismuthTtftWarmMs", BenchFormat.stats(reps.map(\.warmTtftMs))),
            ("bismuthPromptTokens", BenchFormat.stats(reps.map { Double($0.coldPromptTokens) })),
            ("bismuthWarmPromptTokens", BenchFormat.stats(reps.map { Double($0.warmPromptTokens) })),
            ("bismuthWarmCachedTokens", BenchFormat.stats(reps.map { Double($0.warmCachedTokens) })),
        ]
        for (name, stats) in metrics { print(String(format: "%@: median %.2f [min %.2f, max %.2f]", name, stats.median, stats.min, stats.max)) }
        try appendHistory(out: options.out, scenario: options.scenarioName, run: options.run, load: load, metrics: metrics,
                          note: "turns tools=\(options.tools ? "askFirst8" : "chatOnly") ctx=\(options.ctx) reps=\(options.reps) fresh engine per rep " + options.note)
        return true
    }

    private static func oneChat(_ options: BenchOptions, tools: [ToolSpec]?, index: Int) async throws -> TurnRep {
        guard let engine = EngineLocator.engineURL() else { throw BenchRunError("bismuth-engine not found; set BISMUTH_ENGINE_PATH") }
        let client = EngineClient(executable: engine)
        Cleanup.shared.add { await client.stop() }
        do {
            _ = try await client.start()
            let loaded = try await client.load(LoadParams(path: options.model, contextLength: options.ctx, kvCache: .f16, gpuLayers: -1))
            let tag = UUID().uuidString.prefix(8)
            var messages = [WireMessage(role: "user", content: "Run \(index + 1)-\(tag). Say hello in one short sentence.")]
            let first = try await send(client, id: "turn-\(index)-1", messages: messages, tools: tools, options: options)
            messages.append(WireMessage(role: "assistant", content: first.text.isEmpty ? "Hello." : first.text))
            messages.append(WireMessage(role: "user", content: "Now name one river in one short sentence."))
            let second = try await send(client, id: "turn-\(index)-2", messages: messages, tools: tools, options: options)
            await client.stop()
            return TurnRep(coldTtftMs: first.result.timeToFirstTokenMs, warmTtftMs: second.result.timeToFirstTokenMs,
                           coldPromptTokens: first.result.promptTokens, warmPromptTokens: second.result.promptTokens,
                           warmCachedTokens: second.result.cachedPromptTokens ?? 0, loadMs: loaded.loadMilliseconds)
        } catch {
            await client.stop()
            throw error
        }
    }

    private static func send(_ client: EngineClient, id: String, messages: [WireMessage], tools: [ToolSpec]?,
                             options: BenchOptions) async throws -> (text: String, result: GenerateResult) {
        let params = GenerateParams(
            requestID: id, messages: messages,
            sampling: Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: seed, maxTokens: options.genTokens, ignoreEOS: false),
            thinking: false, tools: tools, toolGrammar: tools == nil ? nil : true)
        var text = ""
        var result: GenerateResult?
        for try await event in await client.generate(params) {
            switch event {
            case .text(let piece): text += piece
            case .finished(let finished): result = finished
            }
        }
        guard let result else { throw BenchRunError("generate ended without a result") }
        return (text, result)
    }
}
