import BismuthCore
import Foundation
import Testing
@testable import BismuthKit

/// The real `bismuth-engine-mlx` and a real MLX model (Qwen3.5 4B 4-bit) through the app: the tool loop and the local
/// server. Gated by `BISMUTH_LIVE=1`; needs `BISMUTH_LIVE_MLX_MODEL` (the model folder). Takes the GPU, so run it under
/// the shared lock, one test at a time:
/// `swift build -c release --product bismuth-engine --product bismuth-engine-mlx &&
///  BISMUTH_LIVE=1 BISMUTH_LIVE_MLX_MODEL=<folder> swift test --no-parallel --filter LiveMLXAppTests`.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"))
struct LiveMLXAppTests {
    static var modelPath: String { ProcessInfo.processInfo.environment["BISMUTH_LIVE_MLX_MODEL"] ?? "" }

    private static func buildProduct(_ name: String, envKey: String, filePath: String) -> URL {
        if let path = ProcessInfo.processInfo.environment[envKey], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for flavour in ["release", "debug"] {
            let url = root.appendingPathComponent(".build/\(flavour)/\(name)")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return root.appendingPathComponent(".build/release/\(name)")
    }

    private static func ggufEngineURL(filePath: String = #filePath) -> URL {
        buildProduct("bismuth-engine", envKey: "BISMUTH_ENGINE_PATH", filePath: filePath)
    }

    private static func mlxEngineURL(filePath: String = #filePath) -> URL {
        buildProduct("bismuth-engine-mlx", envKey: "BISMUTH_MLX_ENGINE_PATH", filePath: filePath)
    }

    private struct Skip: Error, CustomStringConvertible { var description: String; init(_ d: String) { description = d } }

    @MainActor private struct Rig {
        let root: URL
        let app: AppModel
        let model: ModelEntry

        func finish() async {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// An app on a temp data root whose catalog also scans the parent folder of the MLX model (read-only).
    private func makeRig() async throws -> Rig {
        guard !Self.modelPath.isEmpty else { throw Skip("set BISMUTH_LIVE_MLX_MODEL") }
        let modelURL = URL(fileURLWithPath: Self.modelPath).resolvingSymlinksInPath()
        let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-live-mlx-\(UUID().uuidString)", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let roots = ModelRoots(extraFolders: [modelURL.deletingLastPathComponent()])
        let catalog = ModelCatalog(roots: roots, cacheFile: root.appendingPathComponent("catalog.json"))
        let app = AppModel(
            engine: EngineClient(executable: Self.ggufEngineURL()), catalog: catalog,
            chats: ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true)),
            settings: SettingsStore(file: root.appendingPathComponent("settings.json")), budget: makeMemoryBudget(),
            permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root),
            tools: ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool()]),
            dataDirectory: data, toolHome: root, secrets: MemorySecretStore(),
            serveStore: ServeStore(file: root.appendingPathComponent("serve.json")), serveSecrets: MemorySecretStore(),
            mlxEngine: Self.mlxEngineURL())
        await app.refreshModels()
        guard let model = app.models.first(where: { $0.fileURL.resolvingSymlinksInPath().path == modelURL.path }), !model.isOffline else {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw Skip("MLX model \(modelURL.path) not found in the catalog or offline")
        }
        return Rig(root: root, app: app, model: model)
    }

    @Test func mlxRunsAToolThroughTheToolLoop() async throws {
        let rig = try await makeRig()
        var passedOn: Int?
        do {
            // A trusted session, as LiveToolTests does. Relative paths resolve in the chat's own work folder, so the
            // secret file is written there once the chat exists.
            var settings = rig.app.modelSettings(for: rig.model)
            settings.contextLength = 16_384
            settings.thinking = false
            rig.app.updateSettings(settings, for: rig.model)
            await rig.app.select(model: rig.model)
            #expect(rig.app.loadedModelID == rig.model.id, "the model should be loaded")
            for attempt in 1...3 where passedOn == nil {
                rig.app.newChat()
                let session = try #require(rig.app.current)
                session.permissionLevel = .trusted
                let work = BismuthPaths.workDirectory(chatID: session.id, environment: ["BISMUTH_DATA_DIR": rig.app.dataDirectory.path])
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                try "The secret word is MARMALADE.".write(to: work.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
                let started = ContinuousClock.now
                session.send("Read secret.txt and tell me the secret word.")
                _ = await waitUntil(timeout: .seconds(600)) { !session.isGenerating }
                if session.isGenerating { await session.stopAndWait() }
                let elapsed = ContinuousClock.now - started
                var ranRead = false
                var answer = ""
                for block in session.log.blocks {
                    switch block {
                    case .tool(_, let record):
                        print("LIVE_MLX_APP   call \(record.call.name) -> \(record.status) \((record.result ?? "").prefix(120))")
                        if record.call.name == "read_file", record.result != nil { ranRead = true }
                    case .assistantText(_, let text, _): answer = text
                    default: break
                    }
                }
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                print("LIVE_MLX_APP attempt \(attempt) took \(String(format: "%.1f", seconds)) s; answer: \(answer.prefix(300).replacingOccurrences(of: "\n", with: " | "))")
                if ranRead, answer.lowercased().contains("marmalade") { passedOn = attempt }
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
        print("LIVE_MLX_APP passedOnAttempt=\(passedOn.map(String.init) ?? "none")")
        #expect(passedOn != nil, "no read_file call plus MARMALADE in the answer within 3 attempts")
    }

    @Test func mlxServesAChatCompletion() async throws {
        let rig = try await makeRig()
        do {
            var settings = rig.app.modelSettings(for: rig.model)
            settings.contextLength = 16_384
            rig.app.updateSettings(settings, for: rig.model)
            await rig.app.select(model: rig.model)
            let port = try await rig.app.startServing(port: 0, requiredKey: nil)
            let slug = try #require(rig.app.serveSlugs()[rig.model.id])
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 600
            let body: [String: Any] = ["model": slug, "messages": [["role": "user", "content": "Say hi."]], "max_tokens": 64, "reasoning_effort": "none"]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            print("LIVE_MLX_APP serve status \(String(describing: status)) body \(String(decoding: data.prefix(400), as: UTF8.self))")
            #expect(status == 200)
            let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let choices = try #require(json["choices"] as? [[String: Any]])
            let message = try #require(choices.first?["message"] as? [String: Any])
            let content = try #require(message["content"] as? String)
            #expect(!content.isEmpty)
            await rig.app.stopServing()
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
    }
}
