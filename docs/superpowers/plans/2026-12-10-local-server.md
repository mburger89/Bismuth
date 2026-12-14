# Local Model Server Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** apps on this Mac (Codex, OpenCode, Goose) can use Bismuth's models through an OpenAI-style API on 127.0.0.1. A Settings switch turns it on and off, and it takes turns with Bismuth's own chats.

**Architecture:**
- **`BismuthCore/Serve/`** holds everything with no UI and no `AppModel`:
  - the HTTP/1.1 listener and the browser-safety guard;
  - decoding of Chat Completions and Responses requests into one `ServeRequest`;
  - the output parser (thinking, text and tool calls) and the two encoders;
  - model slugs, settings and the store, setup snippets, activity records and client names.
- **`BismuthKit/Serve/`** holds `ServeHost`, which runs each request against `AppModel`: it resolves the model, waits its turn, loads the model, generates, and records the result.
- **Turn line.** A first-in, first-out `EngineTurnLine` replaces the 20 ms polling. Chats and API requests both use it.
- **Engine.** It gains one optional load fact: whether the template opens `<think>` in the prompt.

**Tech Stack:**
- Swift 6 and SwiftPM, macOS 14.
- Network.framework (`NWListener`/`NWConnection`) for TCP.
- `ServiceManagement` (`SMAppService`) for opening at login.
- Swift Testing. No new package dependencies.

**Spec:** `docs/superpowers/specs/2026-12-10-local-server-design.md` (approved 2026-12-10). Research notes are copied to `docs/superpowers/specs/2026-12-10-local-server-research.md` (Task 2 commits them).

**Base:** master 721f4c8, plus the docs commits on `docs/serve`. Branch `serve/main` in `Developer/worktrees/bismuth/serve-main`.

## Global Constraints

**Behaviour**
- **Off by default.** With the switch off, no socket is opened and no per-reply work is added.
- **Address.**
  - The server binds `127.0.0.1` only. The default port is `11535`. The user may pick a port from 1024 to 65535.
  - Paths are served with and without the `/v1` prefix: `GET /v1/models`, `POST /v1/chat/completions`, `POST /v1/responses`, and `GET /` or `/v1` (health: `{"ok":true,"name":"Bismuth"}`).
  - Anything else gets 404 with the error shape.
- **Error shape.** Every error body is `{"error":{"message":<string>,"type":<string>,"param":null,"code":<string>}}`.
- **Listener limits.** Headers at most 64 KB (431 if over). Body at most 64 MB (413 if over). Idle keep-alive connections close after 60 s.
- **Browser safety, always on:**
  - `Host` must be `127.0.0.1:<port>` or `localhost:<port>`, else 403.
  - An `Origin` header, if present, must be `http://127.0.0.1:<port>` or `http://localhost:<port>`, else 403. `null` counts as bad.
  - A POST must have `Content-Type: application/json` (parameters such as `; charset=utf-8` allowed), else 415.
  - `OPTIONS` gets 403, and no CORS headers are ever sent.
- **Key.**
  - With "Require a key" on, requests without `Authorization: Bearer <key>` get 401, code `invalid_api_key`.
  - The key is `bismuth-` plus 32 random `[A-Za-z0-9]` characters, kept in the Keychain under service `Bismuth Serve`, account `api-key`.
- **Lenient decoding.** Unknown top-level fields, unknown input item types and unknown tool types are skipped, never rejected. Skips are listed on the request and in the activity entry.
- **Turn taking.**
  - Chats and API requests share one first-in, first-out line.
  - A chat run returning from a tool or an approval goes to the front.
  - At most 8 API requests can wait. The ninth gets 503, code `server_is_overloaded`, with `Retry-After: 5`.
- **Keep-alive while waiting.** Streaming requests send headers and the opening event at once. After that, an SSE comment `: waiting\n\n` goes out whenever nothing has been written for 10 s, until the stream ends.
- **Models.**
  - Listed: catalogue models whose fit badge is `fits`.
  - Accepted names: a slug, a catalogue id, a close name (`bestModelMatch`), or `current`.
  - An API load never changes `selectedModelID` or `lastModelID`.
- **Context warning.** The Serve tab warns when the picked model, or the loaded one if different, has a context under 32,768.
- **Ids.**
  - Tool call ids: `call_` plus 24 random `[A-Za-z0-9]` characters.
  - Responses ids: `resp_`, items `msg_`, `rs_` and `fc_`, each followed by 24 characters.
  - Chat Completions ids: `chatcmpl-` plus 24 characters.
- **Thinking.**
  - Chat Completions: `reasoning_effort` `none` or `minimal` turns it off and any other value on; or `chat_template_kwargs.enable_thinking`.
  - Responses: `reasoning.effort` with the same mapping.
  - Neither given: the model's saved setting.
- **Tool choice.** `tool_choice: "none"` sends no tools. `"required"` and a named function are treated as `"auto"`.
- **Thinking from the client** (Responses `reasoning` items, `reasoning_content` on assistant messages) is dropped.
- **Images.** Only inline `data:` URLs are accepted. They are written to a per-request temporary folder that is always deleted.
- **No body logging.** Request and response bodies are never logged or saved. The activity log is in memory, last 50 entries.
- **Background.** While serving, closing the window keeps the app, the engine, MCP and the control socket running, with the Dock icon. With serving off, closing behaves as today.

**Copy (verbatim)**
- Settings tab title `Serve`.
- Switch `Serve models to other apps`.
- Under the switch: `Apps on this Mac can use Bismuth's models at`.
- Rows: `Port`, `Require a key`, `Open at login`.
- Status:
  - `Off`
  - `Serving · idle`
  - `Serving · <client> is generating`
  - `Serving · loading <model>`
  - `Serving · <n> waiting`
  - `Can't serve: port <port> is in use. Choose another port.`
- Context warning: `<model> is set to <N>K context. Coding agents need 32K or more.`, with the button `Model settings…`.
- Window status line: `Serving · <client> is generating`, with the button `Stop`.
- Chat waiting label: `Waiting for <client>…`.
- Window badge when an agent loaded a model the user didn't pick: `Loaded for <client>`.
- Error messages:
  - Context full: `The prompt is longer than <model>'s context (<N> tokens). Raise Context length for <model> in Bismuth's model settings.` Code `context_length_exceeded`.
  - Model not offered: `<model> isn't offered to other apps: <reason>` Code `model_not_available`.
  - Unknown model: `Bismuth has no model called "<name>". Ask GET /v1/models for the list.` Code `model_not_found`.
  - Stored responses: `Bismuth doesn't store responses; send the full input.` Code `invalid_request_error`.
  - Image URL: `Bismuth only takes images sent inline as data: URLs.`
  - Image to a model that can't see: `<model> can't read images.`

**Process**
- Opus orchestrates and Sonnet implements.
- Kill only PIDs you started. Clean up temporary folders. Never use `xctrace --launch`.
- Lint stays at the baseline of 15.
- **GPU work.** Live model runs (`BISMUTH_LIVE=1`) and perf runs take the shared GPU lock (`a scratch folder/gpu.lock`, created with `mkdir`, with a `trap` that removes it) and ask the controller for a "go" first.
- **Client isolation.** Tests and capture runs never read or write the user's real Codex or OpenCode config.
  - Codex runs with `CODEX_HOME` set to a temporary folder.
  - OpenCode runs with `HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME` and `XDG_CACHE_HOME` all set to temporary folders.
- **Test isolation.** Tests use temporary data folders and `MemorySecretStore`, never the real Keychain.
- Tests that open TCP listeners use port 0 (ephemeral) and close them.

## Review Focus

1. **A client hangs up mid-stream or while waiting.**
   - Expected: the engine request is cancelled, the engine is idle within 250 ms, the line moves on, the entry reads "Cancelled by client", and no temporary image folder is left.
   - Tests in Task 6 (`disconnectWhileGeneratingCancelsTheEngine`, `disconnectWhileWaitingLeavesTheLine`).
2. **A newer Codex sends an input item or tool type nobody has seen** (`additional_tools`, `namespace`, `custom`, `web_search`, something new).
   - Expected: it is skipped and the request still works.
   - Tests in Task 2 (`unknownItemsAndToolsAreSkipped`).
3. **The user sends a chat message while an agent is generating, and the other way round.**
   - Expected: neither fails with "a generation is already running". The second waits and then completes. The chat shows `Waiting for <client>…`.
   - Tests in Task 4 and Task 6 (`chatAndAPITakeTurns`).
4. **An agent asks for a model other than the one picked in the window.**
   - Expected: it loads; the window's pick and `lastModelID` are unchanged; the window shows `Loaded for <client>`; the next chat message loads the picked model again.
   - Tests in Task 5 (`serveLoadLeavesTheWindowsChoice`).
5. **A coding agent's 12 K prompt hits a model on the default 8 K context.**
   - Expected: a clean `context_length_exceeded` naming the model and the setting, inside the stream for streaming requests. The client is never left hanging or given a bare 500.
   - Tests in Task 6 (`contextFullIsReportedByName`).

---

### Task 1: HTTP listener and browser safety

**Files:**
- Create: `Sources/BismuthCore/Serve/HTTPServer.swift`, `Sources/BismuthCore/Serve/HTTPRequestParser.swift`, `Sources/BismuthCore/Serve/ServeGuard.swift`, `Sources/BismuthCore/Serve/ServeError.swift`
- Test: `Tests/BismuthCoreTests/Serve/HTTPServerTests.swift`, `Tests/BismuthCoreTests/Serve/ServeGuardTests.swift`

**Interfaces:**
- Produces:
  - `public struct HTTPRequest: Sendable { method: String; path: String; query: String?; headers: [String: String] /* lowercased names */; body: Data }`, plus `func header(_ name: String) -> String?`.
  - `public final class HTTPResponseWriter: @unchecked Sendable`:
    - `respond(status: Int, headers: [(String, String)], body: Data)`
    - `startStream(status: Int, headers: [(String, String)])`, which sends chunked transfer encoding
    - `write(_ data: Data) -> Bool`, which returns false once the client is gone
    - `finish()`
    - `var onClientGone: (@Sendable () -> Void)?`, which fires once when the peer closes or a write fails
    - `var isClientGone: Bool`
  - `public final class HTTPServer: @unchecked Sendable`:
    - `init(host: String = "127.0.0.1", port: UInt16, limits: HTTPLimits = .standard, handler: @escaping @Sendable (HTTPRequest, HTTPResponseWriter) -> Void)`
    - `func start() async throws -> UInt16`, which returns the bound port, so 0 gives an ephemeral one
    - `func stop()`
  - `public enum HTTPServerError: Error, Equatable { case portInUse(UInt16), failed(String) }`
  - `public struct HTTPLimits: Sendable { maxHeaderBytes = 65_536; maxBodyBytes = 67_108_864; idleTimeout: Duration = .seconds(60) }`
  - `public struct ServeError: Error, Equatable, Sendable { status: Int; type: String; code: String; message: String; retryAfter: Int? }`:
    - `func body() -> Data`, in the error shape.
    - Static constructors for every error in Global Constraints, each with its status: invalid request 400; not found 404; model not found 404; not available 400; unauthorized 401; forbidden 403; unsupported media 415; too large 413; headers too large 431; overloaded 503 with `retryAfter: 5`; context full 400; load failed 500 (`server_error`); engine 500 (`server_error`).
  - `public enum ServeGuard { static func check(_ r: HTTPRequest, port: UInt16, requiredKey: String?) -> ServeError? }`
- Listener rules:
  - Bind to loopback only. Use `NWParameters.tcp` with `requiredInterfaceType = .loopback` and `requiredLocalEndpoint` set to 127.0.0.1:port.
  - HTTP/1.1 keep-alive. Request bodies may use Content-Length or chunked encoding.
  - The handler is called once per request, off the main thread.
  - A second request on the same connection is read only after the previous response finished.

- [ ] **Step 1: Write the failing tests**, using a raw-socket client helper in the test file. No URLSession, so the exact bytes are under control.
  - `servesOnAnEphemeralLoopbackPort`
  - `keepAliveServesTwoRequestsOnOneConnection`
  - `chunkedRequestBodyIsJoined`
  - `oversizedHeadersGet431`
  - `oversizedBodyGet413`: a declared Content-Length over the limit is rejected before the body is read.
  - `streamedResponseArrivesChunkedAndInOrder`
  - `clientCloseFiresOnClientGoneOnce`, during a stream.
  - `portInUseThrowsPortInUse`
  - `idleConnectionClosesAfterTimeout`: use `HTTPLimits(idleTimeout: .milliseconds(200))`.
  - `notReachableOnOtherInterfaces`: connecting to the machine's non-loopback address fails or is refused. Skip if there is none.
- [ ] **Step 2: Write the guard tests**, `ServeGuardTests`, one case per rule:
  - each good Host form;
  - `Host: evil.com:11535` gives 403;
  - `Origin: https://evil.com` gives 403;
  - `Origin: null` gives 403;
  - a same-host Origin passes;
  - `text/plain` POST gives 415;
  - `application/json; charset=utf-8` passes;
  - OPTIONS gives 403;
  - a key required and missing gives 401, a wrong key gives 401, the right Bearer passes;
  - no key required ignores Authorization.
- [ ] **Step 3:** Run `swift test --filter "HTTPServerTests|ServeGuardTests"`. Expect FAIL.
- [ ] **Step 4: Implement.**
- [ ] **Step 5:** Run the same filter. Expect PASS. Run it 5 times (`--repeat` is unavailable, so loop in the shell) to check for flakiness. Every listener must be closed.
- [ ] **Step 6:** Commit `feat(serve): loopback HTTP/1.1 listener and browser-safety guard`.

### Task 2: Captured client requests and request decoding

**Files:**
- Create:
  - `Sources/BismuthCore/Serve/ServeRequest.swift`, `ServeChatCompletionsDecoder.swift`, `ServeResponsesDecoder.swift`, `ServeImages.swift`
  - `Tests/BismuthCoreTests/Serve/Fixtures/*.json`: captured bodies plus `headers` metadata
  - `docs/superpowers/specs/2026-12-10-local-server-research.md`: copy `serve-apis.md` from a scratch folder and append the capture findings
- Modify: `Package.swift`, to exclude `Serve/Fixtures` from `BismuthCoreTests`; tests read fixtures through `#filePath`, as `BismuthEngineTests` does.
- Test: `Tests/BismuthCoreTests/Serve/ServeDecoderTests.swift`

**Interfaces:**
- Consumes: `ServeError` (Task 1), `WireMessage`, `WireToolCall`, `ToolSpec`, `JSONValue`.
- Produces:
  - `public enum ServeAPI: Sendable { case chatCompletions, responses }`
  - `public struct ServeRequest: Sendable`, with fields:
    - `api`, `model: String`, `messages: [WireMessage]`, `tools: [ToolSpec]`
    - `toolNames: [String: ServeToolName]`: exposed name to original, for namespace tools
    - `stream: Bool`, `includeUsage: Bool`
    - `temperature: Double?`, `topP: Double?`, `maxTokens: Int?`, `seed: UInt32?`
    - `thinking: Bool?`, `toolChoiceNone: Bool`
    - `imageDirectory: URL?`, `skipped: [String]`
  - `public struct ServeToolName: Sendable, Equatable { name: String; namespace: String? }`
  - `public enum ServeRequestDecoder { static func decode(_ body: Data, api: ServeAPI, imageRoot: URL) throws -> ServeRequest }`. It throws `ServeError` only.
- Decoding rules:
  - **System messages.** Every `system` or `developer` message before the first user or assistant message, plus Responses `instructions` first, is joined with `"\n\n"` into one leading `system` message. A later `system` or `developer` message becomes a `user` message with the same text. (Ruling: Jinja templates such as Qwen's reject a system message that isn't first.)
  - **Chat Completions roles.** `user` content may be a string or parts (`text`, `image_url` with a `data:` URL). `assistant` keeps `content` and `tool_calls`; `function.arguments` is a JSON string, decoded to an object, and if it isn't valid JSON it becomes `{"_raw": "<string>"}`. `tool` maps to `role: "tool"`, with `toolCallID` and a `name` looked up from the matching call.
  - **Responses items.**
    - A `message` maps by role. Content parts are `input_text`/`output_text` (joined) and `input_image` (a data URL in `image_url`).
    - Consecutive `function_call` items, together with any assistant text just before them, become one `assistant` message with `toolCalls`.
    - `function_call_output` becomes a `tool` message. Its `output` may be a string, or an array whose `input_text` parts are joined and whose `input_image` parts become images.
    - `reasoning` is dropped.
    - Everything else is added to `skipped`.
  - **Tools.**
    - Function tools become `ToolSpec(group: .chat)`. Chat Completions nests them under `function`; Responses has them flat.
    - `namespace` tools: each inner function is exposed as `<namespace>__<name>`, recorded in `toolNames`.
    - Other tool types are added to `skipped`.
  - `previous_response_id` (non-null) or `conversation` gives the stored-responses 400.

- [ ] **Step 1: Capture real requests.** This step uses no GPU and no model.
  - Write a throwaway capture server in the scratchpad: Python `http.server`, run with `-I`.
  - It records each request's path, headers (with `Authorization` replaced by `<redacted>`) and body to a file, then answers with a canned reply that makes the client call a tool once and then stop:
    - Responses: SSE `response.created`, a `function_call` item through `output_item.added`/`done` (`exec_command` or `shell`, with `{"cmd":"echo hi"}`, matching the tool Codex offered), then `response.completed`. On the second request, a short `message` item and `response.completed`.
    - Chat Completions: a `tool_calls` chunk for the tool OpenCode offered (`bash` with `echo hi`) and `finish_reason: "tool_calls"`, then `[DONE]`. On the second request, a text chunk, `finish_reason: "stop"`, then `[DONE]`.
    - It also serves `GET /v1/models` with `{"object":"list","data":[{"id":"capture-model","object":"model","created":0,"owned_by":"bismuth"}],"models":[]}`.
  - Run `codex exec --skip-git-repo-check "run echo hi"` with `CODEX_HOME=<tmp>` and a `config.toml` provider pointing at the capture port (`wire_api = "responses"`, `model = "capture-model"`). Use an empty temporary working directory, and approve the tool automatically (`--full-auto` or the version's equivalent).
  - Run once more with a stdio MCP server configured in that temporary `config.toml` (`BismuthFakeMCP`, built from this repo) to capture how MCP tools arrive (namespace or flat).
  - Run `opencode run "run echo hi"` with the isolated `HOME`/`XDG_*` and a config naming the capture server. Find a config format OpenCode 2.4.3 accepts, either the legacy `provider` + `npm: "@ai-sdk/openai-compatible"` format or the v2 `providers` format, and record which one worked in the research doc.
  - Save the captures as fixtures: `codex-turn1.json`, `codex-turn2.json`, `codex-mcp-turn1.json`, `opencode-turn1.json`, `opencode-turn2.json`. Each is `{"path","headers","body"}`, with secrets removed.
  - Delete the scratch script and the temporary folders.
- [ ] **Step 2: Write the failing tests.**
  - `codexTurnOneDecodes`: the model name; a single leading system message; the user text; tools that include the shell tool; `stream == true`.
  - `codexTurnTwoCarriesTheCallAndItsOutput`: the assistant message holds one call with the captured `call_id`, followed by a `tool` message with that id and the output text.
  - `codexMCPToolsAreExposed`: with the MCP fixture, the fake server's tools are present, exposed as `ns__name` if they came as `namespace`, and `toolNames` maps them back.
  - `openCodeTurnsDecode`: both turns, with `tool_calls` arguments decoded to objects, and `includeUsage` true if captured.
  - `unknownItemsAndToolsAreSkipped`: add `{"type":"additional_tools",…}`, `{"type":"custom_tool_call",…}`, a `{"type":"web_search"}` tool and a `{"type":"brand_new_thing"}` item to the Codex fixture. It still decodes, and `skipped` names each one.
  - `reasoningItemsWithSummaryOnlyOrContentOnlyAreDropped`
  - `functionCallOutputAsContentArray`: text joined, and an image written to `imageDirectory`.
  - `lateDeveloperMessageBecomesUser`
  - `previousResponseIDIsRejected`: status 400, the exact message.
  - `httpImageURLIsRejected`
  - `badArgumentsJSONIsKeptRaw`
  - `thinkingMapping`: each `reasoning_effort`, `reasoning.effort` and `enable_thinking` case maps to true, false or nil.
  - `toolChoiceNoneDropsTools`
- [ ] **Step 3:** Run `swift test --filter ServeDecoderTests`. Expect FAIL.
- [ ] **Step 4: Implement.** Use `JSONSerialization` or `JSONValue` for the lenient walk; there are no strict `Codable` structs for the item list.
- [ ] **Step 5:** Run the filter again. Expect PASS.
- [ ] **Step 6:** Commit `feat(serve): decode Chat Completions and Responses requests, with captured client fixtures`.

### Task 3: Output parsing and the two encoders

**Files:**
- Create: `Sources/BismuthCore/Serve/ServeOutputParser.swift`, `ServeChatCompletionsEncoder.swift`, `ServeResponsesEncoder.swift`, `ServeIDs.swift`
- Test: `Tests/BismuthCoreTests/Serve/ServeOutputParserTests.swift`, `ServeEncoderTests.swift`, with golden files in `Tests/BismuthCoreTests/Serve/Fixtures/golden/`

**Interfaces:**
- Consumes: `ThinkingSplitter`, `ToolCallParser`, `ToolFormat`, `ToolSpec`, `ToolCall`, `GenerateResult`, `StopReason`, `ServeError`, `ServeToolName`.
- Produces:
  - `public enum ServeDelta: Equatable, Sendable { case thinking(String), text(String), toolCall(ToolCall) }`
  - `public struct ServeOutputParser: Sendable`:
    - `init(format: ToolFormat, tools: [ToolSpec], startsInThinking: Bool)`
    - `mutating func feed(_ piece: String) -> [ServeDelta]`
    - `mutating func finish() -> [ServeDelta]`
  - `public enum ServeIDs { static func make(_ prefix: String) -> String }`
  - `public enum ServeFinish: Sendable { case completed(GenerateResult), stoppedInBismuth(GenerateResult?), failed(ServeError) }`
  - `public struct ServeChatCompletionsEncoder`:
    - `init(model: String, stream: Bool, includeUsage: Bool, toolNames: [String: ServeToolName], created: Int)`
    - `func opening() -> Data`
    - `mutating func encode(_ delta: ServeDelta) -> Data`
    - `mutating func finish(_ end: ServeFinish) -> Data`
    - In non-streaming mode, `opening()` and `encode` return empty `Data` and `finish` returns the whole JSON body.
  - `public struct ServeResponsesEncoder`: the same shape, with `init(model: String, stream: Bool, toolNames: [String: ServeToolName], created: Int)`.
  - `public enum ServeHTTPStatus { static func forNonStreaming(_ end: ServeFinish) -> Int }`: 200 except for `.failed`, which uses the error's own status.
- Parser rules:
  - **Starting inside a think block.** `startsInThinking` is true when the loaded template opens `<think>` in the generation prompt and thinking is on (from Task 5). Text then counts as thinking until `</think>`. This is the API counterpart of the chat's `.reclassifyAsThinking`, which a stream cannot take back.
  - **An unexpected orphan `</think>`** when `startsInThinking` is false: the tag is dropped, and the text already sent stays text.
  - **Malformed calls.** `.malformed(raw, _)` is emitted as `.text(raw)`. `.bareCall` becomes `.toolCall`, unless text was already sent, in which case it becomes `.text` of the JSON.
  - **Call ids.** Every `ToolCall` gets a fresh `ServeIDs.make("call_")` id. The parser's `call-N` ids are never sent.
- Encoder rules:
  - **Chat Completions.**
    - The role chunk comes first.
    - `reasoning_content` deltas carry thinking, and `content` deltas carry text.
    - Each call is one `tool_calls` delta with `index` (0, 1, …), `id`, `type: "function"` and `function: {name, arguments}`, where `arguments` is the whole JSON string.
    - `finish_reason` is `tool_calls` when any call was sent, `length` for `maxTokens`, and `stop` otherwise, including `stoppedInBismuth`.
    - Then a usage chunk (`choices: []`, `usage {prompt_tokens, completion_tokens, total_tokens, prompt_tokens_details.cached_tokens}`) when `includeUsage` is set.
    - Then `data: [DONE]`.
    - A `.failed` end mid-stream sends `{"error":{…}}` and then `[DONE]`.
  - **Responses.**
    - `opening()` sends `response.created` and then `response.in_progress`. Both carry `response {id, object:"response", created_at, status:"in_progress", model, output:[]}`.
    - Thinking opens a `reasoning` item (`output_item.added`), then `response.reasoning_text.delta` events, then `output_item.done` with `summary: []`, `content: [{type:"reasoning_text", text}]` and `encrypted_content: null`.
    - Text opens a `message` item (`output_item.added`, `content_part.added`), then `response.output_text.delta` events, then `output_text.done`, `content_part.done` and `output_item.done`.
    - Each call is a `function_call` item (`output_item.added`, `function_call_arguments.done`, `output_item.done`) with `call_id`, `name`, `arguments` (a string), and `namespace` when `toolNames` maps it.
    - A new kind of delta closes the open item.
    - `completed` sends `response.completed` with `status:"completed"`, the full `output`, and `usage {input_tokens, input_tokens_details.cached_tokens, output_tokens, total_tokens}`.
    - `stoppedInBismuth` sends `response.incomplete` with `incomplete_details.reason: "interrupted"`.
    - `failed` sends `response.failed` with `response.error {code, message}`.
  - **SSE framing.** Each event is `event: <type>\ndata: <json>\n\n`.

- [ ] **Step 1: Write the failing parser tests.**
  - `plainTextStreams`
  - `thinkThenAnswer`
  - `startsInThinkingSplitsAtCloseTag`
  - `orphanCloseTagWithoutStartIsDropped`
  - `qwenXMLCallBecomesToolCall`, using the captured `qwenXML` call shape from `ToolCallParserTests`
  - `hermesJSONCallBecomesToolCall`
  - `malformedBlockBecomesText`
  - `bareJSONReplyBecomesCall`
  - `callIDsAreFreshAndPrefixed`
  - `tagSplitAcrossPiecesIsHeldBack`
- [ ] **Step 2: Write the failing encoder tests.** Golden files cover:
  - Chat streaming with thinking, text and a call, plus usage.
  - Chat non-streaming with the same content.
  - Chat with an error mid-stream.
  - Responses streaming with reasoning, text and a call.
  - Responses non-streaming.
  - Responses interrupted.
  - Responses failed with `context_length_exceeded`.
  - Namespace round trip: the exposed `ns__tool` is sent back as `name: "tool", namespace: "ns"`.

  Ids and `created` are fixed through an injected generator (`ServeIDs.make` uses a `@TaskLocal` seed in tests). Goldens are compared after normalising JSON key order.
- [ ] **Step 3: Write the round-trip test.** `codexDecodesWhatWeEncode`: feed the Responses golden back through `ServeRequestDecoder` as the next turn's input items (output items become input items). It must decode with the same call ids and no skips, except `reasoning`.
- [ ] **Step 4:** Run `swift test --filter "ServeOutputParserTests|ServeEncoderTests"`. Expect FAIL.
- [ ] **Step 5: Implement.**
- [ ] **Step 6:** Run the filter again. Expect PASS. Measure the encode cost per delta, with release `swift test -c release --filter ServeEncoderPerf`, as a small `@Test` gated on `BISMUTH_PERF=1`: 10,000 text deltas through each encoder. Target under 50 µs per delta. Record the numbers in the report.
- [ ] **Step 7:** Commit `feat(serve): thinking and tool-call parsing and both API encoders`.

### Task 4: The engine turn line

**Files:**
- Create: `Sources/BismuthKit/App/EngineTurnLine.swift`
- Modify:
  - `Sources/BismuthKit/App/AppModel.swift`: replace `waitForEngineTurn`, `pauseEngineClaim`, `resumeEngineClaim` and `dropEngineClaimPause` with line calls. `activeReplies`, `replyStarted`/`replyEnded` and `sleepGuard` stay as they are for shutdown and sleep.
  - `Sources/BismuthKit/App/ChatSession.swift`, `ChatSession+Compaction.swift`, `Sources/BismuthKit/Tools/ToolTurn.swift`
- Test: `Tests/BismuthKitTests/EngineTurnLineTests.swift`

**Interfaces:**
- Produces:
  - `@MainActor final class EngineTurnLine`, with:
    - `struct Holder: Equatable, Sendable { let id: UUID; let label: String; let isChat: Bool }`
    - `func take(_ holder: Holder, atFront: Bool = false) async -> Bool`: true once the holder has the turn, false if withdrawn first.
    - `func withdraw(_ id: UUID)`: removes a waiter, so its `take` returns false; or releases the turn if it holds it.
    - `func release(_ id: UUID)`
    - `private(set) var current: Holder?`, `private(set) var waiting: [Holder]`, `var waitingAPICount: Int`
  - `AppModel.turnLine: EngineTurnLine`
  - `ChatSession.waitingFor: String?`: the label of the current holder while this chat waits behind a non-chat holder. Task 8 shows it.
- Rules:
  - No polling: waiters are resumed by continuation.
  - A chat run takes the turn at its start, and releases it while paused on approval or a tool.
  - A chat run takes it again `atFront: true` when it resumes, and releases it at its end.
  - Stop withdraws the run.
  - Compaction holds the turn the way it does today.
  - Today's behaviour, "a stopped chat still finishing holds the engine", is kept: that chat releases only when its generate ends.

- [ ] **Step 1: Write the failing tests.**
  - `firstInFirstOut`: three holders get the turn in order.
  - `atFrontJumpsTheQueue`
  - `withdrawWhileWaitingReturnsFalse`
  - `withdrawWhileHoldingReleases`
  - `noPollingWhileWaiting`: a waiter is resumed by `release` with no sleep.
  - `chatAndAPITakeTurns`: with the fake engine, a chat reply and a line holder labelled "Codex" are interleaved. The fake engine records no overlapping `generate`, and `waitingFor == "Codex"` while the chat waits.
  - `pausedChatResumesAtFront`: a chat paused on approval, an API holder that took the turn, and a second API holder waiting. On approval the chat goes before the second holder.
  - The existing `ToolTurnTests`, `ChatSessionTests`, `CompactionTurnTests` and `StepLimitTests` stay green.
- [ ] **Step 2:** Run `swift test --filter EngineTurnLineTests`. Expect FAIL.
- [ ] **Step 3: Implement** and migrate the call sites. `grep -rn "waitForEngineTurn\|EngineClaim" Sources` must print nothing afterwards.
- [ ] **Step 4:** Run `swift test --filter "EngineTurnLineTests|ToolTurnTests|ChatSessionTests|CompactionTurnTests|StepLimitTests|DurabilityTests"`. Expect PASS.
- [ ] **Step 5: Measure.** Compare the time from send to engine `generate` for a chat reply on master and on this branch with the fake engine (median of 50). It must not be slower, and may be faster since the 20 ms poll is gone. Record both numbers in the report.
- [ ] **Step 6:** Commit `refactor(app): first-in, first-out engine turn line replaces polling`.

### Task 5: Model names, loading for an API client, and the thinking-start fact

**Files:**
- Create: `Sources/BismuthCore/Serve/ServeModelNames.swift`, `Sources/BismuthKit/Serve/AppModel+Serve.swift`
- Modify:
  - `Sources/BismuthCore/Engine/EngineWire.swift`: add `LoadResult.opensThinking: Bool`. Absent on the wire means false.
  - `Sources/BismuthEngine/PromptBuilder.swift` (`probe()`) and `Sources/BismuthEngine/EngineServer.swift`: report it. It is true when the plain probe, rendered with `thinking: true` and the generation prompt, ends with `<think>` after trailing whitespace is trimmed.
  - `Sources/BismuthFakeEngine/main.swift`: a script key that sets `opensThinking`.
  - `Sources/BismuthKit/App/AppModel.swift`:
    - `performLoad` gains `remember: Bool`; `false` skips `setLastModelID`.
    - Store `loadedOpensThinking`.
    - Add `loadedForClient: String?`. It is set by a serve load of a model other than `selectedModelID`, and cleared by any chat load.
- Test: `Tests/BismuthCoreTests/Serve/ServeModelNamesTests.swift`, `Tests/BismuthKitTests/ServeModelTests.swift`, `Tests/BismuthEngineTests/PromptBuilderTests.swift` (add cases)

**Interfaces:**
- Produces:
  - `public enum ServeModelNames { static func slugs(_ models: [(id: String, displayName: String, source: ModelSource)]) -> [String: String] }`, mapping id to slug:
    - lowercase;
    - runs of characters outside `[a-z0-9.]` become `-`, and `-` is trimmed from both ends;
    - on a clash, append `-lmstudio`, `-ollama`, `-hermes` or `-folder` for every member of the clash group;
    - if a clash remains, append `-2`, `-3` and so on, in the catalogue's sort order.
  - `struct ServeModel { slug: String; entry: ModelEntry; contextLength: Int }`
  - `AppModel.serveModels() -> [ServeModel]`: the models whose badge is `.fits`.
  - `AppModel.resolveServeModel(_ name: String) -> Result<ModelEntry, ServeError>`. Order:
    1. `current` means the loaded model, else the selected one, else a 404 with the message "no model is loaded or picked".
    2. An exact slug.
    3. An exact catalogue id.
    4. `bestModelMatch`.
    - A match that doesn't fit gives `model_not_available`, with `row(for:).disabledReason` or "it needs the memory limit raised in Bismuth" as the reason.
  - `AppModel.loadForServe(_ model: ModelEntry, client: String) async -> String?`: nil on success, else the message. It loads exactly `model` through the existing load queue (`runLoad`) with `remember: false`. It never touches `selectedModelID` or `current`.
- [ ] **Step 1: Write the failing tests.**
  - `slugsAreReadableAndUnique`: `Qwen3.6 35B A3B` gives `qwen3.6-35b-a3b`; two sources with the same name get suffixes; a triple clash gets `-2`.
  - `resolveOrder`, covering every branch above, including `current`.
  - `notFittingIsNotAvailable`: a `tooBig` and a `needsLimit` model each give `model_not_available` with the reason.
  - `serveLoadLeavesTheWindowsChoice`:
    - Selected model A is loaded. `loadForServe(B)` loads B.
    - `selectedModelID == A`, the stored `lastModelID == A`, and `loadedForClient == "Codex"`.
    - A chat send then loads A and clears `loadedForClient`.
  - `opensThinkingIsReported`, in `PromptBuilderTests`: a template whose generation prompt ends `<think>\n` gives true; one without gives false.
- [ ] **Step 2:** Run `swift test --filter "ServeModelNamesTests|ServeModelTests|PromptBuilderTests"`. Expect FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** Run the same filter, plus `AppShellTests` and `LiveEngineTests` (non-live parts). Expect PASS.
- [ ] **Step 5:** Commit `feat(serve): model slugs, API loads that keep the window's choice, opensThinking`.

### Task 6: The serve host

**Files:**
- Create:
  - `Sources/BismuthKit/Serve/ServeHost.swift`
  - `Sources/BismuthCore/Serve/ServeActivity.swift`: `ServeActivity`, `ServeActivityEntry`, `ServeOutcome` and `ServeClientName`
- Modify: `Sources/BismuthKit/App/AppModel.swift`: `serveHost: ServeHost?`. It starts in `start()` when enabled (every launch mode) and stops in `shutdown()`.
- Test: `Tests/BismuthKitTests/ServeHostTests.swift` (in the serialized `ProcessSuites` parent), `Tests/BismuthCoreTests/Serve/ServeActivityTests.swift`

**Interfaces:**
- Consumes: Tasks 1 to 5. The settings come from Task 7. Until then the host is built with `ServeHost(app:port:requiredKey:)`, and Task 7 adds the wiring from settings.
- Produces:
  - `@MainActor final class ServeHost`:
    - `init(app: AppModel, port: UInt16, requiredKey: String?)`
    - `func start() async throws -> UInt16`, `func stop()`
    - `private(set) var status: ServeStatus`, where `enum ServeStatus: Equatable { case off, serving(port: UInt16), failed(String) }`
    - `var generatingClient: String?`, `var loadingModel: String?`, `var waitingCount: Int`
    - `private(set) var activity: ServeActivity`
    - `func stopCurrent()`
  - `public struct ServeActivity: Sendable { entries: [ServeActivityEntry] /* newest first, at most 50 */; requests: Int; tokensIn: Int; tokensOut: Int; mutating func record(_: ServeActivityEntry) }`
  - `public struct ServeActivityEntry: Sendable, Equatable { date: Date; client: String; model: String; promptTokens: Int?; outputTokens: Int?; durationMs: Int; outcome: ServeOutcome; loadSeconds: Double?; rereadTokens: Int?; skipped: [String] }`
  - `public enum ServeOutcome: Equatable, Sendable { case done, cancelledByClient, stoppedInBismuth, error(code: String) }`
  - `public enum ServeClientName { static func from(userAgent: String?, originator: String?) -> String }`:
    - a user agent containing `codex` (case-insensitive) or an `originator` starting with `codex` gives `Codex`;
    - `opencode` gives `OpenCode`;
    - `goose` gives `Goose`;
    - otherwise, the user agent's first token before `/`, or `An app`.
- A request's life:
  1. Run the guard.
  2. Route.
  3. Decode, into a per-request folder under `FileManager.temporaryDirectory/bismuth-serve/<uuid>`.
  4. Resolve the model.
     If the request carries images and the model can't see (no `projectorURL` and not a known vision model), answer 400 `<model> can't read images.` before the stream starts.
  5. For streaming requests: `startStream` and `opening()`, and start the 10 s keep-alive ticker.
  6. If `waitingAPICount >= 8`, answer 503 (before the stream starts).
  7. `turnLine.take(Holder(label: client, isChat: false))`.
  8. `loadForServe`, if the model isn't loaded. Measure it into `loadSeconds`.
  9. Build `GenerateParams`:
     - messages from the request, with the model's saved system prompt not added;
     - sampling from `modelSettings(for:)`, overridden by the request;
     - thinking from the request, else the model's setting;
     - tools, plus `toolGrammar: true` when there are tools, and `taskCard: nil`.
  10. `sleepGuard` around the run.
  11. Stream `engine.generate` through `ServeOutputParser(startsInThinking: loadedOpensThinking && thinking)` into the encoder.
  12. `finish`, `release` and `record`.
  13. Delete the image folder. A `defer` covers every path.
- Endings:
  - **Client gone** (`onClientGone`): `engine.cancel(requestID:)` if generating, or `turnLine.withdraw` if waiting. Outcome `cancelledByClient`.
  - **Stop button** (`stopCurrent`): cancel. The encoder gets `stoppedInBismuth`.
  - **Engine stop reasons:**
    - `contextFull`: `failed(.contextFull(model:contextLength:))`, with the context from `loadedContextLength`.
    - `error`, or a thrown `EngineError`: `failed(.engine(message))`.
    - A missing `.finished` after a cancel is handled (no result).
- `/v1/models`: `data` from `serveModels()` (`id` = slug, `object: "model"`, `created: 0`, `owned_by: "bismuth"`) and `"models": []`.

- [ ] **Step 1: Write the failing tests.** They use the fake engine and a raw-socket client against the host on port 0.
  - `modelsListsFittingModelsAndCodexKey`
  - `chatCompletionStreamsTextAndUsage`
  - `responsesStreamsAFunctionCall`: the fake engine script emits a `<tool_call>` block in the loaded format.
  - `nonStreamingBothAPIs`
  - `unknownModelIs404BeforeTheStream`
  - `contextFullIsReportedByName`: the fake engine returns `contextFull`. A Chat stream gets an error chunk naming the model and Context length, then `[DONE]`. A Responses stream gets `response.failed` with `context_length_exceeded`.
  - `disconnectWhileGeneratingCancelsTheEngine`: the client closes mid-stream. The fake engine sees a cancel, the line is empty within 250 ms, the outcome is `cancelledByClient`, and the image folder is gone.
  - `disconnectWhileWaitingLeavesTheLine`
  - `ninthWaiterGets503`
  - `keepAliveCommentsWhileWaiting`: with the ticker interval injectable (200 ms in the test), a waiting stream receives `: waiting` comments.
  - `stopCurrentEndsWithInterrupted`
  - `keyRequiredRejectsMissingBearer`
  - `chatAndAPITakeTurns`, end to end: a chat reply running and an API request queued complete in order, with no -32002.
  - `requestBodiesAreNotLogged`: capture `Logger` output through the existing log test hook, if there is one; otherwise assert that the activity entry holds no message text.
  - `ServeActivityTests`: the cap of 50, newest first, totals; and the `ServeClientName` cases.
- [ ] **Step 2:** Run `swift test --filter "ServeHostTests|ServeActivityTests"`. Expect FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** Run the filter again. Expect PASS. Measure, with the fake engine and a loaded model, the median time from request received to engine `generate` called, over 100 requests. Target under 5 ms. Also measure from client close to engine idle; target under 250 ms. Record both.
- [ ] **Step 5:** Commit `feat(serve): ServeHost runs API requests through the turn line and the engine`.

### Task 7: Serve settings, key and the Settings tab

**Files:**
- Create:
  - `Sources/BismuthCore/Serve/ServeSettings.swift` (`ServeSettings`, `ServeStore`)
  - `Sources/BismuthCore/Serve/ServeSnippets.swift`
  - `Sources/BismuthKit/Settings/ServeSettingsView.swift`
- Modify:
  - `Sources/BismuthCore/Support/BismuthPaths.swift`: `serveFile()` gives `<data>/serve.json`.
  - `Sources/BismuthKit/App/AppModel.swift`: a `serveStore` init parameter, `serveSecrets: any SecretStore` (default `KeychainSecretStore(service: "Bismuth Serve")`), `serveSettings`, and `updateServe(_:)`. That method saves, then starts, stops or restarts the host. A port change restarts it, and turning the switch off also turns `openAtLogin` off.
  - `Sources/BismuthKit/Settings/SettingsWindow.swift`: `SettingsTab.serve` and its `TabStripItem` (id `settings.tab.serve`, title `Serve`).
- Test: `Tests/BismuthCoreTests/Serve/ServeSettingsTests.swift`, `Tests/BismuthKitTests/ServeSettingsViewTests.swift`

**Interfaces:**
- Produces:
  - `public struct ServeSettings: Codable, Equatable, Sendable { enabled = false; port = 11535; requireKey = false; openAtLogin = false }`
  - `public actor ServeStore`: `load()` and `save(_:)`. A corrupt file is set aside, following the `PermissionsStore` pattern. Nothing is written until the first save.
  - `public enum ServeSnippets`:
    - `static func codex(port:model:contextLength:requireKey:) -> String`
    - `static func openCode(port:models:requireKey:) -> String`, using the config format Task 2 found to work with OpenCode 2.4.3 (recorded in the research doc)
  - `AppModel.serveKey() -> String?` and `AppModel.regenerateServeKey()`
- The Codex snippet, exactly:
  ```toml
  model = "<slug>"
  model_provider = "bismuth"
  model_context_window = <contextLength>

  [model_providers.bismuth]
  name = "Bismuth"
  base_url = "http://127.0.0.1:<port>/v1"
  wire_api = "responses"
  ```
  plus `env_key = "BISMUTH_API_KEY"` as the last line when a key is required.
- The view:
  - The layout follows the spec's sketch, with accessibility ids `serve.enabled`, `serve.url.copy`, `serve.port`, `serve.requireKey`, `serve.key.copy`, `serve.key.regenerate`, `serve.openAtLogin`, `serve.contextWarning`, `serve.snippet.codex`, `serve.snippet.opencode` and `serve.activity`.
  - The rows under the switch show only while it is on.
  - The `Open at login` row is wired in Task 8. Here it stores the flag only.
  - Status uses the copy in Global Constraints.
  - Port input accepts 1024 to 65535; any other value is not saved, and the field shows its previous value.
  - The context warning's `Model settings…` opens the existing model settings for that model.
  - Each activity row shows the time, client, model, `prompt→output` tokens, duration and outcome, plus `loaded <model> (N s)` when `loadSeconds` is set and `prompt re-read: N tokens` when `rereadTokens` is over 0. `rereadTokens` is `promptTokens - cachedPromptTokens`.
- [ ] **Step 1: Write the failing tests.**
  - `defaultsAreOffAndPort11535`
  - `storeRoundTripsAndSetsAsideCorrupt`
  - `codexSnippetExact`, both with and without a key.
  - `openCodeSnippetMatchesCapturedFormat`
  - `turningOnStartsTheHostAndOffStopsIt`, using a test port of 0 through an internal override.
  - `portChangeRestarts`
  - `portInUseShowsCopy`
  - `keyIsInTheSecretStoreNotTheFile`: `serve.json` has no key.
  - `contextWarningUnder32K`
  - `offTurnsOpenAtLoginOff`
  - `tabExistsWithItsRows`, through MetalUITesting element queries.
- [ ] **Step 2:** Run `swift test --filter "ServeSettingsTests|ServeSettingsViewTests"`. Expect FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** Run the filter plus `SettingsWindowTests`. Expect PASS.
- [ ] **Step 5:** Commit `feat(serve): Serve settings tab, key in the Keychain, setup snippets`.

### Task 8: The main window, background running and Open at login

**Files:**
- Create:
  - `Sources/BismuthKit/Serve/LoginItem.swift`: `protocol LoginItemControlling`, and `SMAppServiceLoginItem`
  - `Sources/BismuthKit/App/WindowClosePolicy.swift`
- Modify:
  - `Sources/Bismuth/main.swift`:
    - Close while serving closes the window only and resets `mainWindow` and `closing`. With serving off, close behaves as today.
    - A login launch opens no window and keeps the `.regular` policy.
    - `--headless` is unchanged.
  - `Sources/BismuthKit/App/SidebarView.swift`: the status line with `Stop` (id `serve.stop`) while `generatingClient != nil`, and the `Loaded for <client>` badge next to the load state.
  - Chat view: the `Waiting for <client>…` label in place of the typing state when `ChatSession.waitingFor` is set. Find the typing-indicator view with `grep -rn "isGenerating" Sources/BismuthKit/Chat`.
  - `ServeSettingsView`: the `Open at login` row calls `LoginItemControlling`.
- Test: `Tests/BismuthKitTests/ServeWindowTests.swift`, plus additions to `HeadlessLaunchTests`

**Interfaces:**
- Produces:
  - `protocol LoginItemControlling: Sendable { func register() throws; func unregister() throws; var isRegistered: Bool { get } }`
  - `enum WindowClosePolicy { static func onClose(serving: Bool) -> Action }`, where `enum Action { case shutDown, closeWindowOnly }`
  - `enum LaunchKind { static func current(arguments: [String], appleEvent: NSAppleEventDescriptor?) -> Kind }`, where `enum Kind { case normal, headless, login }`
- **Ruling: the login mechanism.**
  - Try `SMAppService.mainApp` first, and detect a login launch through `keyAELaunchedAsLogInItem` on the launch event.
  - If registration fails with the locally signed build in `build/Bismuth.app`, switch to `SMAppService.agent(plistName:)` with `Contents/Library/LaunchAgents/com.bismuth.login.plist`, which passes `--login`, and add the plist to the bundle script.
  - Record which route worked in the report.
- [ ] **Step 1: Write the failing tests.**
  - `closePolicyFollowsServing`
  - `launchKindDetection`, covering all three kinds.
  - `statusLineShowsGeneratingClientAndStopStops`, through MetalUITesting: Stop calls `serveHost.stopCurrent()`.
  - `chatShowsWaitingForClient`
  - `loadedForBadgeShowsAndClears`
  - `openAtLoginTogglesTheLoginItem`, with a fake `LoginItemControlling`.
  - `HeadlessLaunchTests.headlessLaunchServesWhenEnabled`: launch the built app with `--headless`, a temporary data dir whose `serve.json` has `enabled: true`, and a free port. `GET /v1` answers. Kill only that PID.
- [ ] **Step 2:** Run `swift test --filter "ServeWindowTests|HeadlessLaunchTests"`. Expect FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** Run the filter again. Expect PASS. Then build the bundle (`scripts/bundle` or the repo's bundling command) and check by hand that the window closes while serving and the Dock click reopens it. Use a temporary data dir via `BISMUTH_DATA_DIR`. Record the result in the report.
- [ ] **Step 5:** Commit `feat(serve): background running while serving, open at login, window status line`.

### Task 9: Live clients, measurements and docs

**Files:**
- Create:
  - `Tests/BismuthKitTests/LiveServeTests.swift`, gated on `BISMUTH_LIVE=1`
  - `Sources/bismuth-bench/ServeBench.swift`
  - `docs/serve-hands-on.md`, `docs/rulings/2026-12-10-local-server.md`, `docs/serve-followups.md`
- Modify: `Bench/results/perf-history.jsonl` (git-ignored; append only)

- [ ] **Step 1: Live tests.** These need the GPU: ask the controller for a "go" and take the lock.
  - `codexRunsAToolLoop`:
    - Start the app's `AppModel` with serving on, on a free port, with a small model (`Nemotron 4B` or the smallest that fits) at 32 K context in a temporary settings file.
    - Run `codex exec --full-auto "create a file named hello.txt containing hi, then print it"` in an empty temporary folder, with an isolated `CODEX_HOME` and the snippet config.
    - Pass when the file exists with `hi` and the activity log holds two or more `done` entries.
  - `openCodeRunsAToolLoop`: the same task through `opencode run` with isolated `HOME`/`XDG_*`.
  - Run each 5 times. Record the success rate and the median time to first token, compared with the same prompt sent in a Bismuth chat.
- [ ] **Step 2: Bench.**
  - Add `bismuth-bench serve`, using the fake engine. It measures:
    - request to `generate` (median and p95 over 200 requests);
    - encode cost per delta;
    - client close to engine idle.
  - Add the off-state check: the existing chat time-to-first-token bench on master and on the branch with serving off. Use the same model; GPU lock.
  - Append the results to `Bench/results/perf-history.jsonl`.
- [ ] **Step 3: Docs.**
  - `docs/serve-hands-on.md`: turn it on; copy the Codex snippet into `~/.codex/config.toml` (the user does this, never a test); the OpenCode config; expected results; the table of measured numbers; a check that a web page can't reach it (`curl -H "Origin: https://example.com"` gives 403).
  - `docs/rulings/2026-12-10-local-server.md`: every ruling from the ledger, verbatim.
  - `docs/serve-followups.md`: deferred minor issues, the thinking passback, `tool_choice` required, menu-bar icon, LAN, and the Ollama API.
- [ ] **Step 4:** Commit `test(serve): live Codex and OpenCode runs, bench, hands-on doc`.
