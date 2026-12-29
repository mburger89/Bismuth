import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting

/// Writes synthetic GGUF files (header and key/value section only), copied minimal from BismuthCoreTests' fixture.
enum GGUFWriter {
    static func write(to url: URL, name: String, fileSize: Int64? = nil, contextLength: UInt32 = 262_144,
                      architecture: String = "qwen3moe",
                      chatTemplate: String = "{% for m in messages %}{{ m.content }}{% endfor %}",
                      extra: [(String, Value)] = []) throws {
        let a = architecture
        let kv: [(String, Value)] = [
            ("general.architecture", .string(architecture)),
            ("general.name", .string(name)),
            ("general.file_type", .u32(15)),
            ("tokenizer.ggml.tokens", .stringArray(["a", "bb", "ccc"])),
            ("\(a).block_count", .u32(48)),
            ("\(a).context_length", .u32(contextLength)),
            ("\(a).embedding_length", .u32(2048)),
            ("\(a).attention.head_count", .u32(32)),
            ("\(a).attention.head_count_kv", .u32(4)),
            ("\(a).attention.key_length", .u32(128)),
            ("\(a).expert_count", .u32(128)),
            ("\(a).expert_used_count", .u32(8)),
            ("tokenizer.chat_template", .string(chatTemplate)),
        ] + extra
        var data = Data("GGUF".utf8)
        data.append(le(UInt32(3)))
        data.append(le(UInt64(0)))
        data.append(le(UInt64(kv.count)))
        for (key, value) in kv {
            data.append(str(key))
            switch value {
            case .u32(let number): data.append(le(UInt32(4))); data.append(le(number))
            case .i32(let number): data.append(le(UInt32(5))); data.append(le(number))
            case .f32(let number): data.append(le(UInt32(6))); data.append(le(number.bitPattern))
            case .string(let text): data.append(le(UInt32(8))); data.append(str(text))
            case .stringArray(let list):
                data.append(le(UInt32(9))); data.append(le(UInt32(8))); data.append(le(UInt64(list.count)))
                for item in list { data.append(str(item)) }
            }
        }
        try data.write(to: url)
        if let fileSize, let handle = try? FileHandle(forWritingTo: url) {
            try handle.truncate(atOffset: UInt64(fileSize))   // a sparse file: the size without the disk
            try handle.close()
        }
    }

    enum Value {
        case u32(UInt32)
        case i32(Int32)
        case f32(Float)
        case string(String)
        case stringArray([String])
    }

    private static func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }

    private static func str(_ text: String) -> Data {
        var data = le(UInt64(text.utf8.count))
        data.append(Data(text.utf8))
        return data
    }
}

/// Writes a minimal MLX model folder (config, tokenizer files, a sparse weights file).
enum MLXFolderWriter {
    static func write(to folder: URL, weightsBytes: UInt64 = 500 << 20) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config: [String: Any] = ["model_type": "qwen3", "num_hidden_layers": 4, "num_key_value_heads": 2, "head_dim": 64,
                                     "hidden_size": 256, "num_attention_heads": 4, "max_position_embeddings": 32768]
        try JSONSerialization.data(withJSONObject: config).write(to: folder.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("tokenizer.json"))
        try Data(#"{"eos_token":"<|im_end|>"}"#.utf8).write(to: folder.appendingPathComponent("tokenizer_config.json"))
        let weights = folder.appendingPathComponent("model.safetensors")
        try Data().write(to: weights)
        let handle = try FileHandle(forWritingTo: weights)
        try handle.truncate(atOffset: weightsBytes)   // sparse
        try handle.close()
    }
}

extension MLXFolderWriter {
    /// A folder that can see: a vision config, a processor file and a weight file whose header names a vision tower.
    static func writeSighted(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config: [String: Any] = ["model_type": "qwen3_vl", "num_hidden_layers": 4, "num_key_value_heads": 2, "head_dim": 64,
                                     "hidden_size": 256, "num_attention_heads": 4, "max_position_embeddings": 32768,
                                     "vision_config": ["depth": 2] as [String: Any]]
        try JSONSerialization.data(withJSONObject: config).write(to: folder.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("tokenizer.json"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("preprocessor_config.json"))
        try Data(#"{"eos_token":"<|im_end|>"}"#.utf8).write(to: folder.appendingPathComponent("tokenizer_config.json"))
        let header = Data(#"{"model.vision_tower.blocks.0.w":{"dtype":"F16","shape":[1],"data_offsets":[0,0]}}"#.utf8)
        var length = UInt64(header.count)
        var data = Data(bytes: &length, count: 8)
        data.append(header)
        try data.write(to: folder.appendingPathComponent("model.safetensors"))
    }
}

struct FakeEngineMissing: Error, CustomStringConvertible {
    var description: String { "BismuthFakeEngine not built: run `swift build --product BismuthFakeEngine`" }
}

func fakeEngineURL(filePath: String = #filePath) throws -> URL {
    if let path = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_PATH"], !path.isEmpty {
        return URL(fileURLWithPath: path)
    }
    // Tests/BismuthKitTests/AppFixture.swift -> package root.
    let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let url = root.appendingPathComponent(".build/debug/BismuthFakeEngine")
    guard FileManager.default.isExecutableFile(atPath: url.path) else { throw FakeEngineMissing() }
    return url
}

/// Polls until `condition` holds (or fails after `timeout`).
@MainActor
func waitUntil(timeout: Duration = .seconds(10), _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

extension TestWindow {
    /// `runUntil` for a window with a pulsing or counting row on screen. Such a row dirties the window a few times a second,
    /// and on a loaded machine `runUntil`'s closing settle never sees it quiet. The limit only bounds a hang.
    func waitWhilePulsing(timeout: Duration = .seconds(60), _ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            tick()
            if try condition() { return }
            if ContinuousClock.now >= deadline { throw PulsingWaitTimedOut(after: timeout) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

struct PulsingWaitTimedOut: Error { var after: Duration }

/// A memory secret store that counts reads and can refuse to store chosen accounts.
final class TestSecretStore: SecretStore, @unchecked Sendable {
    private let inner = MemorySecretStore()
    private let lock = NSLock()
    private var valueCount = 0
    private var containsCount = 0
    private var refusing: [String] = []

    /// Reads of a value, and presence checks, since the last `resetCounts`.
    var valueReads: Int { lock.withLock { valueCount } }
    var presenceChecks: Int { lock.withLock { containsCount } }
    func resetCounts() { lock.withLock { valueCount = 0; containsCount = 0 } }
    /// `set` throws for any account containing one of these fragments.
    func refuse(_ fragments: [String]) { lock.withLock { refusing = fragments } }

    func value(for account: String) -> String? {
        lock.withLock { valueCount += 1 }
        return inner.value(for: account)
    }

    func contains(_ account: String) -> Bool {
        lock.withLock { containsCount += 1 }
        return inner.contains(account)
    }

    func set(_ value: String, for account: String) throws {
        if lock.withLock({ refusing.contains { account.contains($0) } }) { throw SecretStoreError.keychain(status: -1) }
        try inner.set(value, for: account)
    }

    func remove(_ account: String) throws { try inner.remove(account) }
}

/// An app model over the fake engine, temp stores and synthetic models. Always `await tearDown()`.
@MainActor
final class AppFixture {
    static let small = "Small Model"
    static let medium = "Medium Model"
    static let huge = "Huge Model"
    static let tinyMLX = "Tiny-MLX-4bit"

    let root: URL
    let modelsDirectory: URL
    let engine: EngineClient
    let catalog: ModelCatalog
    let chats: ChatStore
    let settings: SettingsStore
    let app: AppModel
    let permissions: PermissionsStore
    let tools: ToolRegistry?
    /// The MLX helper (a symlink to the fake engine) when the fixture was built with `mlxEngine: true`.
    let mlxEngineURL: URL?
    /// The MCP secrets of the app under test; never the real Keychain.
    let secrets = TestSecretStore()
    /// The Serve key of the app under test; never the real Keychain.
    let serveSecrets = MemorySecretStore()

    /// Budget: 4 GB of GPU memory, 16 GB of RAM (10 GB usable). Small fits, Medium needs the limit raised, Huge is too big.
    static let budget = MemoryBudget(physicalBytes: 16 << 30, gpuWorkingSetBytes: 4 << 30)

    init(script: [String: Any] = ["tokens": ["Hello", " world"], "delayMs": 1],
         budget: MemoryBudget = AppFixture.budget, withModels: Bool = true,
         tools: ToolRegistry? = nil, mlxModels: Bool = false, mlxEngine: Bool = false) throws {
        Self.sweepStaleFolders()
        let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("bismuth-app-\(UUID().uuidString)", isDirectory: true)
        let modelsDirectory = root.appendingPathComponent("models", isDirectory: true)
        let engineURL: URL
        let scriptText: String
        let mlxURL: URL?
        do {
            try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
            if withModels {
                try GGUFWriter.write(to: modelsDirectory.appendingPathComponent("small.gguf"), name: Self.small)
                try GGUFWriter.write(to: modelsDirectory.appendingPathComponent("medium.gguf"), name: Self.medium, fileSize: 4 << 30)
                try GGUFWriter.write(to: modelsDirectory.appendingPathComponent("huge.gguf"), name: Self.huge, fileSize: 20 << 30)
            }
            // A fake login shell with TESTVAR set: found servers never start the user's real zsh.
            let shell = root.appendingPathComponent("fakeshell")
            try "#!/bin/sh\nexport TESTVAR=fake-value\nexec /bin/sh -c \"$4\"\n".write(to: shell, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
            if mlxModels { try MLXFolderWriter.write(to: modelsDirectory.appendingPathComponent(Self.tinyMLX, isDirectory: true)) }
            scriptText = String(decoding: try JSONSerialization.data(withJSONObject: script), as: UTF8.self)
            engineURL = try fakeEngineURL()
            if mlxEngine {
                let bin = root.appendingPathComponent("bin", isDirectory: true)
                try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
                let link = bin.appendingPathComponent("bismuth-engine-mlx")
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: engineURL)
                mlxURL = link
            } else {
                mlxURL = nil
            }
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        self.root = root
        mlxEngineURL = mlxURL
        self.modelsDirectory = modelsDirectory
        engine = EngineClient(executable: engineURL, environment: ["BISMUTH_FAKE_SCRIPT": scriptText])
        catalog = ModelCatalog(roots: ModelRoots(extraFolders: [modelsDirectory]),
                               cacheFile: root.appendingPathComponent("catalog.json"),
                               projectorIndex: ProjectorIndex(file: root.appendingPathComponent("projectors/index.json")))
        chats = ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true))
        settings = SettingsStore(file: root.appendingPathComponent("settings.json"))
        // Tools see this temp folder as home, and keep their work folders and permissions in it too.
        permissions = PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root)
        self.tools = tools
        app = AppModel(engine: engine, catalog: catalog, chats: chats, settings: settings, budget: budget,
                       permissions: permissions, tools: tools, dataDirectory: root.appendingPathComponent("data", isDirectory: true),
                       toolHome: root, projectorsDirectory: root.appendingPathComponent("projectors", isDirectory: true),
                       secrets: secrets, serveSecrets: serveSecrets, mlxEngine: mlxURL, phoneSecrets: MemorySecretStore(),
                       shell: ShellEnvironment(shell: root.appendingPathComponent("fakeshell").path, timeout: .seconds(5)))
        app.controlServerEnabled = false
        app.servePortOverride = 0
        app.sleepGuard = SleepGuard(backend: FakeSleepBackend())
        app.isLowPowerMode = { false }   // the test Mac's own power state must not decide a test
        app.thermalState = { .nominal }
    }

    private static var swept = false

    /// Once per run: removes `bismuth-app-*` folders over an hour old that a crashed or failed run left behind.
    private static func sweepStaleFolders() {
        guard !swept else { return }
        swept = true
        // Off the main actor: listing $TMPDIR is not free, and hundreds of tests start at once.
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let temp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: temp.path) else { return }
            for name in names where name.hasPrefix("bismuth-app-") {
                let url = temp.appendingPathComponent(name)
                if let date = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                   Date().timeIntervalSince(date) > 3600 {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    /// A fresh data folder inside the fixture's root (removed with it), for a second app model built by hand: an app
    /// model without one would use the user's real data folder.
    func scratchData() -> URL {
        root.appendingPathComponent("data-\(UUID().uuidString)", isDirectory: true)
    }

    /// A second app model over the same stores and engine script (a relaunch).
    func relaunch() -> AppModel {
        let model = AppModel(engine: engine, catalog: catalog, chats: chats, settings: settings, budget: Self.budget,
                 permissions: permissions, tools: tools, dataDirectory: root.appendingPathComponent("data", isDirectory: true),
                 toolHome: root, projectorsDirectory: root.appendingPathComponent("projectors", isDirectory: true),
                       secrets: secrets, serveSecrets: MemorySecretStore(), mlxEngine: mlxEngineURL,
                 phoneSecrets: MemorySecretStore())
        model.controlServerEnabled = false
        model.servePortOverride = 0
        model.sleepGuard = SleepGuard(backend: FakeSleepBackend())
        model.isLowPowerMode = { false }
        model.thermalState = { .nominal }
        return model
    }

    func model(_ name: String) throws -> ModelEntry {
        guard let found = app.models.first(where: { $0.displayName == name }) else { throw ModelMissing(name: name) }
        return found
    }

    struct ModelMissing: Error { var name: String }

    func tearDown() async {
        // Stops any reply still running (a tool included) and waits for it before the folders go.
        await app.shutdown()
        try? FileManager.default.removeItem(at: root)
    }

    /// Sends from the open chat and waits for the reply to end and be saved.
    func send(_ text: String) async {
        app.current?.send(text)
        _ = await waitUntil(timeout: .seconds(60)) { self.app.current?.isGenerating == false }
        await app.flushSaves()
    }
}

/// Builds a fixture, runs `body`, and always tears the fixture down, even when `body` throws.
@MainActor
func withFixture<T>(script: [String: Any] = ["tokens": ["Hello", " world"], "delayMs": 1],
                    budget: MemoryBudget = AppFixture.budget, withModels: Bool = true, tools: ToolRegistry? = nil,
                    mlxModels: Bool = false, mlxEngine: Bool = false,
                    _ body: (AppFixture) async throws -> T) async throws -> T {
    let f = try AppFixture(script: script, budget: budget, withModels: withModels, tools: tools,
                         mlxModels: mlxModels, mlxEngine: mlxEngine)
    do {
        let result = try await body(f)
        await f.tearDown()
        return result
    } catch {
        await f.tearDown()
        throw error
    }
}

extension AppModel {
    /// Saves `new` the way the settings panel does: each context or sampling field that differs from what the app resolves
    /// now (and each in `also`) is marked custom, so the resolved settings keep it. Other fields just change.
    func updateByHand(_ new: ModelSettings, for model: ModelEntry, also: Set<SettingField> = []) {
        let before = modelSettings(for: model)
        var next = new
        var custom = (next.custom ?? []).union(before.custom ?? []).union(also)
        if next.contextLength != before.contextLength { custom.insert(.contextLength) }
        if next.sampling.temperature != before.sampling.temperature { custom.insert(.temperature) }
        if next.sampling.topP != before.sampling.topP { custom.insert(.topP) }
        if next.sampling.topK != before.sampling.topK { custom.insert(.topK) }
        if next.sampling.minP != before.sampling.minP { custom.insert(.minP) }
        if (next.sampling.presencePenalty ?? 0) != (before.sampling.presencePenalty ?? 0) { custom.insert(.presencePenalty) }
        next.custom = custom
        updateSettings(next, for: model)
    }

    /// `updateByHand` for a closure edit of the resolved settings.
    func setByHand(_ model: ModelEntry, also: Set<SettingField> = [], _ edit: (inout ModelSettings) -> Void) {
        var next = modelSettings(for: model)
        edit(&next)
        updateByHand(next, for: model, also: also)
    }
}
