// A scripted stand-in for `bismuth-engine`, used by every UI and client test. Same wire protocol, no model.
// Behaviour comes from env BISMUTH_FAKE_SCRIPT (JSON):
//   {"tokens":[...],"delayMs":5,"crashAfter":null,"stopReason":"endOfText",
//    "templateFallback":false,"loadDelayMs":0,"helloBuild":"fake",
//    "replies":[["a"],["b"]],"recordParamsTo":"/path/params.jsonl","canSeeImages":false,"opensThinking":false,"failImages":false,"failDelayMs":0}
// `replies`: generate call n streams replies[n] (the last entry repeats) instead of `tokens`.
// `recordParamsTo`: every generate appends its params, as received, to that file as one JSON line.
// `recordCancelsTo`: every cancel notification appends its params to that file as one JSON line.
// `replyStopReasons`: generate call n ends with replyStopReasons[n] (when present and not empty) instead of `stopReason`.
// `loadImageMinTokens`: the load result's imageMinTokens.
// `loadImageTokenPixels`: the load result's imageTokenPixels.
// `loadImageMaxTokens`: the load result's imageMaxTokens.
// `imageTokensEach`: a chat generate that sends images reports this many KV cells for each image path (LoadResult/GenerateResult.imageTokens).
// `contextFullOverTokens`: a generate whose (message chars + taskCard chars) / 4 is over this ends `contextFull` with no tokens,
//   and takes no entry of `replies`.
// `summaryTokens`: a generate that is a summary request (its first message is the summarising instruction) streams these tokens
//   and takes no entry of `replies`, so a script need not know when the app compacts.
// `summaryFailFrom`: summary request n (counting from 0) and every later one ends `contextFull` with no tokens.
// `failLoadPathContaining`: a load whose model path contains this text fails with an engine error.
// `reportPromptTokens`, `reportTokensPerSecond`: chat generate call n reports promptTokens / tokensPerSecond of entry n (the last
//   repeats) instead of the measured ones. Summary generates are untouched.
// `failImages`: a generate whose messages carry imagePaths fails with the projector-load error (after being recorded).
// `numberCalls`: every `{n}` in a streamed token of a chat generate becomes that generate's 1-based call number, so a script that
//   repeats its last entry can still make each call distinct (an identical repeated call would make the app pause the reply).
// `needsReloadAtCall`: chat generate call n streams its tokens, then fails with engineNeedsReload (as a fatal decode does): the
//   fake model is dropped, and every generate fails the same way until the next load.
// `needsReloadOnSummary`: the first summary request does the same (after streaming its tokens).
// `prefillMs`: a generate with `prefillOnly` takes this long (ending early with `cancelled` on a cancel), streams nothing, takes no
//   entry of `replies` and reports 0 generated tokens. `failPrefill`: such a generate fails with an engine error instead.
// `recordNotesTo`: what arrives about saved chats is appended to that file, one JSON line each: {"method","params"} for every load,
//   unload, `chat.turnEnded`, `chat.forget`, `chats.flush` and `chats.saving`, {"method":"chat.generate","params":{chatID,
//   prefillOnly}} for every generate, and {"method":"<method> answered"} when one of the four saved-chat requests (or a read)
//   is answered.
// `loadGate`: a load is answered only once a file is at this path.
// `noteDelayMs`: the four saved-chat requests are answered only after this long (a very long one stands for a hung helper).
// It exits when stdin closes, so a dropped client never leaks it.
import BismuthCore
import Foundation

struct Script: Decodable {
    var tokens: [String] = ["Hello", " world"]
    var delayMs: Int = 0
    var crashAfter: Int?
    var ignoreCancel: Bool = false
    var stopReason: StopReason = .endOfText
    var templateFallback: Bool = false
    var loadDelayMs: Int = 0
    var helloBuild: String = "fake"
    var helloDelayMs: Int = 0
    var replies: [[String]]?
    var recordParamsTo: String?
    /// A load that asks for DFlash 2 answers that it did not start.
    var dflashFails: Bool = false
    var recordCancelsTo: String?
    var canSeeImages: Bool = false
    var opensThinking: Bool = false
    var failImages: Bool = false
    var failDelayMs: Int = 0
    var replyStopReasons: [String] = []
    var contextFullOverTokens: Int = 0
    var summaryTokens: [String]?
    var summaryFailFrom: Int?
    var failLoadPathContaining: String?
    var reportPromptTokens: [Int] = []
    var reportTokensPerSecond: [Double] = []
    var numberCalls: Bool = false
    var loadImageMinTokens: Int?
    var imageTokensEach: Int?
    var loadImageTokenPixels: Int?
    var loadImageMaxTokens: Int?
    var needsReloadAtCall: Int?
    var needsReloadOnSummary: Bool = false
    var prefillMs: Int = 0
    var failPrefill: Bool = false
    var recordNotesTo: String?
    var noteDelayMs: Int = 0
    var loadGate: String?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        tokens = try c.decodeIfPresent([String].self, forKey: .tokens) ?? tokens
        delayMs = try c.decodeIfPresent(Int.self, forKey: .delayMs) ?? 0
        crashAfter = try c.decodeIfPresent(Int.self, forKey: .crashAfter)
        ignoreCancel = try c.decodeIfPresent(Bool.self, forKey: .ignoreCancel) ?? false
        stopReason = try c.decodeIfPresent(StopReason.self, forKey: .stopReason) ?? .endOfText
        templateFallback = try c.decodeIfPresent(Bool.self, forKey: .templateFallback) ?? false
        loadDelayMs = try c.decodeIfPresent(Int.self, forKey: .loadDelayMs) ?? 0
        helloBuild = try c.decodeIfPresent(String.self, forKey: .helloBuild) ?? "fake"
        helloDelayMs = try c.decodeIfPresent(Int.self, forKey: .helloDelayMs) ?? 0
        replies = try c.decodeIfPresent([[String]].self, forKey: .replies)
        recordParamsTo = try c.decodeIfPresent(String.self, forKey: .recordParamsTo)
        dflashFails = try c.decodeIfPresent(Bool.self, forKey: .dflashFails) ?? false
        recordCancelsTo = try c.decodeIfPresent(String.self, forKey: .recordCancelsTo)
        canSeeImages = try c.decodeIfPresent(Bool.self, forKey: .canSeeImages) ?? false
        opensThinking = try c.decodeIfPresent(Bool.self, forKey: .opensThinking) ?? false
        failImages = try c.decodeIfPresent(Bool.self, forKey: .failImages) ?? false
        failDelayMs = try c.decodeIfPresent(Int.self, forKey: .failDelayMs) ?? 0
        failLoadPathContaining = try c.decodeIfPresent(String.self, forKey: .failLoadPathContaining)
        replyStopReasons = try c.decodeIfPresent([String].self, forKey: .replyStopReasons) ?? []
        loadImageMinTokens = try c.decodeIfPresent(Int.self, forKey: .loadImageMinTokens)
        imageTokensEach = try c.decodeIfPresent(Int.self, forKey: .imageTokensEach)
        loadImageTokenPixels = try c.decodeIfPresent(Int.self, forKey: .loadImageTokenPixels)
        loadImageMaxTokens = try c.decodeIfPresent(Int.self, forKey: .loadImageMaxTokens)
        contextFullOverTokens = try c.decodeIfPresent(Int.self, forKey: .contextFullOverTokens) ?? 0
        summaryTokens = try c.decodeIfPresent([String].self, forKey: .summaryTokens)
        summaryFailFrom = try c.decodeIfPresent(Int.self, forKey: .summaryFailFrom)
        reportPromptTokens = try c.decodeIfPresent([Int].self, forKey: .reportPromptTokens) ?? []
        reportTokensPerSecond = try c.decodeIfPresent([Double].self, forKey: .reportTokensPerSecond) ?? []
        numberCalls = try c.decodeIfPresent(Bool.self, forKey: .numberCalls) ?? false
        needsReloadAtCall = try c.decodeIfPresent(Int.self, forKey: .needsReloadAtCall)
        needsReloadOnSummary = try c.decodeIfPresent(Bool.self, forKey: .needsReloadOnSummary) ?? false
        prefillMs = try c.decodeIfPresent(Int.self, forKey: .prefillMs) ?? 0
        failPrefill = try c.decodeIfPresent(Bool.self, forKey: .failPrefill) ?? false
        recordNotesTo = try c.decodeIfPresent(String.self, forKey: .recordNotesTo)
        noteDelayMs = try c.decodeIfPresent(Int.self, forKey: .noteDelayMs) ?? 0
        loadGate = try c.decodeIfPresent(String.self, forKey: .loadGate)
    }

    enum Key: String, CodingKey {
        case tokens, delayMs, crashAfter, ignoreCancel, stopReason, templateFallback, loadDelayMs, helloBuild, helloDelayMs, replies, recordParamsTo, recordCancelsTo, canSeeImages, opensThinking, failImages, failDelayMs, replyStopReasons, contextFullOverTokens, summaryTokens, summaryFailFrom, failLoadPathContaining, reportPromptTokens, reportTokensPerSecond, numberCalls, loadImageMinTokens, imageTokensEach, loadImageTokenPixels, loadImageMaxTokens, needsReloadAtCall, needsReloadOnSummary, prefillMs, failPrefill, dflashFails, recordNotesTo, noteDelayMs, loadGate
    }
}

/// stdin/stdout as an RPC channel. EOF on stdin ends the process.
final class StdioChannel: RPCByteChannel, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    private let queue = DispatchQueue(label: "fake.stdout")

    init() {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        incoming = stream
        FileHandle.standardInput.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
                exit(0)
            }
            continuation.yield(data)
        }
    }

    func send(_ data: Data) async throws {
        queue.sync { try? FileHandle.standardOutput.write(contentsOf: data) }
    }

    func close() async {}
}

final class CancelSet: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []
    func insert(_ id: String) { lock.lock(); ids.insert(id); lock.unlock() }
    func remove(_ id: String) { lock.lock(); ids.remove(id); lock.unlock() }
    func contains(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return ids.contains(id) }
}

final class ModelState: @unchecked Sendable {
    private let lock = NSLock()
    private var path: String?
    private var brokenMessage: String?
    /// Set when a scripted decode failure dropped the load; cleared by the next load.
    var needsReload: String? {
        get { lock.lock(); defer { lock.unlock() }; return brokenMessage }
        set { lock.lock(); brokenMessage = newValue; lock.unlock() }
    }
    var loadedPath: String? {
        get { lock.lock(); defer { lock.unlock() }; return path }
        set { lock.lock(); path = newValue; lock.unlock() }
    }
}

/// Counts generate calls so `replies` can be served in order.
final class GenerateCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; defer { count += 1 }; return count }
}

/// Appends `params` to `path` as one JSON line.
func record(_ params: JSONValue?, to path: String) {
    guard let params, let data = try? JSONEncoder().encode(params) else { return }
    var line = data
    line.append(UInt8(ascii: "\n"))
    if let handle = FileHandle(forWritingAtPath: path) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    } else {
        FileManager.default.createFile(atPath: path, contents: line)
    }
}

let noteLock = NSLock()

/// One line of `recordNotesTo`.
func note(_ method: String, _ params: JSONValue? = nil) {
    guard let path = script.recordNotesTo else { return }
    var line: [String: JSONValue] = ["method": .string(method)]
    if let params { line["params"] = params }
    noteLock.withLock { record(.object(line), to: path) }
}

func encodeJSON(_ value: some Encodable) -> JSONValue {
    guard let data = try? JSONEncoder().encode(value), let json = JSONValue.parse(data) else { return .null }
    return json
}

func decodeJSON<T: Decodable>(_ value: JSONValue?) -> T? {
    guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
    return try? JSONDecoder().decode(T.self, from: data)
}

func sleepMs(_ ms: Int) async {
    if ms > 0 { try? await Task.sleep(for: .milliseconds(ms)) }
}

let script: Script = {
    guard let text = ProcessInfo.processInfo.environment["BISMUTH_FAKE_SCRIPT"], !text.isEmpty,
          let parsed = try? JSONDecoder().decode(Script.self, from: Data(text.utf8)) else { return Script() }
    return parsed
}()

let cancelled = CancelSet()
let generateCalls = GenerateCounter()
let summaryCalls = GenerateCounter()
let model = ModelState()
let connection = JSONRPCConnection(channel: StdioChannel(), requestTimeout: .seconds(10))

await connection.onNotification { method, params in
    if method == EngineMethod.cancel, let path = script.recordCancelsTo { record(params, to: path) }
    if method == EngineMethod.cancel, !script.ignoreCancel, let id = params?["requestID"]?.stringValue { cancelled.insert(id) }
}

await connection.onRequest { method, params in
    switch method {
    case EngineMethod.turnEnded, EngineMethod.forget, EngineMethod.flush, EngineMethod.saving:
        note(method, params)
        await sleepMs(script.noteDelayMs)
        note("\(method) answered")
        return .success(.null)
    case EngineMethod.hello:
        await sleepMs(script.helloDelayMs)
        return .success(encodeJSON(HelloResult(protocolVersion: 1, llamaBuild: script.helloBuild)))
    case EngineMethod.load:
        guard let p: LoadParams = decodeJSON(params) else { return .failure(JSONRPCError(code: -32602, message: "bad params")) }
        note(method, params)
        await sleepMs(script.loadDelayMs)
        while let gate = script.loadGate, !FileManager.default.fileExists(atPath: gate) { await sleepMs(5) }
        if let text = script.failLoadPathContaining, p.path.contains(text) {
            return .failure(JSONRPCError(code: -32000, message: "fake engine: load failed"))
        }
        model.loadedPath = p.path
        model.needsReload = nil
        return .success(encodeJSON(LoadResult(loadMilliseconds: 1, contextLength: p.contextLength,
                                              chatTemplateFallback: script.templateFallback,
                                              canSeeImages: script.canSeeImages,
                                              opensThinking: script.opensThinking,
                                              imageMinTokens: script.loadImageMinTokens,
                                              imageTokenPixels: script.loadImageTokenPixels,
                                              imageMaxTokens: script.loadImageMaxTokens,
                                              mtpActive: p.mtp.map { _ in true },
                                              dflashActive: p.dflash.map { _ in !script.dflashFails },
                                              dflashFailure: p.dflash != nil && script.dflashFails ? "fake" : nil)))
    case EngineMethod.unload:
        note(method)
        model.loadedPath = nil
        return .success(.null)
    case EngineMethod.status:
        return .success(encodeJSON(StatusResult(residentBytes: 1 << 20, loadedModelPath: model.loadedPath)))
    case EngineMethod.generate:
        guard let p: GenerateParams = decodeJSON(params) else { return .failure(JSONRPCError(code: -32602, message: "bad params")) }
        if let path = script.recordParamsTo { record(params, to: path) }
        var sent: [String: JSONValue] = [:]
        if let chat = p.chatID { sent["chatID"] = .string(chat.uuidString) }
        if p.prefillOnly == true { sent["prefillOnly"] = .bool(true) }
        note(method, .object(sent))
        if let message = model.needsReload {
            return .failure(JSONRPCError(code: EngineErrorCode.engineNeedsReload, message: message))
        }
        if p.prefillOnly == true {
            let answer = await prefill(p)
            note("\(method) answered")
            return answer
        }
        if script.failImages, p.messages.contains(where: { !($0.imagePaths ?? []).isEmpty }) {
            if script.failDelayMs > 0 { try? await Task.sleep(for: .milliseconds(script.failDelayMs)) }
            return .failure(JSONRPCError(code: EngineErrorCode.projectorLoadFailed, message: "The projector could not be loaded."))
        }
        let chars = promptChars(p)
        if script.contextFullOverTokens > 0, chars / 4 > script.contextFullOverTokens {
            return .success(encodeJSON(GenerateResult(stopReason: .contextFull, promptTokens: 0, generatedTokens: 0,
                                                      timeToFirstTokenMs: 1, tokensPerSecond: 0, promptTokensPerSecond: 1000)))
        }
        if let from = script.summaryFailFrom, isSummaryRequest(p), summaryCalls.next() >= from {
            return .success(encodeJSON(GenerateResult(stopReason: .contextFull, promptTokens: 0, generatedTokens: 0,
                                                      timeToFirstTokenMs: 1, tokensPerSecond: 0, promptTokensPerSecond: 1000)))
        }
        if script.needsReloadOnSummary, isSummaryRequest(p) {
            _ = await generate(p, call: 0, tokens: script.summaryTokens ?? ["summary"])
            return brokenReload()
        }
        if let summary = script.summaryTokens, isSummaryRequest(p) {
            return .success(encodeJSON(await generate(p, call: 0, tokens: summary)))
        }
        let call = generateCalls.next()
        let result = await generate(p, call: call)
        if call == script.needsReloadAtCall { return brokenReload() }
        return .success(encodeJSON(result))
    default:
        return .failure(JSONRPCError(code: JSONRPCError.methodNotFoundCode, message: "Method not found: \(method)"))
    }
}

/// A request that only reads the prompt: nothing streams, and a cancel ends it early.
func prefill(_ p: GenerateParams) async -> Result<JSONValue, JSONRPCError> {
    defer { cancelled.remove(p.requestID) }
    if script.failPrefill { return .failure(JSONRPCError(code: -32003, message: "fake engine: prefill failed")) }
    var reason = StopReason.maxTokens
    var waited = 0
    while waited < script.prefillMs {
        if cancelled.contains(p.requestID) { reason = .cancelled; break }
        await sleepMs(5)
        waited += 5
    }
    if cancelled.contains(p.requestID) { reason = .cancelled }
    return .success(encodeJSON(GenerateResult(stopReason: reason, promptTokens: promptChars(p) / 4, generatedTokens: 0,
                                              timeToFirstTokenMs: 0, tokensPerSecond: 0, promptTokensPerSecond: 1000)))
}

/// The fake model drops its load, as the real engine does after a fatal decode.
func brokenReload() -> Result<JSONValue, JSONRPCError> {
    let message = "Your Mac ran out of graphics memory. Close other apps that use a lot of it, or lower the context length in model settings, then send again."
    model.loadedPath = nil
    model.needsReload = message
    return .failure(JSONRPCError(code: EngineErrorCode.engineNeedsReload, message: message))
}

/// Message characters, call names and arguments, the tool definitions and the task card: what the real engine counts.
func promptChars(_ p: GenerateParams) -> Int {
    let messages = p.messages.reduce(0) { total, message in
        total + message.content.count + (message.toolCalls ?? []).reduce(0) { sum, call in
            sum + call.name.count + ((try? JSONEncoder().encode(call.arguments).count) ?? 0)
        }
    }
    let tools = p.tools.flatMap { try? JSONEncoder().encode($0).count } ?? 0
    return messages + tools + (p.taskCard?.count ?? 0)
}

/// True for the request that has the model write a compaction summary.
func isSummaryRequest(_ p: GenerateParams) -> Bool {
    p.tools == nil && !p.thinking && p.messages.first.map { $0.role == "system" && $0.content.hasPrefix("You summarise earlier work") } == true
}

func generate(_ p: GenerateParams, call: Int, tokens given: [String]? = nil) async -> GenerateResult {
    defer { cancelled.remove(p.requestID) }
    let start = ContinuousClock.now
    var emitted = 0
    var reason = script.stopReason
    if given == nil, call < script.replyStopReasons.count, let named = StopReason(rawValue: script.replyStopReasons[call]) { reason = named }
    let tokens = given ?? script.replies.flatMap { $0.isEmpty ? nil : $0[min(call, $0.count - 1)] } ?? script.tokens
    for token in tokens {
        if let limit = p.sampling.maxTokens, emitted >= limit { reason = .maxTokens; break }
        if cancelled.contains(p.requestID) { reason = .cancelled; break }
        if let crash = script.crashAfter, emitted >= crash {
            FileHandle.standardError.write(Data("fake engine: crash after \(crash) tokens\n".utf8))
            // Let the writer flush the tokens already queued before the process disappears.
            await sleepMs(100)
            exit(1)
        }
        await sleepMs(script.delayMs)
        if cancelled.contains(p.requestID) { reason = .cancelled; break }
        let text = script.numberCalls && given == nil ? token.replacingOccurrences(of: "{n}", with: "\(call + 1)") : token
        try? await connection.notify(EngineMethod.token, encodeJSON(TokenNote(requestID: p.requestID, text: text)))
        emitted += 1
    }
    if let crash = script.crashAfter, emitted >= crash, reason == script.stopReason {
        FileHandle.standardError.write(Data("fake engine: crash after \(crash) tokens\n".utf8))
        await sleepMs(100)
        exit(1)
    }
    let elapsed = max(0.001, start.duration(to: .now).seconds)
    var promptTokens = promptChars(p) / 4
    var rate = Double(emitted) / elapsed
    if given == nil {
        if !script.reportPromptTokens.isEmpty { promptTokens = script.reportPromptTokens[min(call, script.reportPromptTokens.count - 1)] }
        if !script.reportTokensPerSecond.isEmpty { rate = script.reportTokensPerSecond[min(call, script.reportTokensPerSecond.count - 1)] }
    }
    var imageTokens: [Int]?
    if given == nil, let each = script.imageTokensEach {
        let count = p.messages.reduce(0) { $0 + ($1.imagePaths?.count ?? 0) }
        if count > 0 { imageTokens = Array(repeating: each, count: count) }
    }
    return GenerateResult(stopReason: reason, promptTokens: promptTokens, generatedTokens: emitted,
                          timeToFirstTokenMs: 1, tokensPerSecond: rate, promptTokensPerSecond: 1000, imageTokens: imageTokens)
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

await connection.start()
// Park forever; the stdin EOF handler exits the process.
await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
