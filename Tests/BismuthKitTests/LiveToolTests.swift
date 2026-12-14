@testable import BismuthBrowse
import BismuthCore
@testable import BismuthKit
import Foundation
import Network
import Testing

/// A tiny HTTP server on 127.0.0.1 that serves fixed pages from memory (a DuckDuckGo-style results page and an article
/// with a secret word). The live tool tests never reach the internet.
private final class FixtureServer: @unchecked Sendable {
    static let secret = "quartzfeather"
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LiveToolTests.FixtureServer")
    private(set) var port: UInt16 = 0

    private static let pages: [String: String] = [
        "/search": """
        <!doctype html><html><head><title>bismuth at DuckDuckGo</title></head><body>
        <div id="links" class="results">
        <div class="result results_links results_links_deep web-result"><div class="links_main links_deep result__body">
         <h2 class="result__title"><a rel="nofollow" class="result__a" href="/article">The Bismuth Test Article</a></h2>
         <a class="result__snippet" href="/article">A local article about the Bismuth test, with a secret word inside.</a>
        </div></div>
        <div class="result results_links results_links_deep web-result"><div class="links_main links_deep result__body">
         <h2 class="result__title"><a rel="nofollow" class="result__a" href="/other">An Unrelated Page</a></h2>
         <a class="result__snippet" href="/other">Nothing to see here.</a>
        </div></div>
        </div></body></html>
        """,
        "/article": """
        <!doctype html><html><head><title>The Bismuth Test Article</title></head><body>
        <article><h1>The Bismuth Test Article</h1>
        <p>This article exists so that the Bismuth test suite has something to read. Bismuth is a brittle, pink-tinged metal
        that grows stair-stepped crystals when it cools slowly, and it is far less toxic than lead.</p>
        <p>The secret word of this article is \(secret). Anyone who reads this far can repeat it.</p>
        <p>The article ends here, with a note that crystals of the metal are often grown at home in a small pot.</p>
        </article></body></html>
        """,
        "/other": "<!doctype html><html><head><title>Other</title></head><body><p>An unrelated page about gardening.</p></body></html>",
    ]

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        port = try await withCheckedThrowingContinuation { continuation in
            let once = NSLock()
            nonisolated(unsafe) var fired = false
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready, .failed:
                    once.lock(); defer { once.unlock() }
                    if fired { return }
                    fired = true
                    if case .failed(let error) = state { continuation.resume(throwing: error) } else {
                        continuation.resume(returning: listener.port?.rawValue ?? 0)
                    }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
            guard let data, let request = String(data: data, encoding: .utf8) else { connection.cancel(); return }
            let target = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let path = URLComponents(string: "http://x" + target)?.path ?? "/"
            let head: String, body: Data
            if let page = Self.pages[path] {
                body = Data(page.utf8)
                head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            } else {
                body = Data()
                head = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            var payload = Data(head.utf8)
            payload.append(body)
            connection.send(content: payload, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

/// One tool call as the model made it, and what it got back.
private struct Step { var name: String; var arguments: String; var status: String; var result: String }

/// Drives the real `bismuth-engine` with a real model through the app's own turn loop (`AppModel` and `ChatSession`),
/// with the web tools pointed at a local fixture server. Gated by `BISMUTH_LIVE=1`; run one test at a time:
/// `swift build -c release -Xswiftc -enable-testing --product bismuth-engine &&
///  BISMUTH_LIVE=1 swift test -c release -Xswiftc -enable-testing --filter LiveToolTests`.
/// `BISMUTH_ENGINE_PATH` overrides the engine (default `.build/release/bismuth-engine`, else debug). `BISMUTH_LIVE_SKIP`
/// is a comma list of `nemotron`, `qwen36`, `coder` to leave out.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"))
struct LiveToolTests {
    static let question = "Search the web for the Bismuth test article and tell me its secret word."

    nonisolated private static func skipped(_ key: String) -> Bool {
        (ProcessInfo.processInfo.environment["BISMUTH_LIVE_SKIP"] ?? "").split(separator: ",").contains { $0 == key }
    }

    private static func engineURL(filePath: String = #filePath) -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for flavour in ["release", "debug"] {
            let url = root.appendingPathComponent(".build/\(flavour)/bismuth-engine")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return root.appendingPathComponent(".build/release/bismuth-engine")
    }

    @MainActor private struct Rig {
        let root: URL
        let app: AppModel
        let browse: BrowseSession
        let dataStoreID: UUID
        let server: FixtureServer?
        let model: ModelEntry

        func finish() async {
            await app.shutdown()
            browse.release()
            try? await HiddenBrowser.clearData(dataStoreID: dataStoreID)
            server?.stop()
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// An app on the real engine and the real model catalog, with a temp data directory and a temp home.
    /// `modelMatch` picks the catalog entry whose id or name contains it.
    private func makeRig(modelMatch: String, withServer: Bool) async throws -> Rig {
        let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let server = withServer ? try await FixtureServer() : nil
        let dataStoreID = UUID()
        let browse = BrowseSession(dataStoreID: dataStoreID)
        let results: @Sendable (SearchEngine, String) -> URL = { [port = server?.port ?? 0] _, _ in
            URL(string: "http://127.0.0.1:\(port)/search")!
        }
        let tools = ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool(), ShellTool()]
            + BrowseTools.all(session: browse, engine: { .duckDuckGo }, resultsURL: results))
        let home = FileManager.default.homeDirectoryForCurrentUser
        let catalog = ModelCatalog(roots: .standard(home: home), cacheFile: root.appendingPathComponent("catalog.json"))
        let app = AppModel(
            engine: EngineClient(executable: Self.engineURL()), catalog: catalog,
            chats: ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true)),
            settings: SettingsStore(file: root.appendingPathComponent("settings.json")),
            budget: makeMemoryBudget(),
            permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root),
            tools: tools, dataDirectory: root.appendingPathComponent("data", isDirectory: true), toolHome: root)
        await app.refreshModels()
        guard let model = app.models.first(where: { $0.id.lowercased().contains(modelMatch) || $0.displayName.lowercased().contains(modelMatch) }),
              !model.isOffline else {
            await app.shutdown()
            throw Skip("model \(modelMatch) not found or offline")
        }
        return Rig(root: root, app: app, browse: browse, dataStoreID: dataStoreID, server: server, model: model)
    }

    private struct Skip: Error, CustomStringConvertible { var description: String; init(_ d: String) { description = d } }

    /// Sends `text` in a new chat and waits for the reply (and its tool turns) to end. Returns the steps, the final answer
    /// and the seconds taken.
    private func ask(_ rig: Rig, _ text: String, timeout: Duration = .seconds(900)) async throws -> (steps: [Step], answer: String, seconds: Double) {
        rig.app.newChat()
        let session = try #require(rig.app.current)
        session.permissionLevel = .trusted
        let started = ContinuousClock.now
        session.send(text)
        _ = await waitUntil(timeout: timeout) { !session.isGenerating }
        if session.isGenerating { await session.stopAndWait() }
        let elapsed = ContinuousClock.now - started
        var steps: [Step] = []
        var answer = ""
        for block in session.log.blocks {
            switch block {
            case .tool(_, let record):
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let args = (try? encoder.encode(record.call.arguments)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                steps.append(Step(name: record.call.name, arguments: args, status: "\(record.status)", result: record.result ?? ""))
            case .assistantText(_, let t, _): answer = t
            case .notice(_, _, let t): steps.append(Step(name: "(notice)", arguments: t, status: "", result: ""))
            default: break
            }
        }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return (steps, answer, seconds)
    }

    private func report(_ label: String, attempt: Int, steps: [Step], answer: String, seconds: Double) {
        print("LIVE_TOOLS \(label) attempt \(attempt) took \(String(format: "%.1f", seconds)) s")
        for step in steps {
            print("LIVE_TOOLS   call \(step.name) \(step.arguments) -> \(step.status) \(step.result.prefix(160).replacingOccurrences(of: "\n", with: " | "))")
        }
        print("LIVE_TOOLS   answer: \(answer.prefix(400).replacingOccurrences(of: "\n", with: " | "))")
    }

    /// The model must search, then follow or open a page, and its reply must contain the secret word.
    private func secretWordTest(label: String, modelMatch: String) async throws {
        let rig = try await makeRig(modelMatch: modelMatch, withServer: true)
        var passedOn: Int?
        do {
            await rig.app.select(model: rig.model)
            #expect(rig.app.loadedModelID == rig.model.id, "the model should be loaded")
            for attempt in 1...2 where passedOn == nil {
                let (steps, answer, seconds) = try await ask(rig, Self.question)
                report(label, attempt: attempt, steps: steps, answer: answer, seconds: seconds)
                let names = steps.map(\.name)
                if let search = names.firstIndex(of: "web_search"),
                   names[search...].contains(where: { $0 == "web_follow" || $0 == "web_open" }),
                   answer.lowercased().contains(FixtureServer.secret) { passedOn = attempt }
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
        print("LIVE_TOOLS \(label) passedOnAttempt=\(passedOn.map(String.init) ?? "none")")
        #expect(passedOn != nil, "\(label) did not search, open a page and report the secret word in 2 attempts")
    }

    @Test(.enabled(if: !LiveToolTests.skipped("nemotron")))
    func nemotronFindsTheSecretWord() async throws {
        try await secretWordTest(label: "nemotron-4b", modelMatch: "nemotron-3-nano-4b")
    }

    @Test(.enabled(if: !LiveToolTests.skipped("qwen36")))
    func qwen36FindsTheSecretWord() async throws {
        try await secretWordTest(label: "qwen3.6-35b", modelMatch: "qwen3.6-35b")
    }

    @Test(.enabled(if: !LiveToolTests.skipped("coder")))
    func qwenCoderReadsAFile() async throws {
        let rig = try await makeRig(modelMatch: "qwen2.5-coder", withServer: false)
        let file = rig.root.appendingPathComponent("a.txt")
        var passedOn: Int?
        do {
            try "hello from a.txt\n".write(to: file, atomically: true, encoding: .utf8)
            await rig.app.select(model: rig.model)
            #expect(rig.app.loadedModelID == rig.model.id, "the model should be loaded")
            for attempt in 1...2 where passedOn == nil {
                let (steps, answer, seconds) = try await ask(rig, "Read \(file.path).")
                report("qwen2.5-coder", attempt: attempt, steps: steps, answer: answer, seconds: seconds)
                let reads = steps.filter { $0.name == "read_file" }
                if reads.count == 1, reads[0].arguments.contains(file.path) { passedOn = attempt }
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
        print("LIVE_TOOLS qwen2.5-coder passedOnAttempt=\(passedOn.map(String.init) ?? "none")")
        #expect(passedOn != nil, "expected exactly one read_file call with the right path within 2 attempts")
    }
}
