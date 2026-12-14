import BismuthCore
import Foundation

struct LMStudioResult {
    var loadMs: Double
    var ttftMs: Double
    var tokensPerSecond: Double
    var promptTokens: Int
    var generatedTokens: Int
}

enum LMStudioError: Error, CustomStringConvertible {
    case missingCLI(String)
    case command(String)
    case http(String)

    var description: String {
        switch self {
        case .missingCLI(let path): return "LM Studio CLI not found at \(path)"
        case .command(let text): return "lms failed: \(text)"
        case .http(let text): return "LM Studio request failed: \(text)"
        }
    }
}

/// Drives LM Studio through its `lms` CLI and local server for the same model file and prompt. It stops only what it
/// started: the server when the bench launched it, the model it loaded under its own identifier.
final class LMStudioReference: @unchecked Sendable {
    static let identifier = "bismuth-bench"
    private let cli = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".lmstudio/bin/lms")
    static let defaultPort = 1234
    private var base = URL(string: "http://localhost:1234")!
    private var startedServer = false
    private var loadedModel = false

    func prepare() throws {
        guard FileManager.default.isExecutableFile(atPath: cli.path) else { throw LMStudioError.missingCLI("~/.lmstudio/bin/lms") }
    }

    func measure(options: BenchOptions, prompts: [String]) async throws -> (load: Double, reps: [LMStudioResult], modelKey: String) {
        try prepare()
        switch try BenchFormat.parseServerStatus(try await lms(["server", "status", "--json"])) {
        case .running(let port):
            // A server the bench did not start: use its port, never restart it.
            base = Self.baseURL(port: port)
        case .stopped:
            _ = try await lms(["server", "start", "--port", String(Self.defaultPort)])
            startedServer = true
            base = Self.baseURL(port: Self.defaultPort)
            try await waitForServer()
        }
        let key = try await modelKey(for: options)
        print("lmstudio model key: \(key)")
        let started = ContinuousClock.now
        _ = try await lms(["load", key, "-c", String(options.ctx), "--gpu", "max", "--identifier", Self.identifier, "-y"])
        loadedModel = true
        let loadMs = started.duration(to: .now).milliseconds
        var reps: [LMStudioResult] = []
        for prompt in prompts {
            reps.append(try await chat(options: options, prompt: prompt, loadMs: loadMs))
        }
        return (loadMs, reps, key)
    }

    /// Always safe to call: it unloads only the model this bench loaded and stops only a server this bench started.
    func cleanup() async {
        if loadedModel {
            _ = try? await lms(["unload", Self.identifier])
            loadedModel = false
        }
        if startedServer {
            _ = try? await lms(["server", "stop"])
            startedServer = false
        }
    }

    private func chat(options: BenchOptions, prompt: String, loadMs: Double) async throws -> LMStudioResult {
        var request = URLRequest(url: base.appendingPathComponent("api/v0/chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 1800
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": Self.identifier,
            "messages": [["role": "user", "content": prompt]],
            "temperature": 0, "seed": BenchRunner.seed, "max_tokens": options.genTokens, "stream": false, "ignore_eos": true,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LMStudioError.http("status \((response as? HTTPURLResponse)?.statusCode ?? -1)") }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stats = object["stats"] as? [String: Any],
              let ttft = (stats["time_to_first_token"] as? NSNumber)?.doubleValue,
              let tps = (stats["tokens_per_second"] as? NSNumber)?.doubleValue else { throw LMStudioError.http("no stats in response") }
        let usage = object["usage"] as? [String: Any]
        let promptTokens = (usage?["prompt_tokens"] as? NSNumber)?.intValue ?? 0
        let generatedTokens = (usage?["completion_tokens"] as? NSNumber)?.intValue ?? 0
        // LM Studio reports time_to_first_token in seconds.
        return LMStudioResult(loadMs: loadMs, ttftMs: ttft * 1000, tokensPerSecond: tps, promptTokens: promptTokens,
                              generatedTokens: generatedTokens)
    }

    /// `lms load` takes a model key, not a file path. Use `--lmstudio-model`, else the one downloaded model whose size
    /// matches the file within 0.1%.
    private func modelKey(for options: BenchOptions) async throws -> String {
        if let key = options.lmstudioModel { return key }
        let text = try await lms(["ls", "--json"])
        let resolved = URL(fileURLWithPath: options.model).resolvingSymlinksInPath().path
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: resolved)[.size] as? NSNumber)?.doubleValue ?? 0
        guard fileSize > 0 else { throw LMStudioError.command("file size unreadable for the model; pass --lmstudio-model <key>") }
        guard let models = BenchFormat.extractJSON(text, opening: "[") as? [[String: Any]] else {
            throw LMStudioError.command("could not read `lms ls --json`; pass --lmstudio-model <key>")
        }
        let matches = models.compactMap { model -> String? in
            guard let key = model["modelKey"] as? String, let size = (model["sizeBytes"] as? NSNumber)?.doubleValue,
                  abs(size - fileSize) / fileSize < 0.001 else { return nil }
            return key
        }
        guard matches.count == 1, let key = matches.first else {
            throw LMStudioError.command("\(matches.count) LM Studio models match the file size; pass --lmstudio-model <key>")
        }
        return key
    }

    private static func baseURL(port: Int) -> URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "localhost"
        components.port = port
        return components.url ?? URL(fileURLWithPath: "/")
    }

    private func serverReachable() async -> Bool {
        var request = URLRequest(url: base.appendingPathComponent("api/v0/models"))
        request.timeoutInterval = 2
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private func waitForServer() async throws {
        for _ in 0..<60 {
            if await serverReachable() { return }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw LMStudioError.http("server did not come up")
    }

    private func lms(_ arguments: [String]) async throws -> String {
        let process = Process()
        process.executableURL = cli
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        // Drain the pipe while the process runs so a chatty command cannot block on a full buffer.
        let output = OutputBox()
        pipe.fileHandleForReading.readabilityHandler = { handle in output.append(handle.availableData) }
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        pipe.fileHandleForReading.readabilityHandler = nil
        output.append(pipe.fileHandleForReading.availableData)
        let text = output.text
        guard status == 0 else { throw LMStudioError.command("lms \(arguments.first ?? "") exited \(status): \(text.suffix(300))") }
        return text
    }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ more: Data) { lock.lock(); data.append(more); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

extension Duration {
    var milliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}
