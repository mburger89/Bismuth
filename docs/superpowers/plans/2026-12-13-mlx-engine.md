# MLX Engine Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** MLX-format models (a folder with `config.json`, `*.safetensors` and a tokenizer) from the Hugging Face cache and LM Studio show up in Bismuth's picker beside GGUF models. Chat, Stop, thinking, tool calls and the local server work with them through a second helper process, `bismuth-engine-mlx`.

**Architecture:**
- **A second helper.** `bismuth-engine-mlx` speaks the existing `EngineWire` JSON-RPC over stdio, exactly as `bismuth-engine` does. Only it links MLX.
- **Shared engine code.** Code both helpers need moves into a new target, `BismuthEngineCommon`, which links neither llama.cpp nor MLX:
  - Jinja prompt rendering (`PromptRenderer`) and `ToolFormatDetector`;
  - the stdio host, cancel flags and token forwarding;
  - `UTF8Assembler`.
- **GGUF stays where it is.** `BismuthEngine.PromptBuilder` becomes a thin wrapper that plugs llama.cpp's legacy template path into `PromptRenderer`, so GGUF prompts are byte-identical.
- **The app.** `ModelCatalog` learns MLX folders. `ModelEntry` gains a `format`. `EngineClient` can swap its executable. `AppModel.performLoad` picks the helper for the model's format, so the app runs at most one helper at a time. Nothing above the engine boundary (chat, tool loop, server) changes.

**Tech Stack:**
- Swift 6 and SwiftPM (`swift build`), macOS 14+, arm64, Xcode 27 with the Metal toolchain.
- `mlx-swift` 0.33.x and `mlx-swift-lm` 3.33.x (`MLX`, `MLXLLM`, `MLXVLM`, `MLXLMCommon`).
- `swift-transformers` ≥ 1.3.0 (`Tokenizers`) and `swift-jinja` 3.3+.
- Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-13-mlx-engine-design.md`, binding, including "Calls made after the builder check". Research: `docs/superpowers/specs/2026-12-13-mlx-engine-research.md`. Read-only reference for mlx-swift-lm usage: `~/Developer/Plexus` (`Package.swift`, `Sources/PlexusLLM/FolderTokenizerLoader.swift`, `Sources/PlexusLLM/ModelManager+LLM.swift`). The library sources are in `~/Developer/Plexus/.build/checkouts/mlx-swift-lm` and `.../mlx-swift`. Never write anywhere under Plexus.

**Base:** branch `feat/mlx` at `edc29c6`, worktree `~/Developer/worktrees/bismuth/mlx`.

## Global Constraints

**Linking**
- Only `BismuthEngineMLX` and `bismuth-engine-mlx` (and their test target) link MLX, mlx-swift-lm or swift-transformers.
- The app (`Bismuth`, `BismuthKit`), `BismuthCore`, `BismuthEngine`/`bismuth-engine`, `bismuth-cli` and `bismuth-bench` link nothing new.
- `BismuthEngineCommon` links `BismuthCore` and `Jinja` only.
- Never MLX and llama.cpp in one process.

**Behaviour**
- GGUF behaviour does not change:
  - every existing test stays green unchanged, apart from added `import BismuthEngineCommon` lines where moved types are used;
  - GGUF prompts are byte-identical;
  - `NoContentSteeringTests` stays green.
- No new prompt text. The MLX helper adds no words to prompts: it renders with the same `PromptRenderer` as GGUF (CLAUDE.md rule).
- Wire protocol unchanged: no new methods and no new fields. `HelloResult.llamaBuild` carries `"mlx-swift-lm 3.33"` for the MLX helper; the field name is historical.
- The MLX helper's error codes are the GGUF helper's:
  - `-32001` no model loaded;
  - `-32002` a generation is already running;
  - `-32003` generate failed, or images on a text-only model (`"This model can't see images."`);
  - `-32602` bad params;
  - `-32000` load failed.
- Stderr diagnostics never include prompts or replies. The prefix is `bismuth-engine-mlx: `.

**Packages and build**
- Package pins:
  - `mlx-swift` `.upToNextMinor(from: "0.33.0")`;
  - `mlx-swift-lm` `.upToNextMinor(from: "3.33.0")`;
  - `swift-transformers` `from: "1.3.0"`.
- `swift-tools-version` stays `6.1` unless the resolver refuses it.
- Builds with plain `swift build` (no xcodebuild). The first build compiles MLX and takes several minutes.
- `scripts/bundle-macos.sh` ships `Contents/Helpers/bismuth-engine-mlx` and `Contents/Resources/mlx-swift_Cmlx.bundle` (holding `default.metallib`), and exits non-zero when either is missing.

**Tests**
- No network. Temp dirs under `/private` + `NSTemporaryDirectory()`, removed afterwards. `MemorySecretStore` or `TestSecretStore` only, never the Keychain.
- Unit tests never run an MLX GPU op inside the test process. The metallib check runs the built helper as a subprocess (`--self-test`).
- The real model runs only in gated live tests. Each needs all three of:
  - `BISMUTH_LIVE=1`;
  - the model path from `BISMUTH_LIVE_MLX_MODEL`;
  - the controller's go, given only on request, and the shared GPU lock, taken in the same shell invocation as the test run:

  ```bash
  touch $GPU_LOCK_DIR/gpu.lock.wait-bismuth
  until mkdir $GPU_LOCK_DIR/gpu.lock 2>/dev/null; do sleep 15; done
  trap 'rmdir $GPU_LOCK_DIR/gpu.lock' EXIT
  MLX_MODEL="$HOME/.cache/huggingface/hub/models--mlx-community--Qwen3.5-4B-MLX-4bit/snapshots/$(cat "$HOME/.cache/huggingface/hub/models--mlx-community--Qwen3.5-4B-MLX-4bit/refs/main")"
  BISMUTH_LIVE=1 BISMUTH_LIVE_MLX_MODEL="$MLX_MODEL" swift test --no-parallel --filter <Suite>
  ```
- `~/.cache/huggingface/hub` is a symlink to an external drive. It, LM Studio's library and Ollama's are read-only: never write, delete or download there. Tests read real model folders only in live tests. Every other test builds fixture folders in temp dirs.

**Process and git hygiene**
- Never `pkill` or `killall`. Kill only PIDs your own work started, and leave nothing running.
- Delete scratch output (traces, logs, `build/bundle-scratch`, `build/Bismuth.app`) once read.
- Before a performance run, check `ps` for orphaned scratchpad loops.
- Every commit message ends with the trailer lines the controller gives (currently `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` and a `Claude-Session:` link).
- Never commit `.superpowers/` or `Bench/results/`.

**Access**
- Moved shared types use `package` access, which all targets and test targets in this package can see.
- Do not widen anything to `public` unless a helper executable needs it.

## Review Focus

1. **A half-downloaded Hugging Face model.** A snapshot can have a dangling `model.safetensors` symlink, or a `model.safetensors.index.json` naming a shard that is not there.
   - Expected: it is listed but unavailable, with "Missing weight file <name>". Never chosen, never sent to the helper, never a crash.
   - Tests: Task 2, `missingShardIsUnavailable` and `danglingWeightSymlinkIsUnavailable`.
2. **Switching formats while something is running.** Two cases: picking a GGUF model while an MLX reply streams, and sending again after the MLX helper crashed.
   - Expected: the reply stops ("Stopped."), the old helper's process is gone, the right helper runs. After a crash, the MLX helper (not the GGUF one) respawns.
   - Tests: Task 5, `pickingGGUFDuringMLXReplyStopsItAndSwaps` and `mlxHelperCrashRespawnsMLXHelper`.
3. **A prompt at or over the context limit on MLX.**
   - Expected: `contextFull` with zero generated tokens and no decode, exactly as llama.cpp, so compaction takes over. A reply that reaches the limit stops with `contextFull` at exactly `contextLength` total tokens.
   - Tests: Task 4, `promptAtContextLimitReturnsContextFullWithoutDecoding` and `replyStopsWithContextFullAtLimit`.
4. **Multi-byte text split across tokens.** This covers emoji, CJK and byte-level BPE pieces, plus SentencePiece-style leading spaces.
   - Expected: the streamed text never contains U+FFFD, never loses a space, and joins to exactly the full decode.
   - Tests: Task 4, `splitMultibyteCharacterIsHeldBack` and `streamedTextEqualsFullDecode`.
5. **A build or bundle without the MLX helper or its metallib.**
   - Expected: MLX models are listed but disabled, with "Needs Bismuth's MLX engine, which this build doesn't include.", and GGUF works as before. The bundle script fails loudly without the metallib.
   - Tests: Task 5, `mlxModelWithoutMLXHelperIsDisabled`; Task 3, the bundle test's self-test assertion.

---

### Task 1: `BismuthEngineCommon`, the shared engine code

Move the code both helpers need into a target that links neither engine library. GGUF output stays byte-identical, and existing tests pass with at most an added import line.

**Files:**
- Modify: `Package.swift`:
  - add `.target(name: "BismuthEngineCommon", dependencies: ["BismuthCore", .product(name: "Jinja", package: "swift-jinja")])`;
  - `BismuthEngine` depends on `["BismuthCore", "BismuthEngineCommon", "llama"]` (drop `Jinja` if nothing in it imports Jinja any more);
  - add `.testTarget(name: "BismuthEngineCommonTests", dependencies: ["BismuthEngineCommon"])`;
  - add `"BismuthEngineCommon"` to `BismuthEngineTests`' dependencies.
- Create, all moved here:
  - `Sources/BismuthEngineCommon/PromptRenderer.swift`: today's `PromptBuilder` body, renamed, without `import llama`.
  - `Sources/BismuthEngineCommon/ToolFormatDetector.swift`: moved unchanged.
  - `Sources/BismuthEngineCommon/StdioChannel.swift`: moved.
  - `Sources/BismuthEngineCommon/UTF8Assembler.swift`: moved.
- Create `Sources/BismuthEngineCommon/EngineHost.swift`, which holds:
  - `OneShotGate` and `CancelFlags`, moved from `EngineServer.swift`;
  - `EngineBackend`, `EngineHost`, `TokenForwarder` and `EngineReply`;
  - the `Duration.seconds` extension, moved from `LlamaGeneration.swift`.
- Create `Sources/BismuthEngine/LlamaChatTemplate.swift`: the `apply` function moved out of `PromptBuilder`.
- Modify `Sources/BismuthEngine/PromptBuilder.swift`: replace it with the wrapper.
- Modify `Sources/BismuthEngine/EngineServer.swift`: use `EngineHost`, `TokenForwarder` and `EngineReply`, and drop the moved types.
- Modify `Sources/BismuthEngine/LlamaGeneration.swift`: drop the `Duration` extension and `import BismuthEngineCommon`.
- Delete:
  - `Sources/BismuthEngine/ToolFormatDetector.swift`;
  - `Sources/BismuthEngine/StdioChannel.swift`;
  - `Sources/BismuthEngine/UTF8Assembler.swift`.
- Modify tests: add `import BismuthEngineCommon` only where the compiler asks for it: `CancelFlagsTests.swift`, `PromptBuilderTests.swift` (`UTF8AssemblerTests`), `LiveCardTests.swift` (`.seconds`), and any other file that fails to compile. No other test edits.
- Test: `Tests/BismuthEngineCommonTests/PromptRendererTests.swift`.

**Interfaces:**
- Produces (all `package` unless marked):

```swift
// PromptRenderer.swift
package typealias LegacyTemplateRender = @Sendable (_ template: String, _ messages: [WireMessage]) -> String?
package struct PromptRenderer {
    package enum CardPlacement: Equatable { case ownMessage, appendedToLast }
    /// `legacyRender` is tried when Jinja cannot render (GGUF passes llama_chat_apply_template); nil goes straight to ChatML.
    package init(template: String?, bosToken: String = "", eosToken: String = "",
                 strftimeNow: (@Sendable (String) -> String)? = nil, legacyRender: LegacyTemplateRender? = nil)
    package var toolFormat: ToolFormat { get }
    package var cardPlacement: CardPlacement { get }
    package func probe() -> (usedFallback: Bool, toolFormat: ToolFormat, opensThinking: Bool)
    package func render(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, card: String?) -> (prompt: String, usedFallback: Bool, cardSuffix: String?)
    package func render(_ messages: [WireMessage], tools: [ToolSpec]? = nil, thinking: Bool) -> (prompt: String, usedFallback: Bool)
    package func renderJinja(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, addGenerationPrompt: Bool) -> String?
    package func stablePrefix(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, card: String) -> String?
    package static func insertingMarkers(_ messages: [WireMessage], marker: String) -> [WireMessage]
    // withToolText, toolPrompt, chatML: same signatures as today, `package static`.
}
package enum ToolFormatDetector { package static func detect(template: String?) -> ToolFormat }

// EngineHost.swift
package protocol EngineBackend: Actor {
    nonisolated func requestCancel(_ id: String)
    nonisolated func registerPending(_ id: String)
    func handle(_ method: String, _ params: JSONValue?, connection: JSONRPCConnection) async -> Result<JSONValue, JSONRPCError>
    func shutdown() async
}
package enum EngineHost {
    /// Today's EngineServer.run body: stdout kept for RPC (dup/dup2), StdioChannel, JSONRPCConnection (10 s request timeout),
    /// the cancel notification and registerPending wiring, shutdown on stdin EOF, then _exit(0).
    package static func run(_ backend: some EngineBackend) async -> Never
}
package enum TokenForwarder {
    /// The sink the generation thread yields pieces into, and the task that sends each as a `chat.token` notification,
    /// in order (today's `forwarder` block in EngineState.generate). Finish the sink, then await `done` before replying.
    package static func start(requestID: String, connection: JSONRPCConnection)
        -> (sink: AsyncStream<String>.Continuation, done: Task<Void, Never>)
}
package enum EngineReply {
    package static let badParams: JSONRPCError                 // code -32602, "bad params"
    package static func encode(_ value: some Encodable) -> JSONValue
    package static func decode<T: Decodable>(_ value: JSONValue?) -> T?
    package static func residentBytes() -> UInt64
    package static func imagePaths(in messages: [WireMessage]) -> [String]
    package static func imageError(for messages: [WireMessage], canSeeImages: Bool) -> String?
    package static func diagnostic(_ line: String, prefix: String)   // writes "<prefix>: <line>\n" to stderr
}
// CancelFlags, OneShotGate, StdioChannel, UTF8Assembler: today's API, `package`.
// extension Duration { package var seconds: Double }
```

- `BismuthEngine` keeps its public surface.
  - `public struct PromptBuilder` has today's initializer and members.
  - It holds a `PromptRenderer` built with `legacyRender: LlamaChatTemplate.apply` and forwards every member.
  - It has `typealias CardPlacement = PromptRenderer.CardPlacement`.
  - `EngineState.imageError` and `EngineState.imagePaths` stay, forwarding to `EngineReply`, because `VisionPromptTests` calls them.
  - `enum LlamaChatTemplate { static func apply(_ template: String, _ messages: [WireMessage]) -> String? }` holds the two-pass `llama_chat_apply_template` code, moved verbatim.

- [ ] **Step 1: Write the failing tests** in `Tests/BismuthEngineCommonTests/PromptRendererTests.swift`:

```swift
import BismuthCore
import BismuthEngineCommon
import Testing

@Suite struct PromptRendererTests {
    static let messages = [WireMessage(role: "system", content: "Be brief."), WireMessage(role: "user", content: "Hi")]

    @Test func unparseableTemplateWithoutLegacyFallsBackToChatML() {
        let (prompt, fallback) = PromptRenderer(template: "no known markers {% for %}").render(Self.messages, thinking: true)
        #expect(fallback)
        #expect(prompt == "<|im_start|>system\nBe brief.<|im_end|>\n<|im_start|>user\nHi<|im_end|>\n<|im_start|>assistant\n")
    }

    @Test func legacyHookRendersWhenJinjaCannot() {
        let r = PromptRenderer(template: "{% for %}", legacyRender: { template, messages in "L:\(template.count):\(messages.count)" })
        let (prompt, fallback) = r.render(Self.messages, thinking: true)
        #expect(prompt == "L:9:2")
        #expect(!fallback)
    }

    @Test func jinjaTemplateIgnoresLegacyHook() {
        let template = "{% for m in messages %}[{{ m.role }}]{{ m.content }}{% endfor %}"
        let r = PromptRenderer(template: template, legacyRender: { _, _ in "never" })
        #expect(r.render(Self.messages, thinking: true).prompt == "[system]Be brief.[user]Hi")
    }

    @Test func detectorStillSeesQwenXML() {
        #expect(ToolFormatDetector.detect(template: "<function=x><parameter=y>") == .qwenXML)
    }
}
```

- [ ] **Step 2: Run them to see them fail.** `swift build --target BismuthEngineCommonTests 2>&1 | tail -5`. Expected: FAIL, because `BismuthEngineCommon` does not exist.

- [ ] **Step 3: Implement the move**, following the Files and Interfaces above.
  - `PromptRenderer.render` calls `legacyRender?(template, plain)` where `PromptBuilder` called `Self.apply(template, plain)`. Nothing else in the rendering changes.
  - `EngineServer.run()` becomes `await EngineHost.run(EngineState())`, and `EngineState` conforms to `EngineBackend`.
  - `EngineState.generate` uses `TokenForwarder.start` in place of its inline forwarder.
  - Diagnostics keep the `bismuth-engine` prefix.

- [ ] **Step 4: Run the tests and see them pass.**
  - Run: `swift build 2>&1 | tail -3 && swift test --filter 'BismuthEngineCommonTests|BismuthEngineTests' 2>&1 | tail -5`
  - Expected: build succeeds, and every test passes (live ones skip).
  - Then run `git diff --stat edc29c6 -- Tests/`. Expected: only added `import BismuthEngineCommon` lines.

- [ ] **Step 5: Check the full suite.** Run `swift test 2>&1 | tail -5`. Expected: every test passes, `NoContentSteeringTests` included.

- [ ] **Step 6: Commit.** `git add Package.swift Sources/BismuthEngineCommon Sources/BismuthEngine Tests/BismuthEngineCommonTests Tests/BismuthEngineTests && git commit -m "refactor(engine): shared engine code in BismuthEngineCommon, GGUF unchanged"` with the trailers.

---

### Task 2: MLX models in the catalog

The catalog finds MLX folders in LM Studio's library, in extra folders and in the Hugging Face cache. Each entry carries `format: .mlx`, and the fit check reads `config.json`. App-side, no MLX link.

**Files:**
- Create: `Sources/BismuthCore/Models/MLXFolder.swift`.
- Modify `Sources/BismuthCore/Models/ModelEntry.swift`:
  - add `ModelFormat`, `ModelSource.huggingFace` and `ModelEntry.format`;
  - add a custom `init(from:)` that defaults `format` to `.gguf`.
- Modify `Sources/BismuthCore/Models/ModelCatalog.swift`:
  - add `ModelRoots.huggingFace`;
  - detect MLX folders in `scanGGUFTree`;
  - add `scanHuggingFace`;
  - handle offline and failed roots for `.huggingFace`.
- Modify `Sources/BismuthCore/Models/FitEstimator.swift`: add `estimateMLX`.
- Modify `Sources/BismuthCore/Serve/ServeModelNames.swift`: add the suffix for `.huggingFace`.
- Modify any other exhaustive `switch` over `ModelSource` the compiler flags. `MCPImport` switches over its own enum, not this one.
- Test:
  - `Tests/BismuthCoreTests/Models/MLXFixture.swift` (fixture writer);
  - `Tests/BismuthCoreTests/Models/MLXFolderTests.swift`;
  - `Tests/BismuthCoreTests/Models/MLXCatalogTests.swift`;
  - additions to `FitEstimatorTests.swift` and to the existing serve-names tests.

**Interfaces:**
- Produces:

```swift
public enum ModelFormat: String, Codable, Sendable { case gguf, mlx }
// ModelSource gains `huggingFace`. ModelEntry gains `public var format: ModelFormat` (init parameter `format: ModelFormat = .gguf`,
// last). For an MLX entry `fileURL` is the model folder: the snapshot folder in the HF cache, the folder itself in LM Studio.
// It is the root URL the design asks for, and `LoadParams.path` sends it unchanged.

public struct MLXFolderInfo: Sendable, Equatable {
    public var modelType: String          // config.json top-level model_type
    public var info: GGUFInfo             // the fit and settings facts, in the shape the app already reads
    public var chatTemplate: String?
    public var bosToken: String           // "" when none
    public var eosToken: String           // "" when none
    public var missingWeights: String?    // "Missing weight file <name>"
}
public enum MLXFolder {
    /// The model_types mlx-swift-lm 3.33 can load (LLMTypeRegistry ∪ VLMTypeRegistry keys), copied from
    /// Libraries/MLXLLM/LLMModelFactory.swift and Libraries/MLXVLM/VLMModelFactory.swift in the Plexus checkout. Task 3's test keeps it honest.
    public static let supportedModelTypes: Set<String>
    /// nil unless `folder` is an MLX model folder Bismuth can run. Follows symlinks.
    public static func read(_ folder: URL) -> MLXFolderInfo?
}
public struct ModelRoots { public var huggingFace: URL?  /* init param after `ollama`, default nil */ }
// ModelRoots.standard(home:) sets huggingFace = home/.cache/huggingface/hub. `searchedFolders` includes it.
public static func estimateMLX(_ info: GGUFInfo, contextLength: Int) -> MemoryEstimate   // in FitEstimator
```

- **`MLXFolder.read` rules.** Facts come from `config.json`'s `text_config` when present, else from the top level.
  - **It is a model folder when:**
    - `config.json` parses;
    - its `model_type` is a string in `supportedModelTypes`;
    - `tokenizer.json` exists;
    - at least one `*.safetensors` name is in the folder (a dangling link counts as missing, not absent).
  - **`info` fields:**
    - `architecture` = top-level `model_type`;
    - `name` = nil;
    - `blockCount` = `num_hidden_layers`;
    - `embeddingLength` = `hidden_size`;
    - `headCount` = `num_attention_heads`;
    - `keyLength` and `valueLength` = `head_dim`, else `hidden_size / num_attention_heads`;
    - `expertCount` = `num_experts` ?? `num_local_experts` ?? `n_routed_experts`;
    - `expertUsedCount` = `num_experts_per_tok`;
    - `chatTemplate` = the template;
    - `fileSize` = the sum of every `*.safetensors` size (`stat`, following symlinks);
    - `fileType` = nil.
  - **`contextLength`** = `max_position_embeddings`, else `tokenizer_config.json`'s `model_max_length` when below 10,000,000, else 8192.
  - **`headCountKV`** has one entry per layer:
    - with `layer_types`: `num_key_value_heads` for `"full_attention"`, else 0;
    - else with `full_attention_interval` n: layer i gets `num_key_value_heads` when `(i + 1) % n == 0`, else 0;
    - else every layer gets `num_key_value_heads ?? num_attention_heads`.
  - **The template:** `chat_template.jinja`, else `tokenizer_config.json`'s `chat_template`. When that is an array of `{name, template}`, take the one named `"default"`, else the first.
  - **BOS and EOS:** `tokenizer_config.json`'s `bos_token` and `eos_token`, each a string, an object with `"content"`, or null (null gives `""`).
  - **`missingWeights`:** when `model.safetensors.index.json` lists a `weight_map` file that does not stat, the alphabetically first such file. Otherwise, when no `*.safetensors` file stats, the first dangling name. Otherwise nil.

- **Catalog rules:**
  - **Tree roots** (LM Studio, Hermes, extra folders). When the walker meets a file named `config.json` and `MLXFolder.read(folder)` succeeds, add an entry:
    - `id`: the existing `id(Location(relative: <folder relative path>, absolute: folder.path))` closure, so LM Studio gives `lmStudio:<publisher>/<repo>`;
    - `displayName`: the folder name;
    - `fileURL`: the folder;
    - `info`: `info.info`;
    - `modifiedAt`: `config.json`'s modification date;
    - `unavailableReason`: `missingWeights`;
    - `format`: `.mlx`.
    MLX entries never get `attachProjector`, so `projectorURL` and `knownVisionModel` stay nil. GGUF files in the same tree are listed as today.
  - **Hugging Face root.** For each `models--<org>--<repo>` directory under `realURL(root)`:
    - the snapshot is `snapshots/<contents of refs/main, trimmed>` when that directory exists, else the snapshot directory with the newest modification date;
    - when `MLXFolder.read(snapshot)` succeeds, the entry has `id` `"hf:<org>/<repo>"` (no org: `"hf:<repo>"`; split the name after `models--` at the first `--`), `displayName` `<repo>`, `source` `.huggingFace`, `fileURL` the snapshot folder, and `format` `.mlx`;
    - non-MLX repos, GGUF ones included, are not listed in v1.
  - **Offline.** `.huggingFace` gets the same treatment as `.lmStudio`, with the failed-root key `"huggingFace"`. An entry stays listed offline while its root is unreachable or failed.
  - **Serve names.** `ServeModelNames.suffix(.huggingFace)` is `"hf"`.
  - **Fit.** `estimateMLX(info, contextLength:)` is `estimate(info, contextLength: contextLength, kvCache: .f16)` with `slackBytes` raised by `(weightsBytes + kvBytes) / 10`, the 10 % recurrent-state headroom.

- [ ] **Step 1: Write the fixture writer** `MLXFixture` in `Tests/BismuthCoreTests/Models/MLXFixture.swift`:

```swift
enum MLXFixture {
    /// A model folder: config.json from `config`, tokenizer.json ("{}"), tokenizer_config.json from `tokenizer`, and each
    /// weight as a sparse file of that size (FileHandle.truncate, as GGUFWriter does).
    static func writeFolder(_ folder: URL, config: [String: Any], tokenizer: [String: Any] = ["eos_token": "<|im_end|>"],
                            template: String? = "{{ messages }}", weights: [String: Int64] = ["model.safetensors": 1_000_000]) throws
    /// An HF cache repo: blobs/<n>, snapshots/<hash>/<file> as relative symlinks into blobs, refs/main = `main` when given.
    static func writeHFRepo(root: URL, org: String, repo: String, snapshots: [String], main: String?,
                            config: [String: Any], weights: [String: Int64] = ["model.safetensors": 1_000_000]) throws
    /// Qwen3.5-4B's shape: model_type qwen3_5, text_config qwen3_5_text, 32 layers (3 linear + 1 full, ×8), 4 KV heads,
    /// head_dim 256, hidden 2560, 16 heads, max_position_embeddings 262144.
    static let qwen35Config: [String: Any]
}
```

- [ ] **Step 2: Write the failing tests.**
  - **`MLXFolderTests`:**
    - `readsQwen35StyleConfig`. Use `qwen35Config` with weights `["model.safetensors": 2_900_000_000]` and tokenizer `["eos_token": "<|im_end|>", "bos_token": NSNull()]`. Expect:
      - `info.architecture == "qwen3_5"`, `info.blockCount == 32`;
      - `info.headCountKV.count == 32` and `info.headCountKV.filter { $0 > 0 } == Array(repeating: 4, count: 8)`;
      - `info.keyLength == 256`, `info.contextLength == 262_144`, `info.fileSize == 2_900_000_000`;
      - `chatTemplate == "{{ messages }}"`, `eosToken == "<|im_end|>"`, `bosToken == ""`, `missingWeights == nil`.
    - `fullAttentionIntervalWithoutLayerTypes`: 8 layers, interval 4, `num_key_value_heads` 2 gives `headCountKV == [0,0,0,2,0,0,0,2]`.
    - `plainConfigCountsEveryLayer`: `model_type` `"llama"`, 4 layers, 8 KV heads, no `head_dim`, hidden 4096, 32 heads. Expect `headCountKV == [8,8,8,8]` and `keyLength == 128`.
    - `templateFromTokenizerConfigWhenNoJinjaFile`: string form, then array form `[{"name":"tool_use","template":"A"},{"name":"default","template":"B"}]` gives `"B"`.
    - `bosAndEosAsObjects`: `{"content":"<s>"}` gives `"<s>"`.
    - `contextFallsBackToModelMaxLengthThen8192`.
    - `unsupportedModelTypeIsNotAModel` (`"not_a_model"` gives nil), `noSafetensorsIsNotAModel`, `noTokenizerIsNotAModel`.
    - `missingShardIsUnavailable`: the index lists `model-00001-of-00002.safetensors` and `model-00002-of-00002.safetensors`, and only the first exists. Expect `missingWeights == "Missing weight file model-00002-of-00002.safetensors"`.
    - `danglingWeightSymlinkIsUnavailable`: `model.safetensors` is a symlink to a missing blob. Expect `missingWeights == "Missing weight file model.safetensors"`.
    - `weightsSizeFollowsSymlinks`: the blob is 5,000,000 bytes, so `info.fileSize == 5_000_000`.
  - **`MLXCatalogTests`** (catalog over temp roots; cache file in temp):
    - `huggingFaceListsTheRefsMainSnapshot`: two snapshots; `refs/main` names the older one, and the newer one has a different weight size. Expect:
      - one entry, `id == "hf:mlx-community/Qwen3.5-4B-MLX-4bit"`, `displayName == "Qwen3.5-4B-MLX-4bit"`;
      - `source == .huggingFace`, `format == .mlx`;
      - `fileURL.lastPathComponent` is the refs/main hash, and `info?.fileSize` is the older snapshot's.
    - `huggingFaceWithoutRefsUsesNewestSnapshot`.
    - `huggingFaceGGUFRepoIsNotListed`: a snapshot holding only `x.gguf` gives no entries.
    - `lmStudioMLXFolderIsListed`: `lmStudio/mlx-community/Foo-MLX-4bit/` gives `id == "lmStudio:mlx-community/Foo-MLX-4bit"`, `format == .mlx`, `projectorURL == nil`, `knownVisionModel == nil`.
    - `extraFolderListsMLXAndGGUFSideBySide`: one GGUF (`GGUFFixture`) and one MLX folder give 2 entries with the right formats.
    - `unmountedHuggingFaceRootKeepsEntryOffline`: scan, delete the HF root, scan again. Expect the same id with `isOffline`.
    - `oldCacheWithoutFormatDecodesAsGGUF`: encode an entry, delete the `"format"` key from the JSON, decode. Expect `format == .gguf`.
    - `standardRootsIncludeHuggingFaceCache`: `ModelRoots.standard(home: h).huggingFace == h/.cache/huggingface/hub`.
  - **`FitEstimatorTests`:** `mlxEstimateAddsTenPercentHeadroom`. Expect `estimateMLX(i, contextLength: 8192).slackBytes == estimate(i, contextLength: 8192, kvCache: .f16).slackBytes + (e.weightsBytes + e.kvBytes) / 10`, and the KV bytes equal 8 layers × 4 heads × (256 + 256) × 8192 × 2.
  - **Serve names test:** `huggingFaceClashGetsHFSuffix`. Same display name from `.lmStudio` and `.huggingFace` gives slugs ending `-lmstudio` and `-hf`.

- [ ] **Step 3: Run them to see them fail.** `swift test --filter 'MLXFolderTests|MLXCatalogTests|FitEstimatorTests|ServeModelNames' 2>&1 | tail -5`. Expected: compile failure on the missing types.

- [ ] **Step 4: Implement** to the rules above.
  - `supportedModelTypes` lists every key in the two registries' `creators:` literals and every `registerModelType` call in `LLMModelFactory.swift` and `VLMModelFactory.swift` of the Plexus checkout.
  - Keep `MLXFolder` free of any MLX import.

- [ ] **Step 5: Run the tests and see them pass.** Run the same command, then `swift test --filter BismuthCoreTests 2>&1 | tail -3`. Expected: all pass.

- [ ] **Step 6: Commit.** `feat(models): MLX folders from LM Studio and the Hugging Face cache in the catalog`.

---

### Task 3: The MLX helper (load, unload, self-test), package pins and the bundle

`bismuth-engine-mlx` answers hello, load, unload and status over `EngineWire`, and proves its metallib with `--self-test`. The app bundle ships it.

**Files:**
- Modify `Package.swift`:
  - the three package pins (Global Constraints);
  - product `.executable(name: "bismuth-engine-mlx", targets: ["bismuth-engine-mlx"])`;
  - `.target(name: "BismuthEngineMLX", dependencies: ["BismuthCore", "BismuthEngineCommon", MLX (mlx-swift), MLXLLM, MLXVLM, MLXLMCommon (mlx-swift-lm), Tokenizers (swift-transformers)])`;
  - `.executableTarget(name: "bismuth-engine-mlx", dependencies: ["BismuthEngineMLX"])`;
  - `.testTarget(name: "BismuthEngineMLXTests", dependencies: ["BismuthEngineMLX"])`.
- Create in `Sources/BismuthEngineMLX/`:
  - `FolderTokenizerLoader.swift`: Plexus's loader and `TokenizerBridge`, copied with a credit comment;
  - `MLXModelLoader.swift`;
  - `MLXMemory.swift`;
  - `MLXSelfTest.swift`;
  - `MLXEngineServer.swift`.
- Create: `Sources/bismuth-engine-mlx/main.swift`.
- Modify `Sources/BismuthCore/Engine/EngineLocator.swift`: add `mlxEngineURL`.
- Modify `scripts/bundle-macos.sh`.
- Modify `Tests/BismuthCoreTests/BundleScriptTests.swift`.
- Test:
  - `Tests/BismuthEngineMLXTests/MLXRegistryTests.swift`;
  - `Tests/BismuthEngineMLXTests/MLXHelperProcessTests.swift`;
  - `Tests/BismuthEngineMLXTests/LiveMLXEngineTests.swift` (gated);
  - `Tests/BismuthCoreTests/Engine/EngineLocatorTests.swift` (or the existing locator tests, if there are some).

**Interfaces:**
- Consumes: `EngineBackend`, `EngineHost.run`, `CancelFlags`, `EngineReply` and `PromptRenderer` (Task 1); `MLXFolder.read` and `MLXFolderInfo` (Task 2).
- Produces:

```swift
// EngineLocator (BismuthCore)
/// Order: env BISMUTH_MLX_ENGINE_PATH, Contents/Helpers/bismuth-engine-mlx, sibling of the main executable. Executable files only.
public static func mlxEngineURL(bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL?

// BismuthEngineMLX
public enum MLXEngineServer { public static func run() async -> Never }   // EngineHost.run(MLXEngineState())
public enum MLXSelfTest {
    /// Evaluates (MLXArray([1, 2, 3]) * 2).sum() on the GPU; true when it is 12. Prints "bismuth-engine-mlx: self-test ok" on success.
    public static func run() -> Bool
}
enum MLXFactoryKind: Equatable { case llm, vlm }
struct MLXLoadedModel: @unchecked Sendable {     // ModelContainer serializes its own access
    let container: ModelContainer
    let folder: MLXFolderInfo
    let renderer: PromptRenderer                 // legacyRender: nil
    let path: String
    let contextLength: Int
    let toolFormat: ToolFormat                   // from renderer.probe()
}
enum MLXModelLoader {
    /// LLM factory when LLMTypeRegistry has the type (Qwen3.5 goes this way), else VLM factory, else nil.
    static func factory(for modelType: String) async -> MLXFactoryKind?
    /// requested > 0: min(requested, trained) (trained 0 = unknown: requested). Otherwise trained, or 8192 when trained is 0.
    static func contextLength(requested: Int, trained: Int) -> Int
    /// Throws "Not an MLX model folder" when MLXFolder.read fails, and "This MLX model type (<t>) isn't supported." when no factory has the type.
    static func load(path: String, requestedContext: Int) async throws -> MLXLoadedModel
}
enum MLXMemory {
    static let cacheLimitBytes = 256 << 20
    /// Memory.memoryLimit = MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize (else physical/2), the same figure
    /// as the app's MemoryBudget.gpuWorkingSetBytes; Memory.cacheLimit = cacheLimitBytes.
    static func configure()
    static func release()          // Memory.clearCache()
}
actor MLXEngineState: EngineBackend   // hello, load, unload, status; generate is added in Task 4
```

- **`main.swift`.** It runs `exit(MLXSelfTest.run() ? 0 : 1)` when `CommandLine.arguments.contains("--self-test")`, else `await MLXEngineServer.run()`.
- **The `MLXEngineState` handlers:**
  - **`hello`:** `HelloResult(protocolVersion: 1, llamaBuild: "mlx-swift-lm 3.33")`.
  - **`load`:** shutdown, then `MLXMemory.configure()`, then load.
    - It ignores `kvCache`, `gpuLayers` and `projectorPath`.
    - It replies `LoadResult(loadMilliseconds:, contextLength: loaded.contextLength, chatTemplateFallback: probe.usedFallback, toolFormat: probe.toolFormat.appFormat, canSeeImages: false, opensThinking: probe.opensThinking)`.
    - On failure it replies `-32000` with the error text.
  - **`unload`:** shutdown, dropping the model, then `MLXMemory.release()`.
  - **`status`:** `StatusResult(residentBytes: EngineReply.residentBytes(), loadedModelPath:)`.
  - **`generate`:** until Task 4, `-32001 "no model loaded"` when nothing is loaded, else `-32003 "generation not available yet"`.
  - The renderer is `PromptRenderer(template: folder.chatTemplate, bosToken: folder.bosToken, eosToken: folder.eosToken)`. A folder with no template takes the ChatML fallback, and the load result says so.
- **The bundle script:**
  - `swift build "$@" --product bismuth-engine-mlx`;
  - copy it to `Contents/Helpers/`;
  - `strip_build_rpaths` on it;
  - sign it before the app;
  - after the resource-bundle loop, require `"$APP/Contents/Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"` and exit 1 with `bundle-macos: mlx-swift_Cmlx.bundle (default.metallib) was not copied from $BIN` when it is missing.
  - MLX finds it from `Contents/Helpers` through its colocated `../Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default` lookup (mlx `device.cpp`). The bundle test's self-test is the proof.
  - Update the header comment.

- [ ] **Step 1: Write the failing tests.**
  - **`MLXRegistryTests`:**
    - `everyListedTypeIsRegistered`: for each `t` in `MLXFolder.supportedModelTypes`, `await LLMTypeRegistry.shared.contains(t) || VLMTypeRegistry.shared.contains(t)`. Report missing names in the message.
    - `qwen35LoadsThroughTheLLMFactory`: `await MLXModelLoader.factory(for: "qwen3_5") == .llm`.
    - `unknownTypeHasNoFactory`.
    - `contextLengthCapsAtTrained`: `(8192, 262144) → 8192`, `(1_000_000, 262144) → 262144`, `(0, 262144) → 262144`, `(4096, 0) → 4096`, `(0, 0) → 8192`.
  - **`MLXHelperProcessTests`** spawns `.build/debug/bismuth-engine-mlx`, using `#require` on `isExecutableFile` with the message "run `swift build --product bismuth-engine-mlx`".
    - `selfTestPassesFromTheBuildFolder`: `Process` with `--self-test` exits 0, and stdout contains `self-test ok`.
    - `helloOverStdio`: `EngineClient(executable:)`, then `start()`. Expect `protocolVersion == 1` and `llamaBuild.hasPrefix("mlx-swift-lm")`. Stop it.
    - `loadingANonMLXFolderFails`: `load(LoadParams(path: <temp dir with only a.gguf>, contextLength: 4096, kvCache: .f16, gpuLayers: -1))` throws `EngineError.rpc` whose message contains "Not an MLX model folder". Afterwards `state == .ready` (no crash). Stop it.
    - `generateWithoutModelIsRefused`: expect `-32001`.
  - **Locator test:** `mlxEngineURLHonoursEnvironment`, with a temp executable file.
  - **`LiveMLXEngineTests`** (gated `BISMUTH_LIVE == "1"`, `.serialized`). Helpers `modelPath` (env `BISMUTH_LIVE_MLX_MODEL`, required) and `engineURL()` (env `BISMUTH_MLX_ENGINE_PATH`, else `.build/release`, then `.build/debug`), plus a `withEngine` like `LiveEngineTests.withEngine`. Tests:
    - `liveLoadReportsQwenFacts`: load at 8192. Expect `contextLength == 8192`, `toolFormat == .qwenXML`, `!chatTemplateFallback`, `!canSeeImages`, and `status().loadedModelPath == modelPath`. Unload, then `status().loadedModelPath == nil`. Print `LIVE_MLX load=<ms>`.
    - `liveContextCapsAtTrained`: a request of 1,000,000 gives `contextLength == 262_144`.
  - **`BundleScriptTests.bundleHasHelperAndFramework`** adds:
    - `Contents/Helpers/bismuth-engine-mlx` is executable;
    - running it with `--self-test` exits 0;
    - `codesign --verify --strict` on it passes;
    - `/usr/bin/nm -j` of `Contents/MacOS/Bismuth` and of `Contents/Helpers/bismuth-engine` contains neither `3mlx4core` nor `MLXLMCommon`.

- [ ] **Step 2: Run them to see them fail.** `swift build 2>&1 | tail -3` fails on the missing targets.

- [ ] **Step 3: Implement** to the Interfaces.
  - Load with `LLMModelFactory.shared.loadContainer(from: URL(fileURLWithPath: path), using: FolderTokenizerLoader())`, or the `VLMModelFactory` equivalent. Nothing touches the Hub.
  - `MLXSelfTest` must `eval` before reading the value.

- [ ] **Step 4: Run the tests and see them pass.** `swift build 2>&1 | tail -3 && swift test --filter 'BismuthEngineMLXTests|EngineLocator' 2>&1 | tail -5`. Expected: all pass (live tests skip). Also run `swift test --filter 'BismuthEngineTests|BismuthEngineCommonTests' 2>&1 | tail -3`, which must still be green.

- [ ] **Step 5: Run the bundle test.** `BISMUTH_BUNDLE=1 swift test --filter BundleScriptTests 2>&1 | tail -5`. Expected: pass. Then remove `build/Bismuth.app` and `build/bundle-scratch`.

- [ ] **Step 6: Run the live tests**, only after asking the controller and getting a go, under the GPU lock: `swift build -c release --product bismuth-engine-mlx`, then the Global Constraints command with `--filter LiveMLXEngineTests`. Expected: both pass. Report the `LIVE_MLX` line.

- [ ] **Step 7: Commit.** `feat(mlx): bismuth-engine-mlx helper loads MLX models; bundle ships it with its metallib`. Commit `Package.resolved` too.

---

### Task 4: MLX generation

`chat.generate` works on the MLX helper. It covers:
- token-ID prompts from `PromptRenderer`;
- streaming detokenization;
- sampling, including `ignoreEOS`;
- Stop between tokens;
- `contextFull` at the context limit;
- `maxTokens`.

The output stream is the canonical one the app already reads. Qwen3.5 writes `<think>…</think>` and `<tool_call>\n<function=…>` text, and `LoadResult.toolFormat` is `.qwenXML`, exactly as llama.cpp streams the same model. An Inkling-format template is translated with `InklingStreamTranslator`, as on GGUF.

**Files:**
- Create in `Sources/BismuthEngineMLX/`:
  - `MLXStreamDecoder.swift`;
  - `MLXSampling.swift` (`GenerateParameters` mapping and the EOS ban);
  - `MLXGeneration.swift` (the token loop).
- Modify `Sources/BismuthEngineMLX/MLXEngineServer.swift`: add the `generate` handler.
- Test:
  - `Tests/BismuthEngineMLXTests/MLXStreamDecoderTests.swift`;
  - `Tests/BismuthEngineMLXTests/MLXGenerationLoopTests.swift`;
  - `Tests/BismuthEngineMLXTests/MLXSamplingTests.swift`;
  - extend `LiveMLXEngineTests.swift`.

**Interfaces:**
- Consumes: `MLXLoadedModel` and `MLXEngineState` (Task 3); `TokenForwarder` and `CancelFlags` (Task 1).
- Produces:

```swift
struct MLXStreamDecoder {
    /// keepSpecialTokens: false drops tokens marked special (<|im_end|>) and keeps added non-special ones (<think>, <tool_call>),
    /// matching llama_token_to_piece(special: false); true for Inkling, whose control tokens the translator reads.
    init(tokenizer: any MLXLMCommon.Tokenizer, keepSpecialTokens: Bool)
    mutating func append(_ token: Int) -> String   // text now certain; "" while held back
    mutating func finish() -> String               // the rest, without a trailing U+FFFD
}
enum MLXSampling {
    /// temperature, topP, topK, minP; seed → UInt64; maxTokens nil (the loop enforces it).
    static func parameters(_ s: Sampling) -> GenerateParameters
    static func stopTokens(configuration: ModelConfiguration, tokenizer: any MLXLMCommon.Tokenizer) -> Set<Int>   // eosTokenIds ∪ tokenizer.eosTokenId ∪ extraEOSTokens ids
}
struct EOSBanProcessor: LogitProcessor { init(stopTokens: Set<Int>) }   // logits of stopTokens → -inf; used when sampling.ignoreEOS == true
enum MLXGeneration {
    /// The loop, independent of MLX so it is unit-testable: `next` yields sampled token ids (nil = the iterator ended).
    static func run(promptCount: Int, contextLength: Int, sampling: Sampling, stopTokens: Set<Int>,
                    next: () throws -> Int?, decode: (Int) -> String, finishDecode: () -> String,
                    isCancelled: () -> Bool, emit: (String) -> Void,
                    clock: () -> ContinuousClock.Instant = { .now }) rethrows -> GenerateResult
}
```

- **The `MLXGeneration.run` loop.** This mirrors `LlamaGeneration.runGeneration`. Keep the check order exactly:

```text
start = clock()
if promptCount >= contextLength → return GenerateResult(contextFull, promptCount, 0, ttft 0, tps 0, promptTps 0, cachedPromptTokens 0) without calling next()
loop:
    if isCancelled()                    → cancelled
    if generated >= (maxTokens ?? ∞)    → maxTokens
    token = next(); nil                 → endOfText
    if token ∈ stopTokens && ignoreEOS != true → endOfText
    generated += 1; note firstSample/lastSample
    text = decode(token); if !empty { note firstPiece; emit(text) }
    if promptCount + generated >= contextLength → contextFull
rest = finishDecode(); if !empty emit(rest)
```

- **The result's figures:**
  - TTFT is the first emitted piece minus `start`.
  - Tokens per second are `(generated - 1) / (lastSample - firstSample)`.
  - Prompt tokens per second are `promptCount / (firstSample - start)`: the prefill plus the first decode step, as MLX evaluates lazily.
  - `cachedPromptTokens` is 0: no reuse across turns in v1 (call 3).
- **The `generate` handler, in order:**
  1. The `-32001` and `-32002` guards, then `EngineReply.imageError` (`-32003`).
  2. Render with `renderer.render(p.messages, tools: p.tools, thinking: p.thinking, card: p.taskCard)`. `toolGrammar` and `grammarToolNames` are ignored, because the grammar is a non-goal.
  3. `tokenizer.encode(text: prompt, addSpecialTokens: false)`: the template carries BOS itself, as transformers does.
  4. Inside `container.perform`, build a `TokenIterator(input: LMInput(tokens: MLXArray(tokens)), model:, parameters: MLXSampling.parameters(...), components:)`. Pass `components` with `EOSBanProcessor` only when `ignoreEOS == true`.
  5. Call `MLXGeneration.run` with `next: { iterator.next() }`.
  6. Stream pieces through `TokenForwarder`, with `isCancelled` reading `CancelFlags`.
  7. Translate pieces with `InklingStreamTranslator` when `toolFormat == .inklingJSON`; in that case the decoder keeps special tokens.
  8. Await the forwarder, then reply.
- **Mid-generation errors** reply `-32003` with the error text. A cancel during prefill lands after prefill (`cancelled`, 0 tokens); note it in Task 6's follow-ups.

- [ ] **Step 1: Write the failing tests.** Fake tokenizers are `MLXLMCommon.Tokenizer` stand-ins in the test target. They map ids to UTF-8 byte pieces, hold a set of special ids, and `decode` concatenates the pieces (skipping specials when asked) with `String(decoding:as: UTF8.self)`.
  - **`MLXStreamDecoderTests`:**
    - `splitMultibyteCharacterIsHeldBack`: "é" is split over two byte tokens. The first `append` returns `""`, the second `"é"`, and no output contains `"\u{FFFD}"`.
    - `streamedTextEqualsFullDecode`: a sentence in mixed pieces, including an emoji split into 4 byte tokens. The joined appends plus `finish()` equal `decode(all, skipSpecialTokens: true)`.
    - `sentencePieceSpaceIsKept`: a fake that decodes `"▁world"` as `" world"` only when it is not the first token of the call, like SentencePiece. The streamed `"Hello"` + `"▁world"` gives `"Hello world"`.
    - `specialTokensDroppedButAddedTokensKept`: `<|im_end|>` (special) gives `""`, and `<think>` (non-special added) gives `"<think>"`.
    - `keepSpecialTokensForInkling`: with `keepSpecialTokens: true`, `<|im_end|>` is emitted.
    - `incompleteTailIsDroppedAtFinish`: a lone lead byte, then `finish() == ""`.
    - `qwenToolCallStreamsToAParsedCall`: decode the Qwen3.5-shaped text `"<think>\nok\n</think>\n\n<tool_call>\n<function=read_file>\n<parameter=path>\nnotes.txt\n</parameter>\n</function>\n</tool_call>"` in 3-byte token pieces. Feed the pieces through `ThinkingSplitter(startsInThinking: false)` answers, then `ToolCallParser(format: .qwenXML, specs: [readFileSpec])` and `flush()`. Expect exactly one `.call` with `name == "read_file"` and `arguments == ["path": .string("notes.txt")]`, and thinking text `"\nok\n"`.
  - **`MLXGenerationLoopTests`** (fake `next` from an array; `decode` returns `"t\(id)"`):
    - `promptAtContextLimitReturnsContextFullWithoutDecoding`: `promptCount` 100, `contextLength` 100. Expect `stopReason == .contextFull`, `generatedTokens == 0`, and `next` never called.
    - `replyStopsWithContextFullAtLimit`: prompt 10, context 15, endless tokens. Expect `.contextFull` and `generatedTokens == 5`.
    - `maxTokensStopsExactly`: `maxTokens` 3 gives `.maxTokens`, `generatedTokens == 3`, emitted `["t1","t2","t3"]`.
    - `stopTokenEndsWithoutEmittingIt`: stop set `[99]`, tokens `[1, 99, 2]`. Expect `.endOfText`, emitted `["t1"]`, `generatedTokens == 1`.
    - `ignoreEOSRunsPastStopToken`: same tokens with `ignoreEOS: true` and `maxTokens` 3. Expect `generatedTokens == 3`.
    - `cancelLandsBetweenTokens`: `isCancelled` turns true after 2 emits. Expect `.cancelled` and `generatedTokens == 2`.
    - `iteratorEndIsEndOfText`.
    - `timingsUseInjectedClock`: a stepping clock checks the TTFT and tok/s formulas above.
  - **`MLXSamplingTests`:**
    - `mapsSampling`: `Sampling(temperature: 0.7, topP: 0.95, topK: 40, minP: 0.05, seed: 7, maxTokens: 64)` gives the same values, `seed == 7`, and `maxTokens == nil`.
    - `greedyAtZeroTemperature`: `temperature == 0`.
  - **`LiveMLXEngineTests` adds** (sampling as `LiveEngineTests.sampling`):
    - `liveStreamsAReply`: "Say hello." Expect non-empty pieces, `.endOfText` or `.maxTokens`, and `generatedTokens > 0`. Print `LIVE_MLX ttft= tps= promptTps=`.
    - `liveThinkingOnThenOff`:
      - With thinking on, `maxTokens` 400 and "What is 17*23? Answer briefly.", the joined text contains `"</think>"` when `loaded.opensThinking`, else `"<think>"`.
      - With thinking off, it contains neither `"<think>"` nor `"</think>"`.
    - `liveCancelStopsBetweenTokens`: cancel after 3 pieces gives `.cancelled` and fewer than 64 generated.
    - `liveContextFullAtLimit`: load at 512, a 300-word prompt, `ignoreEOS: true`, `maxTokens` nil. Expect `.contextFull` and `promptTokens + generatedTokens == 512`.
    - `liveIgnoreEOSRunsToMaxTokens`: `maxTokens` 32 gives `generatedTokens == 32`.
    - `liveToolCallComesOutAsQwenXML`: tools `[read_file]`, thinking off, "Use the read_file tool to read notes.txt." Feed the pieces through `ToolCallParser(format: .qwenXML, …)`. Expect one call named `read_file` whose `path` contains `notes.txt`.

- [ ] **Step 2: Run them to see them fail.** `swift test --filter 'MLXStreamDecoderTests|MLXGenerationLoopTests|MLXSamplingTests' 2>&1 | tail -5`. Expected: compile failure.

- [ ] **Step 3: Implement.**
  - **`MLXStreamDecoder`:** use `MLXLMCommon.NaiveStreamingDetokenizer` over a forwarding tokenizer that fixes `skipSpecialTokens` to `!keepSpecialTokens`, if that passes the tests. If not, write the segment algorithm yourself:
    - decode the current segment;
    - emit the part past the common prefix with what was already emitted;
    - hold back a trailing U+FFFD;
    - start a new segment after a newline (keep the last token).
  - **`finish()`** strips a trailing U+FFFD.
  - **Concurrency:** keep all `MLXArray` work inside `container.perform`. Nothing non-Sendable crosses the actor.

- [ ] **Step 4: Run the tests and see them pass.** Run the same filter plus `swift test --filter BismuthEngineMLXTests 2>&1 | tail -3`. Expected: all pass.

- [ ] **Step 5: Run the live tests**, only after the controller's go, under the GPU lock: `swift build -c release --product bismuth-engine-mlx`, then `--filter LiveMLXEngineTests`. Expected: all pass. Report the `LIVE_MLX` lines.

- [ ] **Step 6: Commit.** `feat(mlx): streaming generation with sampling, stop, cancel and context limit`.

---

### Task 5: The app picks the helper by format

Choosing an MLX model runs `bismuth-engine-mlx`, and choosing a GGUF model runs `bismuth-engine`, never both at once. The picker tags MLX models. The model settings hide the KV cache for them. The fit badge and the server list read MLX entries.

**Files:**
- Modify `Sources/BismuthCore/Engine/EngineClient.swift`: add `defaultExecutable` and `currentExecutable`, and `setExecutable`.
- Modify `Sources/BismuthKit/App/AppModel.swift`:
  - init parameter `mlxEngine`;
  - `engineExecutable(for:)` and `noMLXEngineReason`;
  - `row(for:)`, `verdict(for:)` and `estimate(for:)`;
  - the helper swap in `performLoad`.
- Modify `Sources/BismuthKit/App/ModelPickerView.swift`: the MLX tag.
- Modify `Sources/BismuthKit/App/ModelSettingsView.swift`: hide the KV cache and change the note for MLX.
- Modify `Sources/Bismuth/main.swift`: `mlxEngine: EngineLocator.mlxEngineURL()`.
- Modify `Tests/BismuthKitTests/AppFixture.swift`:
  - an `MLXFolderWriter` (minimal, like `GGUFWriter`);
  - init options `mlxModels: Bool = false` and `mlxEngine: Bool = false`.
- Test:
  - `Tests/BismuthCoreTests/Engine/EngineClientTests.swift` (additions);
  - `Tests/BismuthKitTests/MLXModelTests.swift`.

**Interfaces:**
- Consumes: `ModelEntry.format`, `MLXFolder` and `FitEstimator.estimateMLX` (Task 2); `EngineLocator.mlxEngineURL` (Task 3).
- Produces:

```swift
// EngineClient
public nonisolated let defaultExecutable: URL          // the init's executable
public private(set) var currentExecutable: URL         // replaces the private `executable`; spawnAndHandshake launches it
/// Same URL: nothing. Another URL: stop() (the running helper exits, open streams end with .stopped, the state becomes
/// .stopped and is not counted as a crash), then later starts launch `url`. Restart bookkeeping is untouched.
public func setExecutable(_ url: URL) async

// AppModel (both inits gain `mlxEngine: URL? = nil` as the last parameter)
public static let noMLXEngineReason = "Needs Bismuth's MLX engine, which this build doesn't include."
func engineExecutable(for model: ModelEntry) -> URL?   // .gguf: engine.defaultExecutable; .mlx: mlxEngine
```

- **AppModel rules:**
  - **`unavailableReason`.** It returns `noMLXEngineReason` for an `.mlx` model when `mlxEngine == nil`, after the offline check and before the entry's own reason. So `row` disables it, and `select` and `serveModels` skip it.
  - **`verdict` and `estimate`.** For `.mlx` they use `FitEstimator.estimateMLX(info, contextLength: s.contextLength)`. The KV cache setting does not apply.
  - **`performLoad`.** Inside the `do`, before `let wasReady`:

```swift
guard let helper = engineExecutable(for: model) else { throw EngineError.launchFailed(Self.noMLXEngineReason) }
if await engine.currentExecutable != helper {
    await engine.setExecutable(helper)   // the other helper and its model are gone
    loadedModelID = nil
    loadedParams = nil
}
```

    Everything after it (start, unload when ready, load) is unchanged. Crash recovery needs no change: `ensureLoaded` → `runLoad` → `performLoad` sets the same executable again and respawns it.
- **Picker.** In `ModelRowView`, next to the eye icon, for `model.format == .mlx`: `Text(verbatim: "MLX").font(size: 10).foregroundColor(.mutedInk)` with `.accessibilityLabel("MLX model")` and `.accessibilityIdentifier("model-format-\(model.id)")`.
- **Settings.** For `.mlx` there is no "KV cache" picker. The note reads "Context length applies the next time the model loads. Choose the model again to reload it." GGUF keeps its current controls and text.
- **`AppFixture`:**
  - `mlxModels: true` writes `modelsDirectory/Tiny-MLX-4bit/` with:
    - `config.json` (`model_type` `"qwen3"`, 4 layers, 2 KV heads, `head_dim` 64, hidden 256, 4 heads, `max_position_embeddings` 32768);
    - `tokenizer.json` `{}`;
    - `tokenizer_config.json` `{"eos_token":"<|im_end|>"}`;
    - a sparse 500 MB `model.safetensors`.
  - `mlxEngine: true` symlinks `root/bin/bismuth-engine-mlx` to the fake engine and passes it as `mlxEngine`.
  - Expose `mlxEngineURL: URL?` and the constant `static let tinyMLX = "Tiny-MLX-4bit"`.

- [ ] **Step 1: Write the failing tests.**
  - **`EngineClientTests`:**
    - `setExecutableToAnotherHelperStopsTheRunningOne`: start, read `pid1`, then `setExecutable(symlinkToFake)`. Expect `state == .stopped` and `processIsGone(pid1)`. Then `start()`. Expect a new pid and `currentExecutable == symlinkToFake`.
    - `setExecutableToSameURLKeepsTheHelper`: same pid, still `.ready`.
  - **`MLXModelTests`** (`@MainActor`; `withFixture(mlxModels: true, mlxEngine: true)` unless stated):
    - `mlxFolderAppearsAsMLXAndFits`: the entry `tinyMLX` has `format == .mlx` and `row.badge == .fits`. `estimate(for:)!.weightsBytes == 500 << 20`.
    - `pickingMLXModelRunsTheMLXHelper`:
      1. Select `small`. Expect `currentExecutable == engine.defaultExecutable`, and remember its pid.
      2. Select `tinyMLX`. Expect `currentExecutable == f.mlxEngineURL`, the old pid gone, `loadedModelID == tinyMLX.id`, and `loadedParams?.path == tinyMLX.fileURL.path`.
    - `pickingGGUFAfterMLXSwapsBack`: the reverse direction. Expect the MLX helper's pid gone.
    - `chatRepliesWithMLXModel`: select `tinyMLX`, `newChat`, send "hi". Expect the reply to be `"Hello world"`.
    - `pickingGGUFDuringMLXReplyStopsItAndSwaps`: script `["tokens": Array(repeating: "x", count: 200), "delayMs": 20]`. Send on MLX, then while it generates select `small`. Expect:
      - the reply ends with the "Stopped." notice;
      - the MLX pid is gone;
      - `currentExecutable == defaultExecutable`;
      - `loadedModelID == small.id`.
    - `mlxHelperCrashRespawnsMLXHelper`: script `["tokens": ["a", "b", "c"], "delayMs": 1, "crashAfter": 1]`. The fake crashes in every generate; loads still work.
      1. Select `tinyMLX`, `newChat`, send "hi". The reply fails with the "The engine stopped" text, and `loadedModelID == nil`.
      2. Call `await f.app.ensureLoaded(tiny, notify: nil)`. Expect it to return nil, `await f.engine.state == .ready`, `currentExecutable == f.mlxEngineURL`, and a live pid that differs from the crashed one.
    - `mlxModelWithoutMLXHelperIsDisabled`: `mlxModels: true, mlxEngine: false`. Expect `row(for: tiny).disabledReason == AppModel.noMLXEngineReason`. `select(model: tiny)` leaves `loadedModelID == nil`, and `small` still loads.
    - `serverListsMLXModel`: `serveModels().contains { $0.entry.id == tiny.id }`.
    - `pickerTagsMLXModels`: open the picker in a test window (as `AppShellTests` does). Expect `model-format-<tiny.id>` to exist and `model-format-<small.id>` not to.
    - `settingsHideKVCacheForMLX`: with `tinyMLX` selected, open model settings. Expect `context-length.*` present and no `kv-cache.f16`. With `small`, `kv-cache.f16` is present.

- [ ] **Step 2: Run them to see them fail.** `swift build --product BismuthFakeEngine && swift test --filter 'MLXModelTests|EngineClientTests' 2>&1 | tail -5`. Expected: compile failure.

- [ ] **Step 3: Implement** to the rules above.

- [ ] **Step 4: Run the tests and see them pass.** Run the same filter. Then run `swift build && swift test 2>&1 | tail -5`. Expected: the full suite is green, `NoContentSteeringTests` included.

- [ ] **Step 5: Commit.** `feat(app): choose and swap the engine helper by model format; MLX tag and settings`.

---

### Task 6: Live app tests, the llama.cpp-against-MLX measurement, and docs

Prove the whole path on the real model (the tool loop and one server request). Measure MLX against llama.cpp, and write the hands-on checklist and follow-ups.

**Files:**
- Create: `Tests/BismuthKitTests/LiveMLXAppTests.swift`.
- Modify `Sources/bismuth-bench/BenchRunner.swift`:
  - `--engine gguf|mlx` (default `gguf`);
  - `mlx` uses `EngineLocator.mlxEngineURL()`, with the error "bismuth-engine-mlx not found; set BISMUTH_MLX_ENGINE_PATH";
  - `scenarioName` prefix `"mlx-chat-"` for mlx;
  - the usage text.
- Create: `docs/mlx-hands-on.md`, `docs/mlx-followups.md`.

**Interfaces:**
- Consumes: `AppModel(…, mlxEngine:)` and `EngineLocator.mlxEngineURL` (Tasks 3 and 5); `LiveMLXEngineTests` helpers for `modelPath` and `engineURL` (Task 3; copy them, test targets do not share code).

- **`LiveMLXAppTests`.** It is `@MainActor @Suite(.serialized, .enabled(if: BISMUTH_LIVE == "1"))`.
  - The app is built like `LiveServeTests.Rig`:
    - temp data root;
    - `ModelCatalog(roots: ModelRoots(extraFolders: [<parent of BISMUTH_LIVE_MLX_MODEL>]))` (read-only scan; the catalog cache goes in the temp root);
    - `engine: EngineClient(executable: <GGUF bismuth-engine release/debug>)`;
    - `mlxEngine: <bismuth-engine-mlx release/debug>`;
    - `tools: ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool()])`;
    - `MemorySecretStore`s;
    - `toolHome` the temp root.
  - The MLX entry is the one whose `fileURL` resolves to the env path.
  - Always `await app.shutdown()` and remove the root.
  - Tests:
    - `mlxRunsAToolThroughTheToolLoop`. Write `secret.txt` containing `"The secret word is MARMALADE."` in the temp root. Set the folder's read permission the way `LiveToolTests.makeRig` does. Select the model at 16K context, thinking off, then send "Read secret.txt and tell me the secret word." Expect:
      - within 600 s the reply holds a `read_file` tool block that ran;
      - the final answer contains `MARMALADE`, case-insensitive.
      Allow up to 3 attempts, printing each one, as `LiveToolTests` does.
    - `mlxServesAChatCompletion`. Run `startServing(port: 0, requiredKey: nil)`, then a `URLSession` POST to `http://127.0.0.1:<port>/v1/chat/completions` with `{"model": <slug from serveSlugs()>, "messages": [{"role":"user","content":"Say hi."}], "max_tokens": 64}`. Expect status 200 and a non-empty `choices[0].message.content`. Stop serving.

- [ ] **Step 1: Write `LiveMLXAppTests`** and the bench flag. Check that `swift build && swift test --filter LiveMLXAppTests` compiles and skips without `BISMUTH_LIVE`.

- [ ] **Step 2: Run the live app tests**, only after the controller's go, under the GPU lock: `swift build -c release --product bismuth-engine-mlx --product bismuth-engine` (or two builds), then `--filter LiveMLXAppTests`. Expected: both pass. Report the attempts and times.

- [ ] **Step 3: Run the measurement**, in its own GPU-lock window after the controller's go, on a quiet Mac. First check `ps -Ao pid,pcpu,command | sort -k2 -nr | head` for anything above 20 % CPU, including orphaned scratchpad loops, and report it instead of measuring over it.
  - Build: `swift build -c release --product bismuth-bench --product bismuth-engine --product bismuth-engine-mlx`.
  - MLX run: `.build/release/bismuth-bench run --engine mlx --model "$MLX_MODEL" --ctx 4096 --prompt-tokens 512 --gen-tokens 128 --reps 5 --name qwen3.5-4b-mlx-4bit --run mlx-vs-gguf --note "MLX engine v1"`.
  - GGUF run: the same with `--engine gguf --model <GGUF>`, where `<GGUF>` is a Qwen3.5-4B Q4 GGUF if one is on disk. Search LM Studio, the HF cache and Ollama read-only. Otherwise use the nearest Qwen3.5 GGUF on disk and name the difference in size and quant. Never download one.
  - Report the medians for load ms, TTFT, decode tok/s, prompt tok/s and peak footprint. The results go to the git-ignored `Bench/results/perf-history.jsonl` and are not committed. The comparison is reported, not gated.

- [ ] **Step 4: Write `docs/mlx-hands-on.md`**, in the style of `docs/serve-hands-on.md`. Numbered steps, each with what "good" looks like:
  1. MLX models appear with the "MLX" tag: HF cache and LM Studio.
  2. Chat streams.
  3. Stop.
  4. The thinking card, on and off.
  5. A tool call with the permission prompt.
  6. Switching GGUF ↔ MLX: Activity Monitor shows only one helper.
  7. The context-length setting, with no KV cache control for MLX.
  8. The local server lists and serves the MLX model.
  9. An unplugged HF drive shows the model offline.
  10. A built app bundle runs MLX: `scripts/bundle-macos.sh`, then open `build/Bismuth.app`.

- [ ] **Step 5: Write `docs/mlx-followups.md`**, in the style of `docs/serve-followups.md`, with three sections:
  - **"Left out on purpose":** the spec's non-goals, namely
    - pictures;
    - the tool-call grammar (`toolGrammar` is ignored by the MLX helper);
    - reuse across turns (`cachedPromptTokens` 0, every step re-prefills);
    - downloads;
    - GGUF files in the HF cache not listed.
  - **"Known limits":**
    - Stop during a long prefill lands after the prefill;
    - `MLXFolder.supportedModelTypes` must be refreshed when the mlx-swift-lm pin moves (`MLXRegistryTests` catches a removed type, not a new one);
    - Inkling-format MLX models are translated but unverified live.
  - **"Measurement":** the numbers from Step 3 with machine, date and models.
  - The reviewers' deferred minors are added at the end by the controller.

- [ ] **Step 6: Commit.** `test(mlx): live app tests, bench --engine mlx, hands-on and follow-ups`. Do not commit `Bench/results`.

---

## Self-review notes (planner)

- **Spec coverage:**

  | Spec item | Task |
  | --- | --- |
  | Packages and build | 3 |
  | Engine boundary (same `EngineWire`, shared code, `EngineLocator`, one helper at a time) | 1, 3, 5 |
  | Models (HF, LM Studio, format, fit, picker tag) | 2, 5 |
  | Prompts, thinking and tools (token IDs from Bismuth's renderer, canonical stream) | 4 |
  | Sampling | 4 |
  | Memory and lifecycle (limits, unload, cancel, crash recovery) | 3, 4, 5 |
  | Testing (discovery, translation, metallib op, gated live set) | 2, 3, 4, 6 |
  | Measurement | 6 |
  | Calls 1–7 | 3, 2, 4, 4, 1, 2, 2+3 |

- **No repetition settings.** `Sampling` has no repetition fields today. "Repetition settings … as today" maps to nothing, and none are added.
