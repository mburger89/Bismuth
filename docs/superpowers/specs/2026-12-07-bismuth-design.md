# Bismuth: a local-model chat app on MetalUI

Date: 2026-12-07. Status: draft for approval. Named Bismuth: it grows layer on layer, and people grow it at home.

## Intent

A native macOS app, built in Swift on MetalUI, for chatting with language models that run **inside the app** on
the user's own Mac. It is for conversation, not coding: Alloy covers agentic software engineering around a repo and
is a poor fit for plain chat with no folder behind it. Bismuth fills that gap.

What makes it more than a chat window is that it is a **local agent that builds on its own past**: it remembers the
user and what it has already done, uses skills, and calls tools through MCP, all under permissions the user sets.

The user's own words for the bar on memory: "I don't want to have to repeat myself or have the model doing the
same thing twice; it should always be building on what it's done."

## Goals

- Run local models in-process to the app bundle (no LM Studio or Ollama needed), as efficiently as possible.
- Engines, in this order: **llama.cpp for GGUF first, MLX second, plain Hugging Face safetensors third.**
- Really good memory (see Memory): the user never repeats themselves; the model never redoes finished work.
- Skills and MCP tools, with a user-controlled permission system.
- Light and fast, measured: the user's standing goal for everything built on MetalUI.

## Non-goals

- Coding-agent features: repos, diffs, edit attribution, multi-session coordination. That is Alloy.
- Cloud model providers (Anthropic, OpenAI) in the first versions. The engine layer must not rule them out later.
- Training or fine-tuning.
- Linux and Windows for now (MetalUI supports them; Bismuth targets macOS first, but avoid needless macOS-only code
  outside the engine and process layers).

## Anti-goals (would make it a failure even if it works)

- The UI stutters or freezes while a model loads or generates.
- Memory that silently fills the context with junk, or that the user cannot see and edit.
- A model taking actions the user did not allow.
- Duplicating the user's model library (re-downloading or copying GGUFs that already exist on disk).

## Constraints

- Machine: Apple M6, 32 GB unified memory, internal disk tight. Model stores live on the external drive at
  `/Volumes/PhoneCAP/AI-Models/{lmstudio,ollama,hermes}/models` (symlinked from `~/.lmstudio/models`,
  `~/.ollama/models`, `~/.hermes/models`). Current library is all GGUF, including a 22 GB
  Qwen3.6-35B-A3B Q4_K_M, Nemotron 3 Nano 4B, and Ollama's qwen2.5-coder (GGUF blob). Exception: Ollama's
  qwen3.8:27b is stored as MLX safetensors (manifest `runner: mlx`), so it belongs to the MLX stage, not stage 1.
- One chat model loaded at a time. Show a model's expected memory use before loading; refuse or warn when it will
  not fit alongside the app.
- MetalUI is the UI framework (local path dependency `../MetalUI`, as Alloy does). MetalUI gaps are filed with the
  MetalUI session, not worked around in Bismuth.
- Performance is measured, not assumed: time to first token, tokens/second, peak memory, model load time, and UI
  frame times while streaming. Record results as JSON lines like Alloy's perf history.
- **Performance bar (gated):** time to first token and tokens/second at least as good as LM Studio running the same
  model file with the same settings, and no dropped UI frames while a reply streams. A stage that misses the bar
  does not ship until fixed.
- Tests must not leak processes; agents kill only processes they started.

## Approaches considered

1. **New app, copy Alloy's chat pieces and adapt them. CHOSEN.** About 3,200 lines (ChatView, ChatBlockViews,
   MarkdownText, ChatCodeBlock, ComposerView/Model, TranscriptRows, AlloyCore/Chat/Transcript). Fastest to a fast,
   working chat screen; Alloy is untouched. Cost: two copies drift. Mitigation: later, promote the truly generic
   pieces (markdown, code block, stick-to-bottom list) into MetalUI.
2. New app plus a shared chat package extracted from Alloy first. Rejected: blocks Bismuth on an Alloy refactor
   while ~160 Alloy UI tests already fail on master.
3. New app, chat screen from scratch. Rejected: redoes performance work Alloy already paid for.

Engines: the user chose **both llama.cpp and MLX behind one engine layer**, GGUF first. MLX-only was rejected
because none of the existing library would run; llama.cpp-only because MLX is the efficient path for new models.

Model hosting: in-app engines were chosen over being a client of LM Studio/Ollama servers.

## Decided by the user

- In-app inference; llama.cpp (GGUF) → MLX → plain safetensors, in that order.
- Approach 1 above.
- Memory as designed below ("that sounds good").
- A permission system where the user sets how much the agent may do, plus built-in basic tools and MCP.
- Defaults listed under Models and Chat below ("that sounds good").
- Running models bigger than memory: cheap wins in stage 1, mixture-of-experts streaming as its own later stage
  ("sounds good").
- Repeat catching for read-only tools, and the LM Studio performance bar, both proposed by Claude and accepted with
  the same "sounds good" (flagged in the hand-over for the user to confirm).

## Calls made by Claude (from the builder check)

- **Distribution:** personal app, Developer ID signed and notarized DMG like Alloy. No App Sandbox, no App Store.
- **Data location:** chats, memories, rules and settings in `~/Library/Application Support/Bismuth` (small). Models
  stay on the external drive. If the drive is unmounted, its models show as offline and the app still works.
- **Memory is Bismuth-local** (not shared with Alloy or Claude's memory), with export to JSON/Markdown.
- **Trusted mode "safe" marks:** built-in read-only tools (read files, fetch) are safe by default; MCP tools are safe
  only when the user marks them. MCP `readOnlyHint` annotations may be displayed but are never trusted on their own.
- **Tool-call formats:** native parsing for the families in the library (Qwen3.x, Qwen2.5, Nemotron), plus a generic
  fallback for any model using grammar-constrained JSON tool calls. A malformed call is retried once, then shown as
  an error in the chat.
- **Background models:** the embedding model is small, stays loaded in the engine helper, and counts in the fit
  check. Memory extraction uses a small model when it fits beside the chat model; otherwise it waits until the chat
  model is idle and uses it, or until the chat model is unloaded.

## Architecture

### Processes

- **Bismuth.app (UI process):** MetalUI windows, chat, settings, memory list, permission prompts, MCP client,
  tool execution, storage.
- **Engine helper (separate process in the app bundle):** loads models and generates. Reasons: a model crash or
  out-of-memory failure cannot kill the window; unloading frees all model memory; generation cannot stall UI
  frames. Streams tokens to the UI over a thin local IPC channel (builder picks XPC or a pipe/socket protocol).
  The UI restarts the helper if it dies and tells the user what happened. (Claude's call; not objected to.)

### Engine layer

One protocol both engines implement: list/load/unload a model, report memory estimate, tokenize/apply chat
template, generate with streaming and cancellation, report tool calls, and compute embeddings.

- **Stage 1: llama.cpp.** Linked into the helper (e.g. the official llama.cpp XCFramework as a SwiftPM binary
  target, Metal backend). Must handle chat templates per model (from GGUF metadata) including tool-call and
  reasoning ("thinking") formats for the Qwen3.x family at minimum.
- **Stage 5: MLX** via `mlx-swift` / `mlx-swift-lm`, for MLX-format safetensors models.
- **Stage 6: plain safetensors:** load original Hugging Face weights with MLX and quantize in the app (e.g. to 4-bit)
  so larger models fit in 32 GB; save the converted model to the model store.

### Models bigger than memory

On Apple silicon the GPU shares the 32 GB, so "doesn't fit the GPU" means "doesn't fit in memory".

- **Stage 1 (cheap wins):** an honest fit check with three outcomes: fits / fits if the GPU memory limit is raised /
  too big. The macOS GPU limit (`iogpu.wired_limit_mb`, about two-thirds to three-quarters of memory by default) can
  be raised with the user's admin consent, so the app explains and offers it but never does it silently. Also a
  quantized KV cache and shorter context as memory savers.
- **Stage 8 (expert streaming):** for mixture-of-experts models only. Keep the always-used weights and the KV cache
  resident, plus a cache of the most-used experts. Read cold experts from disk on demand, prefetching likely next
  experts while the current layer computes (techniques from Apple's "LLM in a flash"). Dense models are not
  streamed: every token needs every weight, which is too slow from disk (measured PhoneCAP read: ~0.75 GB/s over
  USB). The fit check gains a fourth outcome, "runs streamed, about N tokens/s", estimated from disk speed. Streamed
  models should live on the internal SSD or a fast Thunderbolt drive. This is custom engine work and probably the
  hardest technical piece.

### Models

- Discover existing models in the LM Studio, Ollama (resolve manifests to GGUF blobs) and Hermes folders and use
  them in place. Never copy.
- Download from Hugging Face into a Bismuth folder on PhoneCAP (location configurable). Downloads are resumable.
- Per-model settings: context length, temperature and other sampling params, system prompt default.

### Chat

Streaming replies; markdown and code blocks; collapsible thinking; switching models mid-chat; editing and rerunning
a message; searchable chat history persisted on disk; tool-call blocks showing input, result and approval state.
Images for vision models come later, not in the first versions.

### Tools, MCP and permissions

- **Built-in tools:** read files, fetch a web page, run a shell command. Useful with no setup.
- **MCP client:** configure stdio and HTTP MCP servers; expose their tools to the model; show calls in the chat.
  (The official Swift MCP SDK exists but is pre-1.0; builder decides whether to use it.)
- **Permission levels**, global with a per-chat override:
  - Chat only: no tools.
  - Ask first (default): every tool call waits for approval.
  - Trusted: tools marked safe run; others ask.
  - Full access: everything runs; clearly indicated in the UI while on.
- **Rules under the levels:** per tool (including each MCP server's tools): always allow / ask / never. Scopes:
  readable and writable folders, network on/off, shell on/off.
- **Scopes are enforced by the OS, not by checking arguments:** shell commands and the stdio MCP servers Bismuth
  launches run under a sandbox profile generated from the scopes (`sandbox-exec` or equivalent), so folder and
  network limits actually hold. With network off, the fetch tool is disabled and HTTP MCP servers are disconnected. An approval prompt offers allow once / allow always
  / deny; "always" writes a visible, removable rule in Settings.
- Memory writing obeys a permission too: auto-remember can be turned off globally or per chat.

### Memory

The backbone of the app, not an add-on. One shared memory across all chats.

- **Two kinds:**
  - *About the user:* preferences, facts, standing rules ("explain plainly", "M6, 32 GB", "prefers Swift").
  - *About the work:* what was done, decided, found, what failed, and what tools already returned, so the model
    does not re-fetch or re-run what it already has.
- **Writing:** a background pass after exchanges extracts what is worth keeping, plus explicit "remember this".
  It runs in idle moments with a small, fast model (not the big chat model) so it does not compete with the user's
  next message.
- **Recall:** before each reply, the few most relevant memories are injected (local embedding model + search).
  The model also has a memory-search tool for more. Context budget for injected memory is bounded and visible.
- **Control:** one list where the user sees, edits and deletes every memory. Nothing hidden.
- **Catching exact repeats:** for read-only tools (built-in and user-marked MCP tools), the app stores results and,
  when the same tool is called with the same input within that tool's freshness window, returns the stored result
  without running it. The chat shows "reused from <date>" with a refresh button. Large outputs are stored in full on
  disk; memory keeps a summary. This makes "never do the same thing twice" a guarantee, not a hope.

### Skills

Same format as Claude's skills: folders with a `SKILL.md` (name, description, body, optional files). Only names and
descriptions are in context until the model loads one via a tool. This keeps small local context windows free and
lets the user reuse skills they already have. Where skills are read from is the builder's call; reading the user's
existing skill folders read-only is fine, writing to `~/.claude` is not.

## Stages

1. **Chat on GGUF.** App shell (scaffolded with `metalui new`), adapted Alloy chat UI, engine helper with llama.cpp,
   model discovery, model picker with the fit check, streaming with thinking, chat history, per-model settings,
   perf harness and first numbers.
2. **Tools and permissions.** Built-in tools, tool-call parsing, approval UI, levels and rules.
3. **MCP client.**
4. **Memory.**
5. **Skills.**
6. **MLX engine** and Hugging Face downloads of MLX models.
7. **Plain safetensors** with in-app quantization.
8. **Expert streaming** for mixture-of-experts models bigger than memory.
Later: images for vision models; moving generic chat pieces into MetalUI; maybe cloud providers.

Each stage ends with something usable, measured, and pushed (private repo; public sync only when asked).

## Left to the builder

- IPC mechanism between app and helper; storage format for chats, memories and rules (SQLite is a reasonable
  default); embedding and small background models; how llama.cpp is packaged; MCP SDK vs hand-rolled client;
  internal module layout; UI details within the existing Alloy look.
