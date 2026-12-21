@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// A chat where the model reads files one after another with nothing written between its calls, through the app's own session
/// (`AppModel` and `ChatSession`, the composer, the real tool turn) and a real engine helper. Prints, per request, the prompt tokens,
/// the cached tokens and the time to first token, and how the steps went to the model (assistant messages with calls).
/// Gated by `BISMUTH_LIVE=1` and `BISMUTH_LIVE_STEPS_ENGINE` = `gguf` or `mlx`:
///   gguf: `BISMUTH_LIVE_STEPS_MODEL` (the model file)       mlx: `BISMUTH_LIVE_MLX_MODEL` (the model folder)
/// `BISMUTH_ENGINE_PATH` / `BISMUTH_MLX_ENGINE_PATH` name the helpers; `BISMUTH_LIVE_STEPS_RUNS` sets the chats (default 5); `BISMUTH_LIVE_STEPS_LABEL`
/// is printed with every line. Takes the GPU: run under the shared lock. Files are made in a temp folder and removed afterwards;
/// every wait has a limit.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1" && ["gguf", "mlx"].contains(ProcessInfo.processInfo.environment["BISMUTH_LIVE_STEPS_ENGINE"] ?? ""))) struct LiveToolStepsTests {
    nonisolated static var environment: [String: String] { ProcessInfo.processInfo.environment }
    nonisolated static var engineKind: String { environment["BISMUTH_LIVE_STEPS_ENGINE"] ?? "" }
    nonisolated static var modelPath: String {
        engineKind == "mlx" ? environment["BISMUTH_LIVE_MLX_MODEL"] ?? "" : environment["BISMUTH_LIVE_STEPS_MODEL"] ?? ""
    }
    nonisolated static var runs: Int { Int(environment["BISMUTH_LIVE_STEPS_RUNS"] ?? "") ?? 5 }
    nonisolated static var label: String { environment["BISMUTH_LIVE_STEPS_LABEL"] ?? "" }

    private struct Skip: Error, CustomStringConvertible { var description: String; init(_ d: String) { description = d } }

    /// The files of one chat: each ends with the name of the next one, so the model can only read them one after another.
    static func files(seed: Int) -> [(name: String, number: Int, text: String)] {
        let numbers = [137 + seed * 11, 254 + seed * 7, 308 + seed * 13]
        let names = ["alpha.txt", "beta.txt", "gamma.txt"]
        return names.enumerated().map { i, name in
            var lines = ["Report \(name)"]
            for n in 1...90 { lines.append("Entry \(n): the \(["harbour", "lantern", "orchard", "foundry"][n % 4]) log was checked and nothing changed on day \(n + i).") }
            lines.append("The code number of this file is \(numbers[i]).")
            lines.append(i + 1 < names.count ? "The next file to read is \(names[i + 1])." : "This is the last file: END.")
            return (name, numbers[i], lines.joined(separator: "\n"))
        }
    }

    @Test func threeReadsOneAfterAnother() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        guard FileManager.default.fileExists(atPath: Self.modelPath) else { throw Skip("no model at \(Self.modelPath)") }
        let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-live-steps-\(UUID().uuidString)", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let modelURL = URL(fileURLWithPath: Self.modelPath).resolvingSymlinksInPath()
        var folder = modelURL.deletingLastPathComponent()
        if Self.engineKind == "gguf" {
            folder = root.appendingPathComponent("models", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(URL(fileURLWithPath: Self.modelPath).lastPathComponent), withDestinationURL: modelURL)
        }
        let catalog = ModelCatalog(roots: ModelRoots(extraFolders: [folder]), cacheFile: root.appendingPathComponent("catalog.json"))
        let engine = EngineClient(executable: URL(fileURLWithPath: Self.environment["BISMUTH_ENGINE_PATH"] ?? ""), environment: ["BISMUTH_ENGINE_DEBUG": "1"])
        let app = AppModel(
            engine: engine, catalog: catalog,
            chats: ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true)),
            settings: SettingsStore(file: root.appendingPathComponent("settings.json")), budget: makeMemoryBudget(),
            permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root),
            tools: ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool()]),
            dataDirectory: data, toolHome: root, secrets: MemorySecretStore(),
            serveStore: ServeStore(file: root.appendingPathComponent("serve.json")), serveSecrets: MemorySecretStore(),
            mlxEngine: URL(fileURLWithPath: Self.environment["BISMUTH_MLX_ENGINE_PATH"] ?? "/nonexistent"))
        await app.refreshModels()
        let wanted = Self.engineKind == "gguf" ? folder.path : modelURL.path
        guard let model = app.models.first(where: { !$0.isOffline && ($0.fileURL.path.hasPrefix(wanted) || $0.fileURL.resolvingSymlinksInPath().path == modelURL.path) }) else {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw Skip("the model is not in the catalog")
        }
        var settings = app.modelSettings(for: model)
        settings.contextLength = 16_384
        settings.thinking = false
        app.updateByHand(settings, for: model)
        await app.select(model: model)
        guard app.loadedModelID == model.id else {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw Skip("the model did not load")
        }
        var right = 0, split = 0
        for run in 1...Self.runs {
            app.newChat()
            guard let session = app.current else { break }
            session.permissionLevel = .trusted
            let work = BismuthPaths.workDirectory(chatID: session.id, environment: ["BISMUTH_DATA_DIR": app.dataDirectory.path])
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let files = Self.files(seed: run)
            for file in files { try file.text.write(to: work.appendingPathComponent(file.name), atomically: true, encoding: .utf8) }
            var results: [GenerateResult] = []
            session.afterGenerate = { if let r = $0 { results.append(r) } }
            let composer = session.ui.composer
            composer.host = session
            let text = "Start with alpha.txt in the work folder. Every file says which file to read next, until one says END. Read them one at a time: call read_file for one file, wait for the result, then call for the next. Write no text between the calls. When you reach END, tell me the sum of the code numbers of all the files."
            composer.replaceDraft(text, caret: text.count)
            let began = ContinuousClock.now
            composer.send()
            _ = await waitUntil(timeout: .seconds(30)) { session.isGenerating }
            let deadline = ContinuousClock.now + .seconds(420)
            while session.isGenerating, ContinuousClock.now < deadline {
                if let id = session.approvals.keys.first { session.approve(id, always: false) }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let hung = session.isGenerating
            if hung { await session.stopAndWait() }
            let seconds = Double((ContinuousClock.now - began).components.seconds)
            session.afterGenerate = nil
            let blocks = session.log.blocks
            let calls = blocks.compactMap { b -> String? in
                if case .tool(_, let r) = b { return "\(r.call.name)(\(r.call.arguments["path"]?.stringValue ?? "")) reply=\(r.reply.map(String.init) ?? "-") \(r.status)" } else { return nil }
            }
            // Text between the first and the last call of the chat (not in the final answer).
            var textBetween = false
            if let first = blocks.firstIndex(where: { if case .tool = $0 { true } else { false } }),
               let last = blocks.lastIndex(where: { if case .tool = $0 { true } else { false } }) {
                textBetween = blocks[first...last].contains { if case .assistantText(_, let t, _) = $0 { !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } else { false } }
            }
            let wire = session.log.wireMessages(systemPrompt: "")
            let assistantsWithCalls = wire.filter { $0.role == "assistant" && !($0.toolCalls ?? []).isEmpty }
            let answer = blocks.reversed().compactMap { b -> String? in if case .assistantText(_, let t, _) = b { t } else { nil } }.first ?? ""
            let sum = files.map(\.number).reduce(0, +)
            let correct = answer.contains(String(sum))
            if correct { right += 1 }
            if assistantsWithCalls.count == calls.count && calls.count >= 3 { split += 1 }
            print("LIVESTEPS \(Self.engineKind) \(Self.label) #\(run): \(seconds) s hung=\(hung) calls=\(calls.count) assistantMsgsWithCalls=\(assistantsWithCalls.map { $0.toolCalls?.count ?? 0 }) textBetweenCalls=\(textBetween) right=\(correct) (sum \(sum))")
            for r in results {
                print("LIVESTEPS   request: promptTokens \(r.promptTokens), cached \(r.cachedPromptTokens.map(String.init) ?? "-"), ttft \(Int(r.timeToFirstTokenMs)) ms, generated \(r.generatedTokens), stop \(r.stopReason)")
            }
            for c in calls { print("LIVESTEPS   call \(c)") }
            print("LIVESTEPS   answer: \(String(answer.prefix(300)).replacingOccurrences(of: "\n", with: " | "))")
        }
        await app.shutdown()
        try? FileManager.default.removeItem(at: root)
        print("LIVESTEPS \(Self.engineKind) \(Self.label): \(right) of \(Self.runs) right, \(split) with one assistant message per call")
    }
}
