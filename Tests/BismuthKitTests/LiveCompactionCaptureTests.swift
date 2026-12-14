@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Diagnostic only, not a gate: runs the live compaction research task once and records exactly what the engine receives.
/// The real `bismuth-engine` is started behind a small Python relay that copies every byte the app writes to the engine's
/// stdin (`engine-in.jsonl`: each `chat.generate`, with its messages and `taskCard`) and every byte it answers
/// (`engine-out.jsonl`: pieces and results with `promptTokens`), then passes them on unchanged. Product code is untouched.
/// At the end the saved chat (blocks, compaction records, card history) is copied next to the capture.
/// Gated by `BISMUTH_LIVE_CAPTURE=<output folder>`; each run writes a fresh `run-<time>` folder inside it:
/// `swift build -c release -Xswiftc -enable-testing --product bismuth-engine &&
///  BISMUTH_LIVE_CAPTURE=/some/dir swift test -c release -Xswiftc -enable-testing --filter LiveCompactionCaptureTests`.
@MainActor
@Suite(.serialized, .enabled(if: !(ProcessInfo.processInfo.environment["BISMUTH_LIVE_CAPTURE"] ?? "").isEmpty))
struct LiveCompactionCaptureTests {
    static let contextLength = 8_192
    static let words = LiveCompactionTests.words
    static let python = "/opt/homebrew/bin/python3"

    private static func engineURL(filePath: String = #filePath) -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return root.appendingPathComponent(".build/release/bismuth-engine")
    }

    /// The same file text as `LiveCompactionTests`.
    private static func fileText(_ number: Int, word: String, serial: String) -> String {
        var text = "File \(number) of \(words.count). The code word in file \(number) is \(word).\n\n"
        let filler = "This paragraph is filler so the file is long. It says nothing about code words and can be skipped. "
        var paragraph = 0
        while text.count < 5_000 {
            paragraph += 1
            text += "Paragraph \(paragraph). " + String(repeating: filler, count: 3) + "\n"
            if paragraph == 3 { text += "Serial: \(serial)\n" }
        }
        return text
    }

    /// A relay that runs the real engine as its child and copies both directions to files. On stdin EOF it closes the
    /// child's stdin and waits; on SIGTERM it ends the child.
    private static func relayScript(engine: URL, capture: URL) -> String {
        """
        #!\(python) -I
        import os, signal, subprocess, sys, threading
        CAP = \(String(reflecting: capture.path))
        env = dict(os.environ)
        env["BISMUTH_ENGINE_DEBUG"] = "1"
        err = open(os.path.join(CAP, "engine-err.log"), "ab")
        p = subprocess.Popen([\(String(reflecting: engine.path))], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err, env=env)
        with open(os.path.join(CAP, "engine.pid"), "a") as f:
            f.write(str(p.pid) + "\\n")
        fin = open(os.path.join(CAP, "engine-in.jsonl"), "ab")
        fout = open(os.path.join(CAP, "engine-out.jsonl"), "ab")
        def pump():
            while True:
                d = os.read(p.stdout.fileno(), 65536)
                if not d:
                    break
                fout.write(d); fout.flush()
                os.write(1, d)
        t = threading.Thread(target=pump, daemon=True)
        t.start()
        def stop(sig, frame):
            p.terminate()
            try:
                p.wait(5)
            except Exception:
                p.kill()
            os._exit(0)
        signal.signal(signal.SIGTERM, stop)
        signal.signal(signal.SIGINT, stop)
        while True:
            d = os.read(0, 65536)
            if not d:
                break
            fin.write(d); fin.flush()
            try:
                p.stdin.write(d); p.stdin.flush()
            except BrokenPipeError:
                break
        try:
            p.stdin.close()
        except Exception:
            pass
        try:
            p.wait(10)
        except Exception:
            p.kill()
        t.join(2)
        """
    }

    @Test
    func captureResearchRun() async throws {
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BISMUTH_LIVE_CAPTURE"]!, isDirectory: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let capture = output.appendingPathComponent("run-\(stamp)", isDirectory: true)
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)

        let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-live-cmp-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var fixture: [String] = []
        for (index, word) in Self.words.enumerated() {
            let name = String(format: "file-%02d.txt", index + 1)
            let serial = String(Int.random(in: 100_000...999_999))
            try Self.fileText(index + 1, word: word, serial: serial).write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
            fixture.append("\(name)\t\(word)\t\(serial)")
        }
        try fixture.joined(separator: "\n").write(to: capture.appendingPathComponent("fixture.tsv"), atomically: true, encoding: .utf8)

        let relay = root.appendingPathComponent("engine-relay.py")
        try Self.relayScript(engine: Self.engineURL(), capture: capture).write(to: relay, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: relay.path)

        let tools = ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool()])
        let home = FileManager.default.homeDirectoryForCurrentUser
        let chats = root.appendingPathComponent("chats", isDirectory: true)
        let app = AppModel(
            engine: EngineClient(executable: relay),
            catalog: ModelCatalog(roots: .standard(home: home), cacheFile: root.appendingPathComponent("catalog.json")),
            chats: ChatStore(directory: chats),
            settings: SettingsStore(file: root.appendingPathComponent("settings.json")),
            budget: makeMemoryBudget(),
            permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root),
            tools: tools, dataDirectory: root.appendingPathComponent("data", isDirectory: true), toolHome: root)
        await app.refreshModels()
        guard let model = app.models.first(where: { $0.id.lowercased().contains("nemotron-3-nano-4b") }), !model.isOffline else {
            await app.shutdown()
            Issue.record("model not found")
            return
        }
        var settings = app.modelSettings(for: model)
        settings.contextLength = Self.contextLength
        app.updateSettings(settings, for: model)
        await app.select(model: model)
        app.newChat()
        let session = try #require(app.current)
        session.permissionLevel = .trusted

        let started = ContinuousClock.now
        session.send("Read every file in \(folder.path) and list each file's code word.")
        _ = await waitUntil(timeout: .seconds(1_500)) { !session.isGenerating }
        if session.isGenerating { await session.stopAndWait() }
        let elapsed = ContinuousClock.now - started
        let compactions = session.log.blocks.filter { if case .compaction = $0 { true } else { false } }.count
        print("LIVE_CAPTURE \(capture.path) took \(elapsed), \(compactions) compactions")

        await app.shutdown()
        let saved = (try? FileManager.default.contentsOfDirectory(at: chats, includingPropertiesForKeys: nil)) ?? []
        for file in saved where file.pathExtension == "json" {
            try? FileManager.default.copyItem(at: file, to: capture.appendingPathComponent("chat-" + file.lastPathComponent))
        }
    }
}
