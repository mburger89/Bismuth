import BismuthCore
import Foundation

/// Measurements for the MCP client's lookup mode.
///
/// `bismuth-bench mcp findtools [--tools 500] [--reps 50]`: index build plus one search over `--tools` tools (CPU only).
/// `bismuth-bench mcp catalogue`: size of the six-server catalogue and of `find_tools` (CPU only).
/// `bismuth-bench mcp ttft --model <gguf> [--pairs 5]`: lookup-mode chat against a no-MCP chat, interleaved (GPU).
/// `bismuth-bench mcp grammar --model <gguf> [--names 500] [--rounds 8] [--gen-tokens 128]`: per-token cost of the tool
/// grammar with `--names` extra names against no grammar, interleaved (GPU).
/// Every command takes `[--run <label>] [--out <history file>]`.
enum MCPBench {
    static func run(_ arguments: [String]) async throws {
        guard arguments.count >= 3 else { throw BenchRunError("usage: bismuth-bench mcp findtools|catalogue|ttft|grammar ...") }
        var options: [String: String] = [:]
        var index = 3
        while index + 1 < arguments.count {
            guard arguments[index].hasPrefix("--") else { throw BenchRunError("unknown argument \(arguments[index])") }
            options[String(arguments[index].dropFirst(2))] = arguments[index + 1]
            index += 2
        }
        let out = options["out"] ?? "Bench/results/perf-history.jsonl"
        let label = options["run"] ?? "mcp"
        switch arguments[2] {
        case "findtools": try findTools(count: Int(options["tools"] ?? "") ?? 500, reps: Int(options["reps"] ?? "") ?? 50, run: label, out: out)
        case "catalogue": try catalogue(run: label, out: out)
        case "ttft": try await ttft(options, run: label, out: out)
        case "grammar": try await grammar(options, run: label, out: out)
        default: throw BenchRunError("unknown mcp command \(arguments[2])")
        }
    }

    // MARK: - Synthetic servers

    static let servers = ["github", "files", "calendar", "mail", "notes", "browser"]
    private static let verbs = ["list", "get", "create", "update", "delete", "search", "merge", "close", "open", "move", "rename",
                                "export", "import", "archive", "comment", "assign", "label", "fetch", "send", "read"]
    private static let nouns = ["issue", "pull request", "branch", "commit", "file", "folder", "event", "invite", "message", "thread",
                                "note", "page", "tab", "bookmark", "release", "workflow", "review", "milestone", "draft", "attachment"]

    /// `count` tools spread over six servers, with names, descriptions and parameter schemas of a realistic size.
    static func specs(count: Int) -> [ToolSpec] {
        var out: [ToolSpec] = []
        var used = Set<String>()
        var n = 0
        while out.count < count {
            let verb = verbs[n % verbs.count], noun = nouns[(n / verbs.count + n) % nouns.count]
            let server = servers[n % servers.count]
            var name = verb + "_" + noun.replacingOccurrences(of: " ", with: "_")
            if !used.insert(name).inserted { name += "_\(n)"; used.insert(name) }
            n += 1
            let description = "\(verb.capitalized) a \(noun) in \(server). Takes the \(noun) identifier and optional filters, and returns "
                + "the matching \(noun) records with their titles, owners, timestamps and state. Large results are paged."
            let schema: JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object(["type": .string("string"), "description": .string("The \(noun) identifier")]),
                    "query": .object(["type": .string("string"), "description": .string("Free text filter for the \(noun) list")]),
                    "limit": .object(["type": .string("integer"), "description": .string("How many \(noun) records to return")]),
                ]),
                "required": .array([.string("id")]),
            ])
            var spec = ToolSpec(name: name, description: description, parameters: schema, isReadOnly: false, group: .mcp)
            spec.origin = MCPOrigin(serverID: UUID(), server: server, tool: name, outsideContent: true, unsandboxed: false, readOnlyHint: nil)
            out.append(spec)
        }
        return out
    }

    static func catalogueText() -> String {
        MCPCatalogue.render(servers.map { (server: $0, line: "Tools for \($0) work: records, search and changes.", toolCount: 83) })
    }

    // MARK: - CPU measurements

    static func findTools(count: Int, reps: Int, run: String, out: String) throws {
        let load = BenchRunner.currentLoad()
        let all = specs(count: count)
        let queries = ["list open issues", "send a message to a thread", "merge a pull request", "rename a file in a folder",
                       "create a calendar event", "export notes", "search bookmarks", "assign a review", "delete a draft", "fetch attachment"]
        var sink = 0
        func once(_ query: String) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            let index = MCPToolIndex(all)
            let found = index.search(query, limit: 5)
            sink &+= MCPToolIndex.render(found).count
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        for query in queries { _ = once(query) }
        let samples = (0..<reps).map { once(queries[$0 % queries.count]) }
        let stats = BenchFormat.stats(samples)
        print(String(format: "mcp.findTools%d: index + search + render, median %.3f ms [min %.3f, max %.3f] over %d reps (sink %d); gate <= 20 ms: %@",
                     count, stats.median, stats.min, stats.max, reps, sink, stats.median <= 20 ? "PASS" : "FAIL"))
        try BenchRunner.appendHistory(out: out, scenario: "mcp.findTools\(count)", run: run, load: load, metrics: [("findToolsMs", stats)],
                                      note: "release; index build + one search + render per rep; tools=\(count) over \(servers.count) servers; queries rotate over \(queries.count); gate 20 ms")
    }

    static func catalogue(run: String, out: String) throws {
        let load = BenchRunner.currentLoad()
        let text = catalogueText()
        let header = MCPCatalogue.header.count
        let tokens = PromptEstimate.tokens(chars: text.count)
        let findSpecTokens = PromptEstimate.tokens(chars: PromptEstimate.toolsChars([findToolsSpec]))
        print("mcp.catalogueTokens: \(servers.count) servers, \(text.count) chars (header \(header)), ~\(tokens) tokens by PromptEstimate; find_tools spec ~\(findSpecTokens) tokens")
        print(text)
        let metrics: [(String, BenchStats)] = [
            ("catalogueChars", BenchFormat.stats([Double(text.count)])),
            ("catalogueEstimatedTokens", BenchFormat.stats([Double(tokens)])),
            ("findToolsSpecEstimatedTokens", BenchFormat.stats([Double(findSpecTokens)])),
        ]
        try BenchRunner.appendHistory(out: out, scenario: "mcp.catalogueTokens", run: run, load: load, metrics: metrics,
                                      note: "6 servers, one line each (about 50 chars) with the count; tokens = chars/4 (PromptEstimate); real engine tokens are in mcp.ttft")
    }

    static var findToolsSpec: ToolSpec {
        ToolSpec(name: "find_tools", description: "Search the tools of the MCP servers listed in the system prompt. Returns up to 5 tools with their parameters; call them by name afterwards.",
                 parameters: .object(["type": .string("object"), "properties": .object([
                     "query": .object(["type": .string("string"), "description": .string("What you want to do, in a few words")]),
                     "server": .object(["type": .string("string"), "description": .string("Only search this server")])]),
                     "required": .array([.string("query")])]),
                 isReadOnly: true, group: .chat)
    }

    // MARK: - GPU measurements

    private static func start(_ options: [String: String]) async throws -> (EngineClient, Int) {
        guard let model = options["model"], !model.isEmpty else { throw BenchRunError("--model is required") }
        guard let engine = EngineLocator.engineURL() else { throw BenchRunError("bismuth-engine not found; set BISMUTH_ENGINE_PATH") }
        let client = EngineClient(executable: engine)
        Cleanup.shared.add { await client.stop() }
        _ = try await client.start()
        let context = Int(options["context"] ?? "") ?? 8192
        _ = try await client.load(LoadParams(path: (model as NSString).expandingTildeInPath, contextLength: context, kvCache: .f16, gpuLayers: -1))
        return (client, context)
    }

    private static func generate(_ client: EngineClient, _ params: GenerateParams) async throws -> (GenerateResult, String) {
        var result: GenerateResult?
        var text = ""
        for try await event in await client.generate(params) {
            switch event {
            case .text(let piece): text += piece
            case .finished(let finished): result = finished
            }
        }
        guard let result else { throw BenchRunError("generate ended without a result") }
        return (result, text)
    }

    /// First step of a chat, cold and then warm (a second user message), in lookup mode (catalogue + find_tools + 500-name
    /// grammar) and with no MCP, alternating which goes first. `--pairs` pairs.
    static func ttft(_ options: [String: String], run: String, out: String) async throws {
        let pairs = Int(options["pairs"] ?? "") ?? 5
        let load = BenchRunner.currentLoad()
        let builtin = await BenchRunner.offeredToolSpecs()
        let all = specs(count: 500)
        let (client, _) = try await start(options)
        defer { Task { await client.stop() } }
        let base = "You are a helpful assistant that works with files on the user's Mac."
        let sampling = Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: BenchRunner.seed, maxTokens: 8, ignoreEOS: true)
        func params(_ id: String, lookup: Bool, tag: String, question: String) -> GenerateParams {
            let system = "Run \(tag).\n" + base + (lookup ? "\n\n" + catalogueText() : "")
            let tools = builtin + (lookup ? [findToolsSpec] : [])
            return GenerateParams(requestID: id, messages: [WireMessage(role: "system", content: system), WireMessage(role: "user", content: question)],
                                  sampling: sampling, thinking: false, tools: tools, toolGrammar: true,
                                  grammarToolNames: lookup ? all.map(\.name) : nil)
        }
        // Warm-up: shader compile and first-load costs stay out of the pairs.
        _ = try await generate(client, params("warm", lookup: false, tag: "warm", question: "Say hello."))
        var coldDiff: [Double] = [], warmDiff: [Double] = [], lookupCold: [Double] = [], plainCold: [Double] = [], lookupWarm: [Double] = [], plainWarm: [Double] = []
        var lookupTokens = 0, plainTokens = 0
        for pair in 0..<pairs {
            var cold: [Bool: Double] = [:], warm: [Bool: Double] = [:]
            let order = pair % 2 == 0 ? [false, true] : [true, false]
            for lookup in order {
                let tag = UUID().uuidString.prefix(8) + (lookup ? "L" : "P")
                let first = try await generate(client, params("c-\(pair)-\(lookup)", lookup: lookup, tag: String(tag), question: "List the files in my Documents folder."))
                let second = try await generate(client, params("w-\(pair)-\(lookup)", lookup: lookup, tag: String(tag), question: "What time is it in Paris?"))
                cold[lookup] = first.0.timeToFirstTokenMs
                warm[lookup] = second.0.timeToFirstTokenMs
                if lookup { lookupTokens = first.0.promptTokens } else { plainTokens = first.0.promptTokens }
            }
            coldDiff.append(cold[true, default: 0] - cold[false, default: 0])
            warmDiff.append(warm[true, default: 0] - warm[false, default: 0])
            lookupCold.append(cold[true, default: 0]); plainCold.append(cold[false, default: 0]); lookupWarm.append(warm[true, default: 0]); plainWarm.append(warm[false, default: 0])
            print(String(format: "pair %d (%@ first): cold lookup %.1f vs plain %.1f ms (diff %+.1f); warm lookup %.1f vs plain %.1f ms (diff %+.1f)",
                         pair + 1, order[0] ? "lookup" : "plain", cold[true, default: 0], cold[false, default: 0], cold[true, default: 0] - cold[false, default: 0], warm[true, default: 0], warm[false, default: 0], warm[true, default: 0] - warm[false, default: 0]))
        }
        print("prompt tokens (engine): lookup \(lookupTokens), plain \(plainTokens), catalogue + find_tools cost \(lookupTokens - plainTokens)")
        await client.stop()
        let metrics: [(String, BenchStats)] = [
            ("lookupColdTtftMs", BenchFormat.stats(lookupCold)), ("plainColdTtftMs", BenchFormat.stats(plainCold)),
            ("coldTtftDiffMs", BenchFormat.stats(coldDiff)),
            ("lookupWarmTtftMs", BenchFormat.stats(lookupWarm)), ("plainWarmTtftMs", BenchFormat.stats(plainWarm)),
            ("warmTtftDiffMs", BenchFormat.stats(warmDiff)),
            ("lookupPromptTokens", BenchFormat.stats([Double(lookupTokens)])), ("plainPromptTokens", BenchFormat.stats([Double(plainTokens)])),
        ]
        for (name, stats) in metrics { print(String(format: "%@: median %.2f [min %.2f, max %.2f]", name, stats.median, stats.min, stats.max)) }
        try BenchRunner.appendHistory(out: out, scenario: "mcp.ttft-" + URL(fileURLWithPath: options["model"] ?? "").deletingPathExtension().lastPathComponent.lowercased(),
                                      run: run, load: load, metrics: metrics,
                                      note: "\(pairs) interleaved pairs (order alternates); lookup = 6-server catalogue + find_tools + 500-name grammar on top of the 8 built-in tools; plain = built-ins only; cold = unique system prefix, warm = second message in the same chat; max 8 tokens; ctx 8192")
    }

    /// Generation speed with no grammar, with the tool grammar over the offered tools only, and with 500 extra names (the
    /// lookup-mode grammar). The model writes a tool call with a long argument, so the grammar is live for the whole run.
    static func grammar(_ options: [String: String], run: String, out: String) async throws {
        let names = Int(options["names"] ?? "") ?? 500
        let rounds = Int(options["rounds"] ?? "") ?? 8
        let genTokens = Int(options["gen-tokens"] ?? "") ?? 128
        let load = BenchRunner.currentLoad()
        let builtin = await BenchRunner.offeredToolSpecs()
        let extra = specs(count: names).map(\.name)
        let (client, _) = try await start(options)
        let system = "You are a helpful assistant. You answer by calling a tool. Reply with exactly one tool call in the format <tool_call>{\"name\": ..., \"arguments\": {...}}</tool_call>."
        let question = "Use the tool find_tools with a query that is a very long description, at least 300 words, of everything you could want to do with files, mail, calendars and notes."
        let tools = builtin + [findToolsSpec]
        enum Arm: String, CaseIterable { case none, grammar, grammarPlusNames }
        func params(_ arm: Arm, _ id: String) -> GenerateParams {
            GenerateParams(requestID: id, messages: [WireMessage(role: "system", content: system), WireMessage(role: "user", content: question)],
                           sampling: Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: BenchRunner.seed, maxTokens: genTokens, ignoreEOS: false),
                           thinking: false, tools: tools, toolGrammar: arm != .none, grammarToolNames: arm == .grammarPlusNames ? extra : nil)
        }
        _ = try await generate(client, params(.none, "warm"))
        var perToken: [Arm: [Double]] = [:]
        var generated: [Arm: Int] = [:]
        var sample: [Arm: String] = [:]
        for round in 0..<rounds {
            let all = Arm.allCases
            let order = Array(all[(round % all.count)...] + all[..<(round % all.count)])
            for arm in order {
                let (result, text) = try await generate(client, params(arm, "g-\(round)-\(arm.rawValue)"))
                // Decode time per token after the first: 1000 / tok/s.
                perToken[arm, default: []].append(1000 / max(result.tokensPerSecond, 0.001))
                generated[arm] = result.generatedTokens
                if sample[arm] == nil { sample[arm] = text }
            }
        }
        await client.stop()
        var metrics: [(String, BenchStats)] = []
        var medians: [Arm: Double] = [:]
        for arm in Arm.allCases {
            let stats = BenchFormat.stats(perToken[arm] ?? [])
            medians[arm] = stats.median
            metrics.append(("msPerToken-\(arm.rawValue)", stats))
            print(String(format: "%@: %.3f ms/token median [min %.3f, max %.3f], generated %d tokens; starts: %@", arm.rawValue, stats.median, stats.min, stats.max,
                         generated[arm] ?? 0, String((sample[arm] ?? "").prefix(80)).replacingOccurrences(of: "\n", with: "\\n")))
        }
        let diffNames = (medians[.grammarPlusNames] ?? 0) - (medians[.none] ?? 0)
        let diffGrammar = (medians[.grammar] ?? 0) - (medians[.none] ?? 0)
        print(String(format: "grammar over none: %+.3f ms/token; grammar + %d names over none: %+.3f ms/token; the names alone: %+.3f ms/token",
                     diffGrammar, names, diffNames, diffNames - diffGrammar))
        metrics.append(("grammarMinusNoneMsPerToken", BenchStats(median: diffGrammar, min: diffGrammar, max: diffGrammar)))
        metrics.append(("grammarNamesMinusNoneMsPerToken", BenchStats(median: diffNames, min: diffNames, max: diffNames)))
        try BenchRunner.appendHistory(out: out, scenario: "mcp.grammar-" + URL(fileURLWithPath: options["model"] ?? "").deletingPathExtension().lastPathComponent.lowercased(),
                                      run: run, load: load, metrics: metrics,
                                      note: "\(rounds) interleaved rounds (arm order rotates), up to \(genTokens) tokens each (no ignoreEOS: a finished grammar leaves no stack to sample from), temp 0, engine forced to use the JSON grammar on Nemotron (its own format is XML, which gets none); arms: none, grammar over the offered tools, grammar + \(names) extra names (prefix trie); ms/token = 1000 / engine tok/s")
    }
}
