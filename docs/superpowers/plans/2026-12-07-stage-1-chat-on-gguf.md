# Bismuth Stage 1: Chat on GGUF — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or
> superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A native macOS MetalUI app that discovers the user's existing GGUF models, loads one in a bundled engine
helper running llama.cpp on Metal, and chats with it: streaming markdown, collapsible thinking, history, per-model
settings, an honest memory fit check, and measured performance at least on par with LM Studio.

**Architecture:** Two processes. `Bismuth.app` (MetalUI UI, chat state, storage, model discovery) spawns
`bismuth-engine` (llama.cpp via the official XCFramework) from `Contents/Helpers` and talks JSON-RPC 2.0 over stdio
pipes, using Alloy's `AlloyRPC` code copied in. The chat screen is copied from Alloy's AlloyKit and cut down. All
non-UI logic lives in `BismuthCore` (Foundation only) so it is unit-testable without MetalUI or llama.

**Tech Stack:** Swift 6 (language mode v6), swift-tools 6.1, macOS 14+, MetalUI (path `../MetalUI`),
MetalUIMarkdown, MetalUITesting, llama.cpp XCFramework release `b13046`, Swift Testing, SwiftLint 0.65.1.

**Spec:** `docs/superpowers/specs/2026-12-07-bismuth-design.md` (stage 1 of 8). Read it before starting any task.

## Global Constraints

- Repo: `~/Developer/Bismuth`, branch `master`. MetalUI dependency:
  `.package(name: "MetalUI", path: "../MetalUI")`.
- `// swift-tools-version: 6.1`, `platforms: [.macOS(.v14)]`, `swiftLanguageModes: [.v6]`.
- llama.cpp: `.binaryTarget(name: "llama", url: "https://github.com/ggml-org/llama.cpp/releases/download/b13046/llama-b13046-xcframework.zip", checksum: "a97905460981c8dabbccda748a7d121e72bbea1d42517f687e5129e5db7fcc5d")`, imported as `import llama`. Only `BismuthEngine` and `bismuth-engine` may link it; the UI process must not.
- In this llama.cpp version `use_mmap`/`use_mlock` are gone (use `load_mode`), and `llama_decode`/`llama_batch_*` are
  deprecated: use `llama_batch_ext_*` + `llama_process`. Read `include/llama.h` in the downloaded framework before
  writing engine code; do not code from memory.
- Data directory: `~/Library/Application Support/Bismuth`, overridable with env `BISMUTH_DATA_DIR` (all tests set it
  to a temp dir). Never write anywhere else except the model stores' read-only discovery (no writes there at all).
- Never write to `~/.claude` or `~/.agents`.
- Model store roots: `~/.lmstudio/models`, `~/.hermes/models`, `~/.ollama/models` (all symlinks into
  `/Volumes/PhoneCAP/AI-Models/...`). Models are used in place, never copied.
- Logging: `BismuthLog.logger(_ category:)`, subsystem `dev.bismuth`. Never log chat text, model output, prompts or
  file contents; paths log as `<private>`.
- `swiftlint lint --strict` must report zero violations (copy Alloy's `.swiftlint.yml` and `Tests/.swiftlint.yml`).
- Tests: Swift Testing (`@Suite`, `@Test`, `#expect`). Live-model tests are gated by `BISMUTH_LIVE=1`; perf by
  `BISMUTH_PERF=1`. UI tests use `MetalUITesting.TestWindow` and the fake engine, never a real model.
- Process hygiene: tests and agents stop only processes they started (keep PIDs; no `pkill`/`killall`). Every
  spawned engine is stopped in test teardown.
- Delete traces, screenshots, logs and scratch builds once read. Never use `xctrace --launch`.
- Tracked files contain no home paths, user names, emails or session links (tests use temp dirs and fixtures).
- Performance bar (gated, from the spec): time to first token and tokens/second at least as good as LM Studio on the
  same model file and settings; no dropped UI frames while a reply streams.
- MetalUI gaps are written to `docs/metalui-gaps.md` and reported, never worked around with hacks.

## Review Focus

1. **Tokens that split a `<think>` tag or a UTF-8 character across pieces.** Expected: thinking and answer text land
   in the right blocks and no replacement characters appear. Tests: Task 7 (`ThinkingSplitter`), Task 6 (engine
   buffers incomplete UTF-8 before emitting).
2. **The engine helper crashing or being killed mid-reply.** Expected: the partial reply stays, a notice says the
   engine stopped, the next send restarts it. Test: Task 5 (`EngineClient` with fake engine `crash` script) and
   Task 10 (notice row shown).
3. **PhoneCAP unplugged at launch or mid-session.** Expected: models from it show as offline, chats still open,
   loading an offline model gives a clear error, no crash. Tests: Task 3 (catalog offline entries), Task 10.
4. **A model whose chat template `llama_chat_apply_template` does not recognise (returns < 0).** Expected: fall back to
   ChatML and show a one-line notice, not a silent empty reply. Test: Task 6 (`PromptBuilder` fallback).
5. **Context full: the conversation exceeds `n_ctx`.** Expected: generation stops with stop reason `contextFull` and
   the chat says so; no crash or garbage. Test: Task 6 (live test with `n_ctx` 512) and Task 7 (`ChatLog` notice).

---

## File Structure

```
Package.swift
.swiftlint.yml, Tests/.swiftlint.yml, .gitignore, README.md
Packaging/macOS/Info.plist, Packaging/macOS/Bismuth.entitlements
scripts/bundle-macos.sh
docs/metalui-gaps.md
Sources/BismuthCore/
  Support/   BismuthPaths.swift, BismuthLog.swift, JSONValue.swift
  RPC/       RPCFraming.swift, JSONRPCConnection.swift, ServerProcess.swift      (copied from Alloy)
  Models/    GGUFReader.swift, ModelEntry.swift, ModelCatalog.swift, FitEstimator.swift
  Engine/    EngineWire.swift, EngineClient.swift, EngineLocator.swift
  Chat/      ChatBlock.swift, ChatLog.swift, ThinkingSplitter.swift, ChatRecord.swift, ChatStore.swift,
             ModelSettings.swift, SettingsStore.swift
Sources/BismuthEngine/   LlamaRuntime.swift, LlamaModel.swift, LlamaGeneration.swift, PromptBuilder.swift,
                         EngineServer.swift
Sources/bismuth-engine/main.swift
Sources/BismuthFakeEngine/main.swift
Sources/BismuthKit/
  Chat/      ChatView.swift, TranscriptRows.swift, ChatBlockViews.swift, MarkdownText.swift, BlockChrome.swift,
             BlockStyle.swift, ComposerModel.swift, ComposerView.swift, ChatUIState.swift, Equatables.swift
  App/       AppModel.swift, ChatSession.swift, RootView.swift, SidebarView.swift, ModelPickerView.swift,
             ModelSettingsView.swift, FitBadge.swift
  Support/   Theme.swift, LayoutHelpers.swift, FrameTimingRecorder.swift
Sources/Bismuth/main.swift
Sources/bismuth-bench/main.swift, BenchRunner.swift, LMStudioReference.swift
Tests/BismuthCoreTests/, Tests/BismuthEngineTests/, Tests/BismuthKitTests/
Tests/Fixtures/ (synthetic GGUF headers, Ollama manifests — generated by test helpers, not real models)
```

---

### Task 1: Repository and package skeleton

**Files:**
- Create: everything under "File Structure" that is config (`Package.swift`, lint files, `.gitignore`, `README.md`,
  `Packaging/macOS/Info.plist`, `docs/metalui-gaps.md`), plus one placeholder source file per target and one
  placeholder test per test target.
- Test: `Tests/BismuthCoreTests/SmokeTests.swift`

**Interfaces:**
- Produces: targets `BismuthCore`, `BismuthEngine` (deps: BismuthCore, llama), `bismuth-engine` (exe; deps:
  BismuthEngine), `BismuthFakeEngine` (exe; deps: BismuthCore), `BismuthKit` (deps: BismuthCore, MetalUI,
  MetalUIMarkdown), `Bismuth` (exe; deps: BismuthKit), `bismuth-bench` (exe; deps: BismuthCore); test targets
  `BismuthCoreTests` (BismuthCore), `BismuthEngineTests` (BismuthEngine), `BismuthKitTests` (BismuthKit,
  MetalUITesting). Products: executables `Bismuth`, `bismuth-engine`, `BismuthFakeEngine`, `bismuth-bench`.

- [ ] **Step 1:** `git init` in `~/Developer/Bismuth` (the folder already holds the spec and this plan).
- [ ] **Step 2:** Generate a reference scaffold in the scratchpad with
  `swift run --package-path ../MetalUI metalui new Bismuth --path <scratch> --local ../MetalUI` and use its
  `Info.plist` and `main.swift` shape; write `Package.swift` with the targets above (do not keep the scaffold's
  single-target layout: logic must live in libraries so tests can import it). Delete the scratch scaffold after.
- [ ] **Step 3:** Copy `.swiftlint.yml` and `Tests/.swiftlint.yml` from `../Alloy`. `.gitignore`: `.build/`,
  `build/`, `Bench/results/perf-history.jsonl`, `*.trace`, `.DS_Store`.
- [ ] **Step 4:** Write `SmokeTests.swift`: `@Test func coreLinks() { #expect(BismuthCore.version == "0.1.0") }` with
  `public enum BismuthCore { public static let version = "0.1.0" }`.
- [ ] **Step 5:** Run `swift build` (this downloads the llama XCFramework), `swift test`, `swiftlint lint --strict`.
  Expected: build succeeds, 1 test passes, 0 violations. Confirm `.build/debug/` contains `llama.framework` and
  `bismuth-engine` links it (`otool -L .build/debug/bismuth-engine | grep llama`), and `Bismuth` does not.
- [ ] **Step 6:** Commit `chore: package skeleton, lint, spec and stage 1 plan`.

---

### Task 2: Support and RPC layer (copied from Alloy)

**Files:**
- Create: `Sources/BismuthCore/Support/{BismuthPaths,BismuthLog,JSONValue}.swift`,
  `Sources/BismuthCore/RPC/{RPCFraming,JSONRPCConnection,ServerProcess}.swift`
- Copy from: `../Alloy/Sources/AlloyCore/Wire/JSONValue.swift`, `../Alloy/Sources/AlloyCore/Logging/AlloyLog.swift`,
  `../Alloy/Sources/AlloyRPC/*.swift`
- Test: `Tests/BismuthCoreTests/RPC/` — copy `../Alloy/Tests/AlloyRPCTests/{FramingTests,JSONRPCConnectionTests,ConnectionOptionsTests,ProcessGroupTests}.swift`; `Tests/BismuthCoreTests/PathsTests.swift`

**Interfaces:**
- Produces: `JSONValue` (unchanged API), `BismuthLog.logger(_ category: BismuthLog.Category) -> Logger`
  (subsystem `dev.bismuth`; categories `.engine, .models, .chat, .storage, .ui`), `RPCFrame`, `RPCFrameDecoder`,
  `protocol RPCByteChannel`, `actor JSONRPCConnection`, `JSONRPCError`, `final class ServerProcess` — all with
  Alloy's signatures, renamed only where they say "Alloy".
- Produces: `public enum BismuthPaths { static func dataDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL; static func chatsDirectory(...) -> URL; static func settingsFile(...) -> URL; static func catalogCacheFile(...) -> URL }` — `BISMUTH_DATA_DIR` overrides the base; directories are created on first access.

- [ ] **Step 1:** Copy the files and tests; replace `AlloyCore`/`AlloyLog`/`dev.alloy` references; keep everything
  else byte-for-byte so Alloy fixes can be ported later. Add a header comment `// Copied from Alloy <file> at <sha>`.
- [ ] **Step 2:** Write `PathsTests`: `dataDirectoryHonoursOverride` (env `BISMUTH_DATA_DIR=/tmp/x` →
  `/tmp/x`), `defaultIsApplicationSupportBismuth` (path ends with `Library/Application Support/Bismuth`),
  `subdirectoriesAreCreated` (chats dir exists after first call, in a temp base).
- [ ] **Step 3:** Run `swift test --filter BismuthCoreTests` — expected: all copied RPC tests and the 3 path tests pass.
- [ ] **Step 4:** Commit `feat(core): RPC and support layer copied from Alloy`.

---

### Task 3: GGUF metadata, model catalog and offline handling

**Files:**
- Create: `Sources/BismuthCore/Models/{GGUFReader,ModelEntry,ModelCatalog}.swift`
- Test: `Tests/BismuthCoreTests/Models/{GGUFReaderTests,ModelCatalogTests}.swift`, `Tests/BismuthCoreTests/Models/GGUFFixture.swift` (writes synthetic GGUF headers)

**Interfaces:**
- Produces:
  ```swift
  public struct GGUFInfo: Sendable, Equatable, Codable {
    public var architecture: String; public var name: String?; public var fileType: UInt32?
    public var blockCount: Int; public var contextLength: Int; public var embeddingLength: Int
    public var headCount: Int; public var headCountKV: [Int]   // one per layer when the key is an array, else [n]
    public var keyLength: Int?; public var valueLength: Int?; public var expertCount: Int?; public var expertUsedCount: Int?
    public var chatTemplate: String?; public var fileSize: Int64
  }
  public enum GGUFReader { public static func read(url: URL) throws -> GGUFInfo }  // GGUFError: .notGGUF, .unsupportedVersion(UInt32), .truncated, .missingKey(String)
  public enum ModelSource: String, Codable, Sendable { case lmStudio, hermes, ollama, folder }
  public struct ModelEntry: Identifiable, Codable, Sendable, Equatable {
    public var id: String          // stable: "lmStudio:<relative path>", "hermes:<file>", "ollama:<name>:<tag>", "folder:<abs path>"
    public var displayName: String // GGUF general.name, else file name without extension; Ollama: "<name>:<tag>"
    public var source: ModelSource; public var fileURL: URL; public var info: GGUFInfo?
    public var isOffline: Bool
  }
  public struct ModelCatalog: Sendable {
    public init(roots: ModelRoots, cacheFile: URL, fileManager: FileManager = .default)
    public func scan() -> [ModelEntry]   // sorted by displayName; merges the cache so unreachable models come back with isOffline = true
  }
  public struct ModelRoots: Sendable { public var lmStudio, hermes, ollama: URL?; public var extraFolders: [URL]; public static func standard(home: URL) -> ModelRoots }
  ```
- Pure Swift GGUF parsing (no llama in the UI process): magic `GGUF`, version 2 or 3, little-endian; read tensor
  count and KV count, then KV pairs (all GGUF value types incl. arrays; skip values not needed without reading
  tensors). Reading stops after the KV section.

- [ ] **Step 1: Write failing tests** in `GGUFReaderTests` using `GGUFFixture.write(to:kv:)`:
  `readsQwenStyleHeader` (arch `qwen3moe`, block_count 48, context_length 262144, head_count_kv 4, key_length 128,
  expert_count 128, expert_used_count 8, chat_template contains `<|im_start|>` → all fields equal),
  `perLayerHeadCountKV` (array `[0,0,8,0,...]` → `headCountKV` equals the array),
  `rejectsNonGGUF` (`.notGGUF`), `rejectsTruncatedFile` (`.truncated`), `fileSizeIsReported`.
- [ ] **Step 2:** Run `swift test --filter GGUFReaderTests` — expected FAIL (types missing).
- [ ] **Step 3:** Implement `GGUFReader`, `GGUFInfo`.
- [ ] **Step 4: Write failing tests** in `ModelCatalogTests` with temp-dir roots:
  `findsLMStudioModelsRecursively` (`pub/repo/a.gguf` found), `skipsMMProjFiles` (`mmproj-x.gguf` ignored),
  `listsOnlyFirstShardOfSplitModels` (`m-00001-of-00003.gguf` listed once, the others not),
  `resolvesOllamaManifestToBlob` (manifest with a `application/vnd.ollama.image.model` layer `sha256:abc` →
  `blobs/sha256-abc`, id `ollama:qwen2.5-coder:7b`), `skipsOllamaManifestWithoutModelLayer` (manifest with
  `"runner":"mlx"` and only `image.tensor` layers → not listed), `findsHermesFlatFiles`,
  `unreachableRootReturnsCachedEntriesAsOffline` (scan, then delete the root, rescan → same ids, `isOffline == true`),
  `followsSymlinkedRoots` (root is a symlink to another temp dir), `unreadableGGUFIsListedWithoutInfo`.
- [ ] **Step 5:** Run — expected FAIL. **Step 6:** Implement `ModelCatalog`, `ModelRoots`, `ModelEntry`.
- [ ] **Step 7:** Run `swift test --filter BismuthCoreTests` — expected PASS. Add a gated live test
  (`BISMUTH_LIVE=1`) `scansRealStores` that scans `ModelRoots.standard(home:)` and expects ≥ 1 entry with non-nil
  `info`; run it once and note the entries it found in the commit message body.
- [ ] **Step 8:** Commit `feat(core): GGUF metadata reader and model catalog`.

---

### Task 4: Fit estimator

**Files:**
- Create: `Sources/BismuthCore/Models/FitEstimator.swift`
- Test: `Tests/BismuthCoreTests/Models/FitEstimatorTests.swift`

**Interfaces:**
- Consumes: `GGUFInfo` (Task 3).
- Produces:
  ```swift
  public enum KVCacheType: String, Codable, Sendable, CaseIterable { case f16, q8_0, q4_0
    public var bytesPerElement: Double }            // 2, 34/32, 18/32
  public struct MemoryBudget: Sendable { public var physicalBytes: UInt64; public var gpuWorkingSetBytes: UInt64; public var reservedForSystemBytes: UInt64 = 6 << 30 }
  public struct MemoryEstimate: Sendable, Equatable { public var weightsBytes, kvBytes, computeBytes, slackBytes: UInt64; public var totalBytes: UInt64 { get } }
  public enum FitVerdict: Sendable, Equatable { case fits, fitsIfLimitRaised(requiredMB: Int), tooBig }
  public enum FitEstimator {
    public static func estimate(_ info: GGUFInfo, contextLength: Int, kvCache: KVCacheType) -> MemoryEstimate
    public static func verdict(_ e: MemoryEstimate, budget: MemoryBudget) -> FitVerdict
  }
  ```
- Formula (from research): weights = file size; KV = contextLength × Σ over attention layers of
  headCountKV[layer] × (keyLength + valueLength) × bytesPerElement, where `keyLength`/`valueLength` default to
  `embeddingLength / headCount` and layers with headCountKV 0 are skipped; compute = 512 MiB + 256 MiB if
  `expertCount != nil`; slack = 512 MiB. Verdict: total ≤ gpuWorkingSet → `.fits`; total ≤ physical − reserved →
  `.fitsIfLimitRaised(requiredMB: ceil(total / 1 MiB) + 1024)`; else `.tooBig`.

- [ ] **Step 1: Write failing tests:** `kvForUniformModel` (32 layers, 8 kv heads, head dim 128, ctx 8192, f16 →
  kv = 8192×32×8×256×2 = 1 GiB exactly), `kvSkipsNonAttentionLayers` (per-layer `[0,8,0,8]` counts only 2 layers),
  `quantizedKVIsSmaller` (q8_0 = f16 × 0.53125), `moeAddsComputeHeadroom`, `verdictFits`, `verdictNeedsRaisedLimit`
  (22 GiB model, 32 GiB physical, 21.3 GiB working set → `.fitsIfLimitRaised`), `verdictTooBig` (40 GiB model).
- [ ] **Step 2:** Run — FAIL. **Step 3:** Implement. **Step 4:** Run — PASS.
- [ ] **Step 5:** Commit `feat(core): memory fit estimator`.

---

### Task 5: Engine wire protocol, client, supervision and fake engine

**Files:**
- Create: `Sources/BismuthCore/Engine/{EngineWire,EngineClient,EngineLocator}.swift`, `Sources/BismuthFakeEngine/main.swift`
- Test: `Tests/BismuthCoreTests/Engine/EngineClientTests.swift`

**Interfaces:**
- Produces (JSON-RPC methods; params/results are these Codable types, encoded through `JSONValue`):
  ```swift
  public enum EngineMethod { static let hello = "engine.hello", load = "model.load", unload = "model.unload",
    generate = "chat.generate", cancel = "chat.cancel", status = "engine.status"; static let token = "chat.token" /* notification */ }
  public struct HelloResult: Codable, Sendable { public var protocolVersion: Int; public var llamaBuild: String }   // protocolVersion 1
  public struct LoadParams: Codable, Sendable { public var path: String; public var contextLength: Int; public var kvCache: KVCacheType; public var gpuLayers: Int /* -1 = all */ }
  public struct LoadResult: Codable, Sendable { public var loadMilliseconds: Double; public var contextLength: Int; public var chatTemplateFallback: Bool }
  public struct WireMessage: Codable, Sendable, Equatable { public var role: String /* system|user|assistant */; public var content: String }
  public struct Sampling: Codable, Sendable, Equatable { public var temperature: Double; public var topP: Double; public var topK: Int; public var minP: Double; public var seed: UInt32?; public var maxTokens: Int? }
  public struct GenerateParams: Codable, Sendable { public var requestID: String; public var messages: [WireMessage]; public var sampling: Sampling; public var thinking: Bool }
  public struct TokenNote: Codable, Sendable { public var requestID: String; public var text: String }
  public enum StopReason: String, Codable, Sendable { case endOfText, maxTokens, cancelled, contextFull, error }
  public struct GenerateResult: Codable, Sendable { public var stopReason: StopReason; public var promptTokens: Int; public var generatedTokens: Int; public var timeToFirstTokenMs: Double; public var tokensPerSecond: Double; public var promptTokensPerSecond: Double }
  public struct StatusResult: Codable, Sendable { public var residentBytes: UInt64; public var loadedModelPath: String? }

  public enum EngineState: Sendable, Equatable { case stopped, starting, ready, crashed(reason: String) }
  public actor EngineClient {
    public init(executable: URL, environment: [String: String] = [:])
    public var state: EngineState { get }
    public func start() async throws -> HelloResult
    public func load(_ p: LoadParams) async throws -> LoadResult
    public func unload() async throws
    /// Streams text pieces; finishes with the result, or throws EngineError.crashed / .rpc(JSONRPCError).
    public func generate(_ p: GenerateParams) -> AsyncThrowingStream<GenerateEvent, Error>
    public func cancel(requestID: String) async
    public func status() async throws -> StatusResult
    public func stop() async
    public func stateChanges() -> AsyncStream<EngineState>
  }
  public enum GenerateEvent: Sendable { case text(String), finished(GenerateResult) }
  public enum EngineLocator { public static func engineURL(bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? }
  // order: env BISMUTH_ENGINE_PATH, Contents/Helpers/bismuth-engine, sibling of the main executable (dev builds)
  ```
- `generate` and `load` use no request timeout (pass `timeout: nil`); other calls keep the 10 s default.
- Supervision: on helper exit, state → `.crashed(reason: <stderr tail, last 400 chars>)`, any open `generate`
  stream throws `EngineError.crashed`; the next `start()`/`load()` respawns. At most 3 restarts in 300 s
  (Alloy's `LanguageServer` pattern), then `EngineError.restartLimit`.
- `BismuthFakeEngine` speaks the same protocol. Behaviour from env `BISMUTH_FAKE_SCRIPT` (JSON):
  `{"tokens":["<think>","hi","</think>","Hello"," world"],"delayMs":5,"crashAfter":null,"stopReason":"endOfText"}`.

- [ ] **Step 1: Write failing tests** (fake engine located via `BISMUTH_ENGINE_PATH` = built `BismuthFakeEngine`):
  `helloReturnsProtocolVersion1`, `generateStreamsPiecesInOrderThenFinishes` (collected text equals the joined
  script tokens; finished with `.endOfText`), `cancelStopsWithCancelled` (cancel after first piece → `.cancelled`),
  `crashMidReplyThrowsAndMarksCrashed` (`crashAfter: 2` → stream throws `.crashed`, state `.crashed`),
  `nextLoadRespawnsAfterCrash`, `restartLimitAfterThreeCrashesInWindow`, `stopTerminatesProcess` (PID no longer
  alive). Each test stops its client in teardown.
- [ ] **Step 2:** Run — FAIL. **Step 3:** Implement wire types, `EngineClient`, `EngineLocator`, `BismuthFakeEngine`.
- [ ] **Step 4:** Run `swift build --product BismuthFakeEngine && swift test --filter EngineClientTests` — PASS.
- [ ] **Step 5:** Commit `feat(core): engine protocol, client with supervision, fake engine`.

---

### Task 6: llama.cpp engine helper

**Files:**
- Create: `Sources/BismuthEngine/{LlamaRuntime,LlamaModel,LlamaGeneration,PromptBuilder,EngineServer}.swift`, `Sources/bismuth-engine/main.swift`
- Test: `Tests/BismuthEngineTests/{PromptBuilderTests,LiveEngineTests}.swift`

**Interfaces:**
- Consumes: wire types (Task 5), `JSONRPCConnection` over a stdio `RPCByteChannel` (Task 2), `KVCacheType` (Task 4).
- Produces:
  ```swift
  public struct PromptBuilder {
    public init(template: String?)                       // from llama_model_chat_template(model, nil)
    public func render(_ messages: [WireMessage], thinking: Bool) -> (prompt: String, usedFallback: Bool)
  }
  final class LlamaModel { init(path: String, gpuLayers: Int) throws; deinit /* llama_model_free */ }
  final class LlamaGeneration { init(model: LlamaModel, contextLength: Int, kvCache: KVCacheType) throws
    func run(prompt: String, sampling: Sampling, isCancelled: () -> Bool, emit: (String) -> Void) throws -> GenerateResult }
  public enum EngineServer { public static func run() async -> Never }   // stdin/stdout JSON-RPC; stderr for diagnostics only
  final class StdioChannel: RPCByteChannel { init(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) }  // server side of the pipes
  ```
- Rules:
  - `llama_backend_init()` once; route `llama_log_set` to stderr at warning level and above.
  - Model params: `n_gpu_layers = gpuLayers` (-1 → all), `load_mode = LLAMA_LOAD_MODE_MMAP`.
  - Context: `n_ctx = contextLength`, `type_k = type_v = kvCache`; if `kvCache != .f16` set
    `flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED`, else `AUTO`.
  - Template: `llama_chat_apply_template(template, msgs, n, add_ass: true, ...)`; a negative return → render ChatML
    (`<|im_start|>role\ncontent<|im_end|>\n` … `<|im_start|>assistant\n`) and set `usedFallback`.
  - Thinking off: when the template text contains `<think>`, append `<think>\n\n</think>\n\n` after the assistant
    header. Thinking on: no change. The engine streams raw text including tags; the UI splits them (Task 7).
  - Generation: tokenize with `add_special: true, parse_special: true`; if prompt tokens ≥ n_ctx → return
    `.contextFull` without decoding. Decode prompt with `llama_batch_ext_*`/`llama_process` in `n_batch` chunks,
    then sample with the chain top_k → top_p → min_p → temp → dist(seed ?? random). Stop on
    `llama_vocab_is_eog`, `maxTokens`, `isCancelled()` (checked between tokens) or KV full (`.contextFull`).
  - Detokenize with `llama_token_to_piece(..., special: false)`; buffer bytes until they form complete UTF-8
    before emitting.
  - Emit `chat.token` notifications; timing: TTFT = first emitted piece minus request start; tokens/s over the
    generation phase; prompt tokens/s over prompt decode.
  - One generation at a time; `chat.cancel` sets a flag read by `isCancelled`.

- [ ] **Step 1: Write failing `PromptBuilderTests`:** `chatMLTemplateRendersImStart` (Qwen-style template, 2 messages →
  prompt starts `<|im_start|>system` and ends `<|im_start|>assistant\n`), `thinkingOffAppendsEmptyThinkBlock`
  (template containing `<think>`), `thinkingOffWithoutThinkTemplateUnchanged`, `unknownTemplateFallsBackToChatML`
  (`usedFallback == true`), `nilTemplateFallsBackToChatML`.
- [ ] **Step 2:** Run — FAIL. **Step 3:** Implement `PromptBuilder`; run — PASS.
- [ ] **Step 4:** Read `llama.h` from `.build/artifacts/**/llama.framework/Headers/` for the exact
  `llama_batch_ext` position/logits API, then implement `LlamaModel`, `LlamaGeneration`, `EngineServer`, `main.swift`.
- [ ] **Step 5: Write gated live tests** (`BISMUTH_LIVE=1`, model path from env `BISMUTH_TEST_MODEL`, default the
  LM Studio Nemotron 3 Nano 4B Q4_K_M) driving the real `bismuth-engine` through `EngineClient`:
  `liveGeneratesNonEmptyReply` (prompt "Say hello." → ≥ 1 piece, `.endOfText` or `.maxTokens` with maxTokens 64),
  `liveContextFull` (contextLength 512, 600-token prompt → `.contextFull`), `liveCancel` (cancel after 5 pieces →
  `.cancelled`), `liveNoReplacementCharacters` (reply to "Write 3 emoji and the word naïve" contains no `\u{FFFD}`),
  `liveQuantizedKVLoads` (q8_0 loads and generates).
- [ ] **Step 6:** Run `BISMUTH_LIVE=1 swift test --filter BismuthEngineTests` — PASS. Then once with
  `BISMUTH_TEST_MODEL` set to the Hermes Qwen3.6-35B-A3B file and `liveGeneratesNonEmptyReply` only; note in the commit
  whether its template used the fallback.
- [ ] **Step 7:** Commit `feat(engine): llama.cpp helper with streaming, cancel, KV quantization`.

---

### Task 7: Chat model and thinking splitter

**Files:**
- Create: `Sources/BismuthCore/Chat/{ChatBlock,ChatLog,ThinkingSplitter}.swift`
- Test: `Tests/BismuthCoreTests/Chat/{ThinkingSplitterTests,ChatLogTests}.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum NoticeKind: String, Codable, Sendable { case info, error }
  public enum ChatBlock: Identifiable, Equatable, Sendable {
    case user(id: String, text: String)
    case assistantText(id: String, text: String, modelName: String)
    case thinking(id: String, text: String)
    case notice(id: String, kind: NoticeKind, text: String)
    public var id: String { get }
  }
  public struct ThinkingSplitter: Sendable {
    public init(startsInThinking: Bool = false)
    public mutating func feed(_ piece: String) -> [ThinkingSplitter.Output]   // .thinking(String) / .answer(String)
    public mutating func flush() -> [Output]
  }
  public struct ChatLog: Sendable, Equatable {
    public private(set) var blocks: [ChatBlock]
    public init(blocks: [ChatBlock] = [])
    public mutating func appendUser(_ text: String) -> String          // returns block id "u<n>"
    public mutating func beginReply(modelName: String)                 // starts a new splitter; ids "a<n>" / "t<n>"
    public mutating func applyPiece(_ piece: String)                   // routes through the splitter; creates blocks lazily
    public mutating func finishReply(_ result: GenerateResult?)        // flush; adds a notice for .contextFull / .error / .cancelled ("Stopped.")
    public mutating func failReply(_ message: String)                  // keeps partial text, adds .error notice
    public mutating func truncate(after blockID: String)               // for edit/rerun
    public mutating func replaceUserText(_ blockID: String, with text: String)
    public func wireMessages(systemPrompt: String) -> [WireMessage]    // user + assistantText only; thinking excluded
  }
  ```
- Ids are stable and never renamed (Alloy rule: the view keys rows by id). Mutation is `blocks[i] = …` via an
  internal id→index map, never a rebuild.

- [ ] **Step 1: Write failing `ThinkingSplitterTests`:** `plainTextIsAnswer`, `tagsInOnePiece`
  (`"<think>a</think>b"` → thinking "a", answer "b"), `tagSplitAcrossPieces` (`"<thi"`, `"nk>x</th"`, `"ink>y"` →
  thinking "x", answer "y"), `leadingWhitespaceAfterCloseTagTrimmed`, `unclosedThinkFlushesAsThinking`,
  `lessThanThatIsNotATagStaysInAnswer` (`"a < b"`).
- [ ] **Step 2: Write failing `ChatLogTests`:** `streamingAppendsToSameBlock` (3 pieces → one `assistantText`, same
  id), `thinkingThenAnswerMakesTwoBlocksInOrder`, `contextFullAddsNotice`, `failReplyKeepsPartialAndAddsError`,
  `truncateRemovesLaterBlocks`, `wireMessagesExcludeThinkingAndNotices` (system prompt first when non-empty).
- [ ] **Step 3:** Run — FAIL. **Step 4:** Implement. **Step 5:** Run — PASS.
- [ ] **Step 6:** Commit `feat(core): chat log and streaming thinking splitter`.

---

### Task 8: Chat storage, history search and per-model settings

**Files:**
- Create: `Sources/BismuthCore/Chat/{ChatRecord,ChatStore,ModelSettings,SettingsStore}.swift`
- Test: `Tests/BismuthCoreTests/Chat/{ChatStoreTests,SettingsStoreTests}.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct ChatRecord: Codable, Identifiable, Sendable, Equatable {
    public var id: UUID; public var title: String; public var createdAt: Date; public var updatedAt: Date
    public var modelID: String?; public var blocks: [StoredBlock] }        // StoredBlock: Codable mirror of ChatBlock
  public struct ChatSummary: Identifiable, Sendable, Equatable { public var id: UUID; public var title: String; public var updatedAt: Date }
  public actor ChatStore {
    public init(directory: URL)
    public func list() -> [ChatSummary]                      // newest first
    public func load(_ id: UUID) throws -> ChatRecord
    public func save(_ record: ChatRecord) throws            // atomic write to <id>.json
    public func delete(_ id: UUID) throws
    public func search(_ query: String) -> [ChatSummary]     // case-insensitive substring over title and user/assistant text
  }
  public struct ModelSettings: Codable, Sendable, Equatable {
    public var contextLength: Int; public var sampling: Sampling; public var systemPrompt: String
    public var thinking: Bool; public var kvCache: KVCacheType
    public static func defaults(for info: GGUFInfo?) -> ModelSettings
  }
  public actor SettingsStore {
    public init(file: URL)
    public func settings(for modelID: String, info: GGUFInfo?) -> ModelSettings
    public func update(_ s: ModelSettings, for modelID: String) throws
    public var lastModelID: String? { get }; public func setLastModelID(_ id: String?) throws
  }
  ```
- Defaults: contextLength = min(8192, info.contextLength); temperature 0.7, topP 0.95, topK 40, minP 0.05, seed nil,
  maxTokens nil; systemPrompt ""; thinking true; kvCache f16. Title = first user message, first 60 characters,
  single line.
- The search index is built in memory at `init` from the files and updated on `save`/`delete`.

- [ ] **Step 1: Write failing tests:** `saveThenLoadRoundTrips`, `listIsNewestFirst`, `searchMatchesBodyText`,
  `searchIsCaseInsensitive`, `deleteRemovesFromListAndSearch`, `corruptFileIsSkippedNotFatal` (garbage `.json` →
  `list()` still returns the others), `titleFromFirstUserMessage`; settings: `defaultsCapContextAt8192`,
  `defaultsUseModelContextWhenSmaller` (4096), `updatePersistsAcrossInstances`, `lastModelIDPersists`.
- [ ] **Step 2:** Run — FAIL. **Step 3:** Implement. **Step 4:** Run — PASS.
- [ ] **Step 5:** Commit `feat(core): chat store with search, per-model settings`.

---

### Task 9: Chat screen copied from Alloy

**Files:**
- Create: `Sources/BismuthKit/Chat/*` and `Sources/BismuthKit/Support/{Theme,LayoutHelpers}.swift` (see File Structure)
- Copy from `../Alloy/Sources/AlloyKit/`: `ChatView.swift`, `TranscriptRows.swift`, `ChatBlockViews.swift`,
  `MarkdownText.swift`, `BlockChrome.swift`, `BlockStyle.swift`, `ComposerModel.swift`, `ComposerView.swift`,
  `Theme.swift`, `Equatables.swift`, `LayoutHelpers.swift`
- Test: `Tests/BismuthKitTests/ChatViewTests.swift`

**Interfaces:**
- Consumes: `ChatBlock`, `ChatLog` (Task 7).
- Produces:
  ```swift
  @MainActor @Observable public final class ChatUIState { public var overrides: [String: Bool]; public let markdownCache: MarkdownCache; public let composer: ComposerModel }
  @MainActor public protocol ChatHost: AnyObject, Observable {
    var log: ChatLog { get }; var isGenerating: Bool { get }; var ui: ChatUIState { get }
    func send(_ text: String); func stop(); func rerunLast(); func edit(_ userBlockID: String, newText: String)
  }
  public struct ChatColumn<Host: ChatHost>: Component { public init(host: Host) }
  ```
- Adaptations (from the inventory; keep everything else as in Alloy):
  - **Keep untouched** the perf machinery: `ScrollView { LazyVStack }.defaultScrollAnchor(.bottom)` with
    `.contentMargins(.bottom, composerHeight, for: .scrollContent)`; one lazy row per top-level markdown block
    (`TranscriptRow.rows`, `ReplyPiece`, `MarkdownTopBlock` all `.equatable()`); `MarkdownCache` suffix-append path;
    collapse overrides held in `ChatUIState`, not `@State`; `onGeometryChange` writing `composerHeight` only on change;
    screen-level views `.equatable()` comparing model identity (`===`).
  - `ChatBlockView`: cases `user`, `assistantText`, `thinking`, `notice` only. `UserBubble` text only, plus an Edit
    action (inline editor → `host.edit`). Last assistant reply gets a Rerun action (`host.rerunLast()`).
  - `MarkdownText`: remove `import AlloyHighlight` and `.codeHighlighter(...)` (plain monospace fences with
    MetalUI's copy button).
  - `BlockChrome`: delete `openPath`, `titleHelp`, `trailing`, `oneLine`. `BlockStyle`: `.thinking`, `.notice`, `.error`.
  - `ComposerModel`: keep `draft`, `caret`, `handleKey` (Return sends, ⇧Return newline, Esc stops), `send`,
    `replaceDraft`, `insertNewline`. `ComposerView`: vertical `TextField` `.lineLimit(1...8)`, Send/Stop button,
    a Thinking toggle bound to the current model settings; replace glass/pill styles with plain background + corner radius.
  - `Theme.swift`: keep only `MutedInk`, `SidebarFillKey`, `ChatFillKey`, `ThinkingTint`, `ThinkingInk`,
    `MarkdownCodeFill`, `MarkdownQuoteBar`, `MarkdownRule`, `ErrorTint`, `ErrorInk`; constants replace
    `ThemeController`/`AppearanceStyle`.
  - Delete `BodyProbe` calls. Header comment on each file: `// Adapted from Alloy <file> at <sha>`.
- Anything MetalUI cannot do that Alloy got from its own glass/island code → `docs/metalui-gaps.md`.

- [ ] **Step 1: Write failing tests** with a `StubHost: ChatHost` and `TestWindow(size: 800×600)`:
  `showsUserAndAssistantText`, `thinkingRowCollapsedByDefaultAfterAnswerStarts` (expanded while it is the last block,
  collapsed once an answer follows — Alloy's `defaultCollapsed` behaviour), `returnSendsAndClearsDraft`,
  `shiftReturnInsertsNewline`, `escapeStopsWhileGenerating`, `streamingAppendRebuildsOnlyLastRow` (append 200 pieces
  to the last reply; `markdownCache.parseCount` stays 1 and `appendCount` grows), `noticeRowShowsErrorText`,
  `editResubmitsChangedText`, `rerunCallsHost`.
- [ ] **Step 2:** Run — FAIL. **Step 3:** Copy and adapt. **Step 4:** Run `swift test --filter BismuthKitTests` — PASS;
  `swiftlint lint --strict` — 0.
- [ ] **Step 5:** Commit `feat(ui): chat screen adapted from Alloy`.

---

### Task 10: App shell — sessions, sidebar, model picker, settings

**Files:**
- Create: `Sources/BismuthKit/App/{AppModel,ChatSession,RootView,SidebarView,ModelPickerView,ModelSettingsView,FitBadge}.swift`, `Sources/Bismuth/main.swift`
- Test: `Tests/BismuthKitTests/{ChatSessionTests,AppShellTests}.swift`

**Interfaces:**
- Consumes: everything above.
- Produces:
  ```swift
  @MainActor @Observable public final class AppModel {
    public init(engine: EngineClient, catalog: ModelCatalog, chats: ChatStore, settings: SettingsStore, budget: MemoryBudget)
    public var models: [ModelEntry]; public var loadedModelID: String?; public var loadState: LoadState  // .idle, .loading(id), .failed(String)
    public var chatList: [ChatSummary]; public var current: ChatSession?; public var searchText: String
    public func refreshModels() async; public func select(model: ModelEntry) async   // unload + load with that model's settings
    public func newChat(); public func open(_ id: UUID) async; public func delete(_ id: UUID) async
    public func verdict(for: ModelEntry) -> FitVerdict?
  }
  @MainActor @Observable public final class ChatSession: ChatHost { /* owns ChatLog, ChatUIState; streams via EngineClient; saves to ChatStore after each finished reply */ }
  public func makeMemoryBudget() -> MemoryBudget   // ProcessInfo.physicalMemory + MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize
  ```
- Behaviour:
  - Window: sidebar (search field, New Chat, chat list newest first, delete via context menu) + chat column; a top
    bar with the model picker and a model-settings button.
  - Model picker lists `models` with a `FitBadge` ("Fits", "Needs higher GPU limit", "Too big", "Offline").
    Selecting "Needs higher GPU limit" opens a sheet explaining the limit with the exact command
    `sudo sysctl iogpu.wired_limit_mb=<requiredMB>` and a Copy button; the app never runs it. "Too big" and "Offline"
    rows are disabled with the reason.
  - Mid-chat switching: `select(model:)` keeps the chat; the next reply uses the new model and the full history is
    re-rendered with its template. Each `assistantText` stores its `modelName`.
  - Engine crash: `ChatSession` calls `log.failReply("The engine stopped: <reason>. Send again to restart it.")`.
  - Template fallback (`LoadResult.chatTemplateFallback`): one info notice in the chat ("This model's chat format
    isn't recognised; using a generic one.").
  - Launch: `main.swift` builds the dependencies (`EngineLocator`, `ModelCatalog(roots: .standard(home:))`, stores
    under `BismuthPaths`), opens a 1100×750 window titled "Bismuth", reloads `lastModelID` if still present and fits.
  - Frame timing: copy `../Alloy/Sources/AlloyKit/FrameTimingRecorder.swift` into `Support/`, env vars renamed to
    `BISMUTH_FRAME_TIMING` / `BISMUTH_DATA_DIR`; install it in `main.swift`.

- [ ] **Step 1: Write failing tests** (fake engine, temp stores, temp catalog roots):
  `sendStreamsReplyAndSaves` (record on disk contains the reply), `crashShowsNoticeAndNextSendRecovers`
  (`crashAfter: 2`), `switchModelKeepsHistory` (second reply's `modelName` differs, earlier blocks unchanged),
  `searchFiltersSidebar`, `offlineModelRowIsDisabled`, `tooBigModelRowIsDisabled`, `raiseLimitSheetShowsCommand`
  (text contains `iogpu.wired_limit_mb=`), `templateFallbackShowsNotice`, `relaunchRestoresLastModel`,
  `settingsChangeAppliesOnNextLoad` (change context length and KV type in `ModelSettingsView` → next `model.load`
  params carry them; the fit badge updates), `systemPromptIsSentFirst`.
- [ ] **Step 2:** Run — FAIL. **Step 3:** Implement. **Step 4:** Run `swift test` — all PASS; lint 0.
- [ ] **Step 5:** Commit `feat(app): sidebar, model picker with fit check, settings, sessions`.

---

### Task 11: App bundle

**Files:**
- Create: `scripts/bundle-macos.sh` (adapted from `../Alloy/scripts/bundle-macos.sh`), `Packaging/macOS/Bismuth.entitlements`
- Modify: `Packaging/macOS/Info.plist` (bundle id `dev.bismuth.Bismuth`, `LSMinimumSystemVersion` 14.0)
- Test: `Tests/BismuthCoreTests/BundleScriptTests.swift`

**Interfaces:**
- Produces: `scripts/bundle-macos.sh [--version X.Y.Z] [--build N]` → `build/Bismuth.app` with
  `Contents/MacOS/Bismuth`, `Contents/Helpers/bismuth-engine`, `Contents/Frameworks/llama.framework`,
  `Contents/Resources/*.bundle`. Helper rpath: `@executable_path/../Frameworks`. Strip absolute build rpaths.
  Signing inside-out without `--deep` (framework, helper, app); identity from `BISMUTH_SIGN_IDENTITY`
  (`--options runtime --timestamp`), else ad hoc. No Sparkle in stage 1.

- [ ] **Step 1: Write failing test** `bundleHasHelperAndFramework` (gated `BISMUTH_BUNDLE=1`): runs the script, then
  asserts the three paths exist, `otool -l` on the helper lists the rpath `@executable_path/../Frameworks`, no rpath
  under `/Users`, and `codesign --verify --strict build/Bismuth.app` exits 0.
- [ ] **Step 2:** Run — FAIL. **Step 3:** Write the script. **Step 4:** Run — PASS.
- [ ] **Step 5:** Launch `build/Bismuth.app` with `BISMUTH_DATA_DIR` set to a scratch dir, load the Nemotron model,
  send one message, confirm a streamed reply, quit, confirm no `bismuth-engine` process remains (check by PID).
  Delete the scratch dir.
- [ ] **Step 6:** Commit `build: app bundle with engine helper and llama framework`.

---

### Task 12: Performance harness and the LM Studio bar

**Files:**
- Create: `Sources/bismuth-bench/{main,BenchRunner,LMStudioReference}.swift`, `Bench/results/README-perf-history.md`
- Test: `Tests/BismuthCoreTests/BenchFormatTests.swift`

**Interfaces:**
- Produces: `bismuth-bench run --model <path> [--ctx 4096] [--prompt-tokens 512] [--gen-tokens 128] [--reps 5] [--lmstudio]`
  - Bismuth side: spawns `bismuth-engine` through `EngineClient` (same path as the app), measures load ms,
    TTFT ms, generation tokens/s, prompt tokens/s, and the helper's peak resident memory (`proc_pid_rusage`
    `ri_phys_footprint`, sampled every 100 ms). Reports median and [min, max] over reps; seed fixed; temperature 0.
  - `--lmstudio`: same prompt and settings through `~/.lmstudio/bin/lms` (`lms load <file> -c <ctx> --gpu max -y`,
    then `POST http://localhost:1234/api/v0/chat/completions`, non-streaming) and reads `stats.time_to_first_token`
    and `stats.tokens_per_second`; unloads afterwards. If the server is not running, start it with
    `lms server start` and stop it after (only if the bench started it).
  - Appends one line per run to `Bench/results/perf-history.jsonl` (git-ignored), Alloy's format:
    `{"date","scenario":"gguf-chat-<model short name>","run","bismuth":<short sha>,"metalui":<short sha>,"load":<1-min load avg>,"unit":"ms, tok/s, MB","metrics":{...},"note"}`.
  - Prints a verdict line: `PASS` when Bismuth's median TTFT ≤ LM Studio's and median tokens/s ≥ LM Studio's, else
    `FAIL` with both numbers.
- Frame check: run the bundled app with `BISMUTH_FRAME_TIMING=1`, stream a ~2,000-token reply, and read the dump:
  the bar is no frame whose build+encode exceeds one display refresh interval while streaming.

- [ ] **Step 1: Write failing `BenchFormatTests`:** `historyLineHasRequiredKeys`, `verdictPassWhenFasterOrEqual`,
  `verdictFailWhenSlowerOnEitherMetric`, `medianAndRange`.
- [ ] **Step 2:** Run — FAIL. **Step 3:** Implement. **Step 4:** Run — PASS.
- [ ] **Step 5:** On a quiet machine (check `uptime` load < 2; no other model apps running), run
  `bismuth-bench run --model <Nemotron 4B> --lmstudio` and `--model <Qwen3.6-35B-A3B> --lmstudio`. Record both lines.
- [ ] **Step 6:** Run the frame check. Delete the frame dump after reading it.
- [ ] **Step 7:** If either verdict is FAIL or frames drop, stop and report the numbers; do not tune blindly (the
  orchestrator decides the fix). If PASS, commit `perf: bench harness; stage 1 meets the LM Studio bar` with the
  numbers in the body.

---

### Task 13: Hands-on pass and stage close

- [ ] **Step 1:** Rebuild the bundle; with real stores, walk through: launch, pick each discovered model (check the
  fit badges against `lms load --estimate-only` for the same file and context — within 15%), chat with thinking on
  and off, collapse/expand thinking, stop mid-reply, edit a message, rerun, switch models mid-chat, search history,
  quit and relaunch (last model restored), and (if possible) unplug PhoneCAP to see offline handling.
- [ ] **Step 2:** File every issue found as a task in `docs/stage-1-followups.md`; fix blockers through new tasks.
- [ ] **Step 3:** `swift test` all green, `swiftlint lint --strict` 0, delete scratch builds/dumps.
- [ ] **Step 4:** Commit `docs: stage 1 hands-on notes`.
