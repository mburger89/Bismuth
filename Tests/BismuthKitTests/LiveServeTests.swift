import BismuthCore
import Foundation
import Testing
@testable import BismuthKit

/// Real Codex and OpenCode against the app's own server, with the real `bismuth-engine` and Nemotron 4B (or the smallest
/// model that fits). Gated by `BISMUTH_LIVE=1`; takes the GPU, so run it under the shared lock, one test at a time:
/// `swift build -c release --product bismuth-engine && BISMUTH_LIVE=1 swift test --filter LiveServeTests/codexRunsAToolLoop`.
/// `BISMUTH_ENGINE_PATH` overrides the engine, `BISMUTH_LIVE_RUNS` the run count (default 5).
///
/// Isolation: Codex runs with `CODEX_HOME` and OpenCode with `HOME` and every `XDG_*` folder pointing into one temporary
/// root, with the Serve tab's own snippets as their config. The user's real `~/.codex`, `~/.config/opencode` and Bismuth
/// data folder are never read or written. Each run's client is a child process started here; only that PID is ever killed.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"))
struct LiveServeTests {
    static let task = "create a file named hello.txt containing hi, then print it"
    static let context = 32_768

    private static func engineURL(filePath: String = #filePath) -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for flavour in ["release", "debug"] {
            let url = root.appendingPathComponent(".build/\(flavour)/bismuth-engine")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return root.appendingPathComponent(".build/release/bismuth-engine")
    }

    static var runs: Int { Int(ProcessInfo.processInfo.environment["BISMUTH_LIVE_RUNS"] ?? "") ?? 5 }

    /// The app on a temporary data folder with the model picked, loaded and set to 32K context, and serving on a free port.
    @MainActor struct Rig {
        let root: URL
        let app: AppModel
        let model: ModelEntry
        let port: UInt16
        let slug: String

        static func start() async throws -> Rig? {
            let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("bismuth-live-serve-\(UUID().uuidString)", isDirectory: true)
            let data = root.appendingPathComponent("data", isDirectory: true)
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            let home = FileManager.default.homeDirectoryForCurrentUser
            let catalog = ModelCatalog(roots: .standard(home: home), cacheFile: root.appendingPathComponent("catalog.json"))
            let app = AppModel(
                engine: EngineClient(executable: LiveServeTests.engineURL()), catalog: catalog,
                chats: ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true)),
                settings: SettingsStore(file: root.appendingPathComponent("settings.json")), budget: makeMemoryBudget(),
                permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root),
                tools: ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool(), ShellTool()]),
                dataDirectory: data, toolHome: root, secrets: MemorySecretStore(),
                serveStore: ServeStore(file: root.appendingPathComponent("serve.json")), serveSecrets: MemorySecretStore())
            // Any failure from here on stops the app (engine, listener) and removes the temporary root before it propagates.
            do { return try await Self.prepare(app: app, root: root) } catch {
                await app.shutdown()
                try? FileManager.default.removeItem(at: root)
                throw error
            }
        }

        private static func prepare(app: AppModel, root: URL) async throws -> Rig? {
            await app.start()
            await app.refreshModels()
            // `BISMUTH_LIVE_MODEL` picks another model by a lowercase part of its id or name (default: Nemotron 4B).
            let wanted = (ProcessInfo.processInfo.environment["BISMUTH_LIVE_MODEL"] ?? "nemotron-3-nano-4b").lowercased()
            guard let model = app.models.first(where: { $0.id.lowercased().contains(wanted) || $0.displayName.lowercased().contains(wanted) }),
                  !model.isOffline else {
                await app.shutdown()
                try? FileManager.default.removeItem(at: root)
                print("LIVE_SERVE skipped: \(wanted) not found or offline")
                return nil
            }
            var settings = app.modelSettings(for: model)
            settings.contextLength = LiveServeTests.context
            app.updateSettings(settings, for: model)
            // A model that does not fit at this context is not loaded; the server would refuse it anyway.
            let row = app.row(for: model)
            print("LIVE_SERVE model \(model.displayName) fit badge at \(LiveServeTests.context) context: \(String(describing: row.badge)) \(row.disabledReason ?? "")")
            guard row.badge == .fits else {
                await app.shutdown()
                try? FileManager.default.removeItem(at: root)
                return nil
            }
            await app.select(model: model)
            let port = try await app.startServing(port: 0, requiredKey: nil)
            guard let slug = app.serveSlugs()[model.id] else { throw CocoaError(.fileReadUnknown) }
            return Rig(root: root, app: app, model: model, port: port, slug: slug)
        }

        func stop() async {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// Runs `body` with a started rig and always stops it afterwards, on a throw as well. Skips when the model is missing.
    static func withRig(_ body: (Rig) async throws -> Void) async throws {
        guard let rig = try await Rig.start() else { return }
        do { try await body(rig) } catch {
            await rig.stop()
            throw error
        }
        await rig.stop()
    }

    struct Outcome { var seconds: Double; var exitStatus: Int32?; var timedOut: Bool; var tail: String }

    /// Runs `executable` as a child with `environment`, in `directory`, for at most `limit` seconds. Only this PID is killed.
    nonisolated static func launch(_ executable: String, _ arguments: [String], environment: [String: String], directory: URL,
                                   limit: Double, log: URL) async -> Outcome {
        FileManager.default.createFile(atPath: log.path, contents: nil)
        guard let sink = try? FileHandle(forWritingTo: log) else { return Outcome(seconds: 0, exitStatus: nil, timedOut: false, tail: "no log") }
        // The client runs in its own session (perl's setsid, then exec), so its pid is also its process group id and the whole
        // group, children included, can be killed. Only that group is ever signalled.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-MPOSIX", "-e", "POSIX::setsid(); exec @ARGV or die $!", "--", executable] + arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = sink
        process.standardError = sink
        let start = ContinuousClock.now
        do { try process.run() } catch { return Outcome(seconds: 0, exitStatus: nil, timedOut: false, tail: "\(error)") }
        let pid = process.processIdentifier
        var timedOut = false
        while process.isRunning {
            if start.duration(to: .now) > .seconds(limit) {
                timedOut = true
                kill(-pid, SIGTERM)
                try? await Task.sleep(for: .seconds(3))
                if process.isRunning { kill(-pid, SIGKILL) }
                break
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        process.waitUntilExit()
        // Anything the client left behind in its group goes too.
        kill(-pid, SIGKILL)
        try? sink.close()
        let d = start.duration(to: .now).components
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return Outcome(seconds: Double(d.seconds) + Double(d.attoseconds) / 1e18, exitStatus: process.terminationStatus, timedOut: timedOut,
                       tail: String(text.suffix(600)).replacingOccurrences(of: "\n", with: " | "))
    }

    /// Done entries and what each request did, from the activity log. No request or reply text is ever in it.
    private func summary(_ rig: Rig, since: Int) -> (done: Int, line: String, skipped: [[String]]) {
        let entries = Array((rig.app.serveHost?.activity.entries ?? []).prefix(max(0, (rig.app.serveHost?.activity.requests ?? 0) - since)))
        let line = entries.reversed().map { "\($0.outcome) prompt=\($0.promptTokens ?? -1) out=\($0.outputTokens ?? -1) \($0.durationMs)ms skipped=\($0.skipped)" }
            .joined(separator: "; ")
        return (entries.filter { $0.outcome == .done }.count, line, entries.reversed().map(\.skipped))
    }

    private func isolatedEnvironment(_ extra: [String: String]) -> [String: String] {
        // Only what a CLI needs to run; nothing of the user's config or keys is passed on.
        var env: [String: String] = ["PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "dumb", "NO_COLOR": "1"]
        for (key, value) in extra { env[key] = value }
        return env
    }

    private func report(_ name: String, attempt: Int, ok: Bool, outcome: Outcome, summary: (done: Int, line: String, skipped: [[String]]), file: String) {
        print("LIVE_SERVE \(name) attempt \(attempt) \(ok ? "ok" : "FAILED") \(String(format: "%.1f", outcome.seconds)) s exit=\(outcome.exitStatus.map(String.init) ?? "-") timedOut=\(outcome.timedOut) done=\(summary.done) file=\(file.debugDescription)")
        print("LIVE_SERVE   requests: \(summary.line)")
        print("LIVE_SERVE   skipped per request: \(summary.skipped)")
        if !ok { print("LIVE_SERVE   client output tail: \(outcome.tail)") }
    }

    /// `codex exec` in an empty temporary folder with `CODEX_HOME` set to a temporary folder holding the Serve tab's snippet.
    /// Passes when hello.txt holds `hi` and the activity log has two or more `done` entries. Prints `LIVE_SERVE codex successes=n/N`.
    @Test func codexRunsAToolLoop() async throws {
        try await Self.withRig { rig in
            var successes = 0
            let runs = Self.runs
            for attempt in 1...runs {
                let home = rig.root.appendingPathComponent("codex-home-\(attempt)", isDirectory: true)
                let work = rig.root.appendingPathComponent("codex-work-\(attempt)", isDirectory: true)
                let userHome = rig.root.appendingPathComponent("home-\(attempt)", isDirectory: true)
                for dir in [home, work, userHome] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
                let snippet = ServeSnippets.codex(port: Int(rig.port), model: rig.slug, contextLength: Self.context, requireKey: false)
                try snippet.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
                let before = rig.app.serveHost?.activity.requests ?? 0
                let outcome = await Self.launch(
                    "/opt/homebrew/bin/codex",
                    ["exec", "--sandbox", "workspace-write", "--skip-git-repo-check", Self.task],
                    environment: isolatedEnvironment(["CODEX_HOME": home.path, "HOME": userHome.path]),
                    directory: work, limit: 600, log: rig.root.appendingPathComponent("codex-\(attempt).log"))
                let text = (try? String(contentsOf: work.appendingPathComponent("hello.txt"), encoding: .utf8)) ?? ""
                let result = summary(rig, since: before)
                let ok = text.contains("hi") && result.done >= 2
                if ok { successes += 1 }
                report("codex", attempt: attempt, ok: ok, outcome: outcome, summary: result, file: text)
            }
            print("LIVE_SERVE codex successes=\(successes)/\(runs)")
            #expect(successes >= 1, "Codex never finished the task")
        }
    }

    /// The same task through `opencode run`, with `HOME` and every `XDG_*` folder temporary and `opencode.json` from the
    /// Serve tab's snippet in the working folder. Prints `LIVE_SERVE opencode successes=n/N`.
    @Test func openCodeRunsAToolLoop() async throws {
        try await Self.withRig { rig in
            var successes = 0
            let runs = Self.runs
            for attempt in 1...runs {
                let home = rig.root.appendingPathComponent("oc-home-\(attempt)", isDirectory: true)
                let work = rig.root.appendingPathComponent("oc-work-\(attempt)", isDirectory: true)
                var xdg: [String: String] = ["HOME": home.path]
                for (name, sub) in [("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"), ("XDG_STATE_HOME", "state"), ("XDG_CACHE_HOME", "cache")] {
                    let dir = home.appendingPathComponent(sub, isDirectory: true)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    xdg[name] = dir.path
                }
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let snippet = ServeSnippets.openCode(port: Int(rig.port), models: [(rig.slug, Self.context)], requireKey: false)
                try snippet.write(to: work.appendingPathComponent("opencode.json"), atomically: true, encoding: .utf8)
                let before = rig.app.serveHost?.activity.requests ?? 0
                let outcome = await Self.launch("/opt/homebrew/bin/opencode", ["run", Self.task], environment: isolatedEnvironment(xdg),
                                                directory: work, limit: 600, log: rig.root.appendingPathComponent("opencode-\(attempt).log"))
                let text = (try? String(contentsOf: work.appendingPathComponent("hello.txt"), encoding: .utf8)) ?? ""
                let result = summary(rig, since: before)
                let ok = text.contains("hi") && result.done >= 2
                if ok { successes += 1 }
                report("opencode", attempt: attempt, ok: ok, outcome: outcome, summary: result, file: text)
            }
            print("LIVE_SERVE opencode successes=\(successes)/\(runs)")
            #expect(successes >= 1, "OpenCode never finished the task")
        }
    }

    /// Time to first token of the same message: a streaming Chat Completions request to the server against a Bismuth chat,
    /// interleaved over `BISMUTH_LIVE_RUNS` pairs, each in a fresh chat. Prints `LIVE_SERVE ttft api=<ms> chat=<ms>`.
    @Test func timeToFirstTokenApiAgainstChat() async throws {
        try await Self.withRig { rig in
            let prompt = "Explain in two sentences why the sky is blue. " + String(repeating: "Think carefully about wavelengths. ", count: 40)
            var api: [Double] = [], chat: [Double] = []
            // One warm-up of each, unrecorded.
            for round in 0...Self.runs {
                for useAPI in (round % 2 == 0 ? [true, false] : [false, true]) {
                    let ms: Double?
                    if useAPI {
                        ms = await Self.apiFirstToken(port: rig.port, model: rig.slug, prompt: prompt + " (\(round))")
                    } else {
                        rig.app.newChat()
                        guard let session = rig.app.current else { continue }
                        let start = ContinuousClock.now
                        session.send(prompt + " (\(round))")
                        var first: Double?
                        let deadline = start + .seconds(300)
                        while ContinuousClock.now < deadline, first == nil {
                            if session.log.blocks.contains(where: { if case .assistantText(_, let t, _) = $0 { return !t.isEmpty } else { return false } }) {
                                let d = start.duration(to: .now).components
                                first = Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15
                            }
                            try? await Task.sleep(for: .milliseconds(5))
                        }
                        if session.isGenerating { await session.stopAndWait() }
                        ms = first
                    }
                    if round > 0, let ms { if useAPI { api.append(ms) } else { chat.append(ms) } }
                }
            }
            func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
            print("LIVE_SERVE ttft api=\(api.map { String(format: "%.0f", $0) }) chat=\(chat.map { String(format: "%.0f", $0) })")
            if !api.isEmpty, !chat.isEmpty { print(String(format: "LIVE_SERVE ttft median api=%.0f ms chat=%.0f ms", median(api), median(chat))) }
            #expect(!api.isEmpty && !chat.isEmpty)
        }
    }

    /// Milliseconds from sending the request to the first non-empty `content` or `reasoning_content` delta.
    nonisolated static func apiFirstToken(port: UInt16, model: String, prompt: String) async -> Double? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300
        let body: [String: Any] = ["model": model, "stream": true, "messages": [["role": "user", "content": prompt]], "max_tokens": 32]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let start = ContinuousClock.now
        guard let (bytes, _) = try? await URLSession.shared.bytes(for: request) else { return nil }
        do {
            for try await line in bytes.lines where line.hasPrefix("data: {") {
                let isToken = (line.contains("\"content\":\"") && !line.contains("\"content\":\"\"")) || line.contains("\"reasoning_content\":\"")
                if isToken {
                    let d = start.duration(to: .now).components
                    return Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15
                }
            }
        } catch {}
        return nil
    }
}
