# Bismuth local model server: design

Date: 2026-12-10. Status: approved by the user 2026-12-10.

## Intent

The user wants the coding agents they run from Alloy (Codex, OpenCode, and possibly Goose) to be able to use the model Bismuth already runs. They expect to use either Bismuth or Alloy at a time, not both at once, but they want the option, behind a Settings switch.

Today, only Bismuth's own chat window and its terminal client can use the model. This stage adds a local, OpenAI-style web API on 127.0.0.1 so any app on this Mac can use it.

What success looks like:
- In Alloy, the user points Codex or OpenCode at `http://127.0.0.1:<port>/v1`.
- They pick one of Bismuth's models.
- The agent works: it streams replies and thinking, calls tools, and runs multi-step loops.
- Bismuth loads the model the agent asks for, and the user's chats still work. They take turns with the agent.

## Goals

- **G1.** One Settings switch, "Serve models to other apps", off by default. When it is off, no port is open.
- **G2.** Listen on 127.0.0.1 only. The port is shown and can be changed.
- **G3.** Support the two APIs the clients need:
  - Chat Completions (`POST /v1/chat/completions`), used by OpenCode and Goose.
  - Responses (`POST /v1/responses`), which Codex now requires because its `wire_api = "chat"` option was removed.
  - Both stream, with tool calls and thinking.
- **G4.** `GET /v1/models` lists Bismuth's models. A request naming a model that isn't loaded makes Bismuth load it, after any running reply ends.
- **G5.** One model and one reply at a time, shared fairly. An API request waits while a chat replies, and a chat waits while an API request generates. Both show the wait to the user.
- **G6.** While serving, closing the window keeps Bismuth running, and an "Open at login" option is available.
- **G7.** Settings shows what's happening: whether it is serving, which app is generating, what's waiting, recent requests and token totals.
- **G8.** Stopping a client really stops the work. When an agent disconnects mid-stream, generation stops within a token or two.

## Non-goals (v1)

- Other machines on the LAN (no `0.0.0.0`, no TLS).
- The Ollama-native API (`/api/chat`, `/api/tags`).
- `/v1/completions` (legacy text), `/v1/embeddings`, audio, and image generation.
- Stored responses: `previous_response_id`, `conversation`, and `store: true`. Codex never sends `previous_response_id` over HTTP and always sends `store: false`.
- Running Bismuth's own tools (shell, browse, MCP) for an API client. The client runs its own tools. Bismuth only returns the calls.
- More than one model in memory, or two replies at once.
- Keeping API conversations in Bismuth's chat history.

## Anti-goals (failures even if it "works")

- **A1.** A web page in the user's browser can drive the model. See the browser safety rules (R-S).
- **A2.** An agent silently changes the user's chat. The model it loads for itself must not change which model the user picked in the window, and must not stop a chat reply.
- **A3.** A chat reply and an API reply collide, so one of them fails with "a generation is already running".
- **A4.** The server keeps generating for a client that hung up.
- **A5.** Closing the window while serving leaves a `bismuth-engine` running with no way to quit it.
- **A6.** Serving slows Bismuth down when the switch is off. The off state costs nothing: no listener and no extra work per reply.

## Constraints from the code today

From the 2026-12-10 code map (master 721f4c8):
- **Engine input.** The engine takes `GenerateParams`: messages, sampling, a thinking Bool, tools, and the tool grammar. It applies the model's Jinja template, so the app never builds prompt text.
- **Parsers can be reused.** `ThinkingSplitter` (`<think>` splitting) and `ToolCallParser` (formats `qwenXML`, `hermesJSON`, `generic`; the format comes from `LoadResult.toolFormat`) are plain BismuthCore structs. The server reuses them as they are.
- **One generation at a time.**
  - The engine rejects a second concurrent `generate` with error -32002.
  - The app coordinates chats by polling (`AppModel.replyStarted`/`replyEnded`/`waitForEngineTurn`, which sleeps 20 ms, and `pauseEngineClaim` while a reply waits on a tool).
  - The engine keeps one KV prompt cache plus one checkpoint, so alternating conversations re-prefill each time.
- **Model loading.** `AppModel.select(model:)` stops the open chat's reply before it loads, so the server must not call it. `ensureLoaded` and `runLoad` give "latest request wins, one load at a time".
- **Context length** is per model in `settings.json`. The default is `min(8192, model max)`.
- **Usage counts.** `GenerateResult` reports `promptTokens`, `generatedTokens`, `cachedPromptTokens` and `stopReason` (`endOfText`, `maxTokens`, `cancelled`, `contextFull`, `error`). There is no tokenizer RPC.
- **Images** go to the engine as file paths (`WireMessage.imagePaths`). Models without a projector reject them with -32003.
- **No TCP listener exists.** `SocketServer` is Unix-domain only, and there is no HTTP parser. Network.framework is not used yet. The minimum is macOS 14.
- **Window close** currently runs `model.shutdown()`, which stops the engine, MCP and the control socket. `mainWindow` is never reset to nil, so a later `openMainWindow()` does nothing.
- **Login items.** Nothing uses `SMAppService` yet. `--headless` sets the accessory policy.
- **The UI is MetalUI.** Any MetalUI gap goes to the MetalUI session.

## Client facts that bind the design

Researched 2026-12-10 against Codex 0.172 and OpenCode 2.4/2.5. Both are installed on this Mac. Sources are in the research notes.

**Codex (Responses):**
- Codex calls `POST {base}/responses` with `stream: true`, `store: false`, `tool_choice: "auto"`, `include: ["reasoning.encrypted_content"]`, and an ever-changing set of extra top-level fields.
- `input` items are `message` (roles user, assistant, developer, system; content `input_text`, `output_text`, `input_image`), `reasoning`, `function_call`, `function_call_output`, `custom_tool_call` and its output, plus types Codex adds over time (`additional_tools`, `local_shell_call`, `web_search_call`, and others).
- **Unknown item types and unknown tool types must be skipped, never rejected with 400.** Strict parsers broke llama.cpp (issues 30859 and 32360).
- Codex calls `GET {base}/models?client_version=…` and decodes `{"models":[…]}`, not OpenAI's `data`. A decode failure only logs.
- It runs tool calls only from `response.output_item.done`. `response.completed` must carry `response.id`. A stream that ends without `response.completed` counts as an error and is retried up to 5 times.
- `stream_idle_timeout_ms` is 300 s by default.
- It sends `Authorization` only if `env_key` is configured.

**OpenCode and Goose (Chat Completions):**
- They call `POST {base}/chat/completions` with `stream: true` and `stream_options.include_usage`.
- Tool calls arrive as `tool_calls` deltas keyed by `index`. The first delta for an index carries `id` and `function.name`.
- `finish_reason` must be `tool_calls` when tools were called, or the agent loop stops.
- Thinking is read from `delta.reasoning_content` (also `reasoning`).
- The stream ends with `data: [DONE]`.
- Errors are `{"error":{"message","type","param","code"}}`.
- Header timeout is about 5 min, and chunk gaps of 5 to 15 min are allowed.

## Approaches considered

- **A: a server inside the Bismuth app (chosen by the user).**
  - The app listens on 127.0.0.1 and turns each request into the same `GenerateParams` a chat sends.
  - Requests take turns with chats through the app's existing turn-taking.
  - Tool calls and thinking are read by the chat's own parsers.
  - Result: one model in memory, normal model loading, and one place for the switch and the usage numbers.
- **B: a separate `bismuth-serve` program talking to the app over the control socket.** Rejected. It adds a hop, a second process to manage, and new socket messages, and gains nothing, because the app still does the work.
- **C: llama.cpp's own `llama-server` on the same model file.** Rejected for three reasons:
  - It holds a second copy of the model. The 22 GB Qwen can't fit twice.
  - It can't share the one-reply-at-a-time line with chats.
  - It skips Bismuth's tool-call handling, and its Responses support has open Codex bugs.

## Design

### Parts

All the protocol work lives in BismuthCore, where it is pure and testable without the app. The glue lives in BismuthKit. Proposed file names are left to the plan.

1. **HTTP listener (Core).**
   - A small HTTP/1.1 server on Network.framework (`NWListener`), bound to `127.0.0.1:<port>` with the loopback interface required.
   - It handles keep-alive and request bodies sent with Content-Length or chunked.
   - The body cap is 64 MB, for images. The header cap is 64 KB. Idle connections close after 60 s.
   - Responses are either JSON or SSE (`text/event-stream`, chunked).
   - It notices a client disconnect while waiting or streaming, and tells the request handler.
   - It knows nothing about OpenAI.
2. **Request translation (Core).**
   - Decodes a Chat Completions or Responses body into one internal `ServeRequest`, which holds:
     - the model name;
     - the messages as `WireMessage`s, with images written to temporary files;
     - the tools as `ToolSpec`s;
     - sampling overrides, the thinking choice, max tokens, and whether to stream.
   - Lenient by rule: unknown top-level fields, unknown input items and unknown tool types are skipped and counted. They appear in the request log, not as errors.
3. **Reply encoding (Core).**
   - Turns the engine's text pieces, after `ThinkingSplitter` and `ToolCallParser`, into one of two outputs:
     - Chat Completions chunks, or a single JSON reply when `stream` is false;
     - the Responses event sequence (`response.created`, `response.output_item.added`, `response.output_text.delta`, `response.reasoning_text.delta`, `response.output_item.done`, `response.completed`), or a single Response object when `stream` is false.
   - A golden-file test suite pins both formats.
4. **Serve host (Kit, `@MainActor`).**
   - Owns the listener while the switch is on.
   - For each request, it resolves the model, waits its turn, makes sure the model is loaded without touching the window's choice, runs `engine.generate`, and streams the result back.
   - It records usage and shows status. It starts and stops with `AppModel.start()`/`shutdown()` and with the switch.
5. **Turn line (Kit): a small change to today's turn-taking.**
   - A real first-in, first-out line replaces the 20 ms polling. Chat replies and API requests both join it. The chat side keeps its pause rule: a reply waiting on approval or a tool gives up its turn.
   - Each entry has a label, "Chat" or the client's name, so the UI can say who is ahead.
   - Ruling for the plan: this replaces `waitForEngineTurn`'s polling rather than adding a second mechanism beside it.
6. **Settings tab "Serve" (Kit).** A third tab after Permissions and MCP servers. See "What the user sees".
7. **Window and login changes (app target).** See "Background running".

### Endpoints

| Method and path | Purpose |
|---|---|
| `GET /v1/models` | Lists the models. One JSON object carries both OpenAI's `{"object":"list","data":[{id, object:"model", created, owned_by:"bismuth"}]}` and Codex's `"models": []`. The empty Codex list makes Codex use its defaults for an unknown model, which means plain function tools. |
| `POST /v1/chat/completions` | Chat Completions. Streaming and non-streaming. |
| `POST /v1/responses` | Responses. Streaming and non-streaming. Stateless. |
| `GET /` and `GET /v1` | A one-line JSON health reply (`{"ok":true,"name":"Bismuth"}`), for clients that probe. |

The same paths also answer without the `/v1` prefix, for clients configured with a bare base. Anything else gets 404 with the OpenAI error shape.

### Models and names

- **Which models are listed:** every catalogue model whose fit badge is "fits". Models that need the memory limit raised, are too big, or are offline are left out, because loading them needs the user's say. Their names are still recognised, and a request for one gets a clear 400 that says why and what to do in Bismuth.
- **Names:**
  - Each model's API id is a short slug of its display name, lowercase with spaces as `-`. When two models share a slug, the source is appended (`-lmstudio`, `-ollama`). Examples: `qwen3.6-35b-a3b`, `nemotron-nano-4b`.
  - Requests may also use the catalogue id, or a close name, via the same matching `/model` uses (`bestModelMatch`).
  - The special id **`current`** means "whatever Bismuth has loaded, or the model picked in the window". Users who never want an agent to switch models can put that in the agent's config.
- **Switching:** when the request's model isn't loaded, the request first waits its turn, then loads the model through the same load path chats use. The window's picked model (`selectedModelID`) is not changed (A2). If the user's next chat message is for a different model, Bismuth loads that one back. The window shows "Loaded for Codex" while an API-loaded model differs from the picked one.
- **Context length:** the model's own saved setting, the same as chats use.
  - Coding agents send large prompts. Codex's tools and instructions alone run to roughly 10 to 15 K tokens.
  - When the loaded or picked model's context is under 32 K, the Serve tab warns.
  - A request that overflows fails with code `context_length_exceeded` (Codex knows that code). The message names the model and says where to raise the context.

### A request's life

1. Check safety (R-S) and the key, if one is required. Parse the request. An unknown model or an unusable request is answered at once with 400 or 404.
2. For streaming requests, send the headers and the opening event at once: `response.created` for Responses, a role-only chunk for Chat Completions. Then join the turn line. While waiting or loading, send an SSE comment (`: waiting`) every 10 s, so the 5-minute client timeouts never fire on a long wait.
3. On its turn: if the model differs, load it. A failed load gives `response.failed`, or an error chunk followed by `[DONE]`.
4. Generate with these settings:
   - Sampling: the request's `temperature`, `top_p`, `max_tokens`/`max_output_tokens`/`max_completion_tokens` and `seed` when given; otherwise the model's saved settings.
   - Thinking:
     - Chat Completions: `reasoning_effort` (`none` or `minimal` turns it off; anything else turns it on), or `chat_template_kwargs.enable_thinking`.
     - Responses: `reasoning.effort`, with the same mapping.
     - Neither given: the model's saved setting.
   - Tools: the request's function tools become `ToolSpec`s. The grammar is used under the same rule chats use (not for qwenXML). `tool_choice: "none"` sends no tools. `"required"` and a named function are treated as `"auto"` in v1, and that is written down.
5. Stream the output:
   - Thinking goes to `reasoning_content` deltas, or to Responses `reasoning` items with `reasoning_text` deltas.
   - Answer text goes to `content` or `output_text` deltas.
   - Each parsed tool call becomes:
     - for Chat Completions, a `tool_calls` delta carrying `id`, `name` and the full `arguments` JSON string in one delta;
     - for Responses, a `function_call` item (`call_id`, `name`, `arguments`), with `output_item.added`, then `.done`.
   - Earlier thinking that the client sends back (Responses `reasoning` items, `reasoning_content` on assistant messages) is dropped, the same as chats drop it. The engine's wire format doesn't change. Passing thinking back is a follow-up if tool-loop reliability measures poorly.
   - Call ids are unique: `call_` plus 24 random characters.
   - A malformed call becomes plain text, the way chats show it. It never becomes a broken call.
6. Finish:
   - Chat Completions: `finish_reason` is `tool_calls` if any call was emitted, `length` for `maxTokens`, and `stop` otherwise. Then the usage chunk, if asked for, then `[DONE]`.
   - Responses: `response.completed` with the `id`, the full `output` list, and `usage` (`input_tokens`, `input_tokens_details.cached_tokens`, `output_tokens`, `total_tokens`).
   - `contextFull` becomes an error, as above.
7. **Disconnect.** When the client hangs up while waiting, the request leaves the line. When it hangs up while generating, the engine request is cancelled and the turn passes on. Both are logged as "Cancelled by client".
8. Images are deleted when the request ends, however it ends.

### Turn-taking with chats

- The line is first-in, first-out across chats and API requests.
- A multi-step agent run is a series of separate requests. A chat message can slip in between two agent steps. That's fair, but the KV cache then re-prefills, so the next agent step pays its prompt again.
- That cost is accepted, since the user expects to use one or the other. It is shown in the request log ("prompt re-read: N tokens").
- **While an API request generates:**
  - A chat message the user sends waits in the line. The chat shows "Waiting for Codex…" in place of the usual typing state.
  - The window's status area shows "Serving · Codex is generating" with a **Stop** button, which cancels that API request. The client gets a normal stop. For Chat Completions that is `finish_reason: "stop"`; for Responses it is `response.incomplete` with reason `interrupted`, which Codex treats as an interruption rather than an error.
- **While a chat replies,** API requests wait, and Settings shows them as "waiting".
- **A paused chat run goes back in at the front.** When a chat reply finishes waiting on an approval or a tool, its next step joins the front of the line, ahead of waiting API requests. A chat run in progress finishes promptly, and requests don't overtake it after every tool.
- **Model switches between the two sides are allowed.** Each switch reloads the model, which can take tens of seconds for a large one.
  - When chats and an agent use different models at the same time, they take turns loading, and that cost is accepted. The user expects to use one or the other, and the `current` alias avoids switching altogether.
  - The request log shows "loaded <model> (N s)" on the request that paid for the load, so the cost is visible.
  - No "sticky model" rule in v1.
- **Line limit:** at most 8 API requests can wait. The ninth gets 503 `server_is_overloaded` with `Retry-After: 5`. Codex retries that code.

### Browser safety (R-S)

The server must not be usable by a web page (A1). Every request must pass all of these:
- **R-S1.** The `Host` header is `127.0.0.1:<port>` or `localhost:<port>`. This blocks DNS rebinding.
- **R-S2.** An `Origin` header, if there is one, must be `http://127.0.0.1:<port>` or `http://localhost:<port>`. Anything else gets 403, including `null`. Agents send no `Origin`.
- **R-S3.** POST bodies must be `Content-Type: application/json`, or the request gets 415. That forces a browser preflight, and the server answers `OPTIONS` with 403 and no CORS headers.

Also:
- **Optional key.**
  - Off by default, since local agents work without one.
  - When "Require a key" is on, Bismuth makes a random key, shows it with Copy and Regenerate buttons, and keeps it in the Keychain (service "Bismuth Serve", reusing `SecretStore`).
  - Requests without `Authorization: Bearer <key>` get 401.
- **Never logged.** Request and response bodies are not logged or saved. The request log keeps only metadata.

### Background running

- **Window close while serving:**
  - The window closes, but Bismuth keeps running. The engine, MCP servers and the control socket stay up, and any chat reply in progress continues.
  - The Dock icon stays, so a Dock click reopens the window, and ⌘Q or the Dock's Quit menu quits.
  - When serving is off, closing the window behaves as it does today: everything shuts down and the app quits.
  - Part of this change: `mainWindow` is reset when the window closes, so reopening works.
- **Quit while serving:** quitting stops any API generation, and clients see the connection drop. There is no extra confirmation, because the Dock's Quit is a deliberate act.
- **Open at login** (a switch in the Serve tab, shown only while serving is on):
  - It registers Bismuth to start at login. A login start opens no window but shows the Dock icon, and serving starts as soon as the app is up.
  - Mechanism: `SMAppService.mainApp`, with login-launch detection through the launch Apple event's `keyAELaunchedAsLogInItem`. If that fails with the locally signed build, use `SMAppService.agent` with a bundled LaunchAgent plist that passes `--login`.
  - The builder picks whichever works with this build's signing and records the choice.
  - Turning serving off also turns "Open at login" off.
- **Headless start (`--headless`, how the terminal client launches Bismuth):** serving follows the switch in every launch mode. A headless start therefore serves too, and quits the way it does today, through the terminal client's `quit` or by opening Bismuth and pressing ⌘Q. Headless mode doesn't change.
- **Model at startup when serving:** nothing extra is loaded at startup. The first request loads its model, as chats do today. (Auto-load of the last model when it fits is unchanged.)

### What the user sees

```
Settings ▸ [Permissions] [MCP servers] [Serve]

Serve models to other apps                         [ ON ]
  Apps on this Mac can use Bismuth's models at
  http://127.0.0.1:11535/v1                         [Copy]
  Port  [11535]                    ● Serving · idle
  Require a key                                     [ off ]
  Open at login                                     [ off ]

  ⚠ Qwen3.6 35B-A3B is set to 8K context. Coding agents
    need 32K or more.                    [Model settings…]

Set up an agent
  Codex      config.toml snippet                     [Copy]
  OpenCode   opencode.json snippet                   [Copy]

Activity since Bismuth started
  Requests 42 · Tokens in 512K · out 18K
  10:41  Codex     qwen3.6-35b-a3b   9.1K→310   4.2 s  done
  10:40  Codex     qwen3.6-35b-a3b   8.7K→ 95   1.9 s  done
  10:38  OpenCode  nemotron-nano-4b   —         —      cancelled by client
  …
```

- **Status:**
  - "Off".
  - "Serving · idle".
  - "Serving · <client> generating" or "loading <model>" or "N waiting".
  - "Can't serve: port 11535 is in use". The listener error is shown, and the switch stays on so a port change retries.
- **Client name:**
  - From `User-Agent`: `codex_cli_rs` shows as Codex, `opencode` as OpenCode, `goose` as Goose.
  - From Codex's `originator` header.
  - Otherwise, the first word of the user agent.
- **Activity:** in memory only, kept since the app started. The last 50 requests show time, client, model, prompt→output tokens, duration, and outcome (done, cancelled by client, stopped in Bismuth, error with code).
- **Setup snippets:** the Codex `config.toml` provider block (`wire_api = "responses"`, `base_url`, `model`, `model_context_window`) and the OpenCode provider JSON, both filled in with the current port and model names.
- **Port:** 11535 by default. It is saved with the switch and key setting in a new `serve.json`, using the `PermissionsStore` pattern. The default port is my call: it clashes with nothing common (Ollama is 11434, LM Studio 1234, llama-server 8080).

The main window shows a quiet line in its status area only while serving and an API request is active: "Serving · Codex is generating   [Stop]". Otherwise, serving is invisible in the window.

## Error mapping

| Situation | HTTP before the stream starts | After the stream starts |
|---|---|---|
| Bad JSON or missing `model`/`messages`/`input` | 400 `invalid_request_error` | — |
| Unknown model | 404 `model_not_found` | — |
| Model not offered (needs limit, too big, offline) | 400 `model_not_available`, with the reason | — |
| Image sent to a model that can't see | 400 `invalid_request_error`, "this model can't read images" | — |
| `previous_response_id` set | 400 `invalid_request_error`, "Bismuth doesn't store responses; send the full input" | — |
| Line full | 503 `server_is_overloaded`, `Retry-After: 5` | — |
| Load failed | — | Chat: error chunk, then `[DONE]`. Responses: `response.failed`. |
| Context full | — | Code `context_length_exceeded` |
| Engine crashed or restarted | — | Code `server_error`, retryable |
| Stopped in Bismuth | — | Chat: `finish_reason: "stop"`. Responses: `response.incomplete` with reason `interrupted`. |

Streaming requests start the stream at once, so most failures arrive inside the stream. Non-streaming requests get the HTTP status instead.

## Measurement (standing rule: measure every change)

- **Off-state cost:** a chat reply's time-to-first-token with the switch off, before and after this change, must be equal within noise. The turn line replaces polling, so a small gain is possible.
- **Server overhead:** the time from receiving a request to the engine call for a loaded model (target under 5 ms), and the encoding cost per token (target under 50 µs). Both are measured with a fake engine.
- **End to end, live, GPU-coordinated:**
  - Codex 0.172 and OpenCode 2.4 against the server on a small model (Nemotron 4B or similar): one tool-using task each.
  - Record time-to-first-token compared with the same prompt in a Bismuth chat.
  - Record the tool-call success rate over 5 runs.
- **Disconnect:** the time from the client closing to the engine going idle (target under 250 ms).
- Results are appended to `Bench/results/perf-history.jsonl`.

## Testing approach

- **Core golden tests for translation and encoding.** Recorded real request bodies from Codex 0.172 and OpenCode 2.4 (captured once from the installed clients against a fake listener; secrets removed). Edge cases are pinned:
  - unknown items or tools are skipped;
  - `reasoning` items have only `summary` or only `content`;
  - `function_call_output` comes as a string or as a content array;
  - developer and system roles;
  - images as data URLs.
- **Listener tests** on an ephemeral port:
  - keep-alive and chunked bodies;
  - the size limits;
  - Host, Origin and Content-Type checks;
  - disconnect while waiting and while streaming;
  - the port already in use.
- **Kit tests with the fake engine:**
  - turn-taking between a chat and API requests;
  - the line limit;
  - the window's model choice not changing on an API switch;
  - Stop from the window;
  - the key check;
  - the window close keeping the app alive only while serving.
- **Live tests:**
  - Gated on `BISMUTH_LIVE`. They drive the real `codex exec` and `opencode run` against a temporary home, with no access to the user's real Codex or OpenCode config.
  - Codex must be set up through `CODEX_HOME` pointing at a temporary folder. OpenCode gets the same treatment with its config path.
- **Test hygiene:** tests use temporary data dirs and `MemorySecretStore`, never the real Keychain.

## Left to the builder

- The file and type names, and the HTTP parser's internals.
- Whether the listener uses Network.framework or the existing socket plumbing adapted for TCP. Network.framework is preferred, since nothing in the code does TCP yet.
- The exact `SMAppService` route, recorded once tried.
- How namespace tools (Codex MCP tools) are handled. Either flatten them to `namespace__name` for the model and split them back into `name` plus `namespace` on the `function_call`, or skip them in v1. Choose after looking at a real Codex request with MCP tools configured.
- The wording of the copy, within the plain-language rules.

## Calls I made (to check while reading)

1. Port 11535 by default.
2. No key by default, with an optional "Require a key". The browser safety checks are always on.
3. Only models that fit are listed. `current` is an alias.
4. The API uses each model's saved context length, with a warning under 32 K. The alternative, a separate context size for API use, would make Bismuth reload when chats and agents alternate.
5. An agent loading a model doesn't change the window's picked model. The next chat message switches back.
6. Closing the window while serving keeps the Dock icon. A login start opens no window but shows the Dock icon. There is no menu-bar icon in v1, since MetalUI has no status-item API that I know of.
7. The activity log is in memory only. No bodies are ever stored.
8. `tool_choice` values `required` and a named function are treated as `auto` in v1.
9. The turn line replaces the 20 ms polling for chats too.
10. A chat run that comes back from a tool or an approval goes to the front of the line. Model switches between chats and agents are allowed, and each costs a reload. There is no "sticky model" rule.
11. Serving runs in every launch mode, headless included.
12. Earlier thinking sent back by clients is dropped, the same as in chats.
