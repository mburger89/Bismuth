# Local OpenAI-compatible server: client requirements (researched 2026-12-10)

Legend: [C] confirmed in source/docs, [I] inferred from source, [U] unconfirmed.
Codex source = https://github.com/openai/codex (main, codex-rs/). Fetched raw files, not release tags.

## 1. Codex CLI

### Config [C]
Docs: https://developers.openai.com/codex/config-advanced (redirects to learn.chatgpt.com/docs/config-file/config-advanced)
```toml
model = "my-model"
model_provider = "bismuth"
[model_providers.bismuth]
name = "Bismuth local"
base_url = "http://127.0.0.1:PORT/v1"   # Codex appends "/responses" (and "/models")
wire_api = "responses"                   # only valid value
env_key = "BISMUTH_API_KEY"              # optional; omit => no Authorization header
request_max_retries = 4                  # default 4 (max 100)
stream_max_retries = 5                   # default 5
stream_idle_timeout_ms = 300000          # default 300000
supports_websockets = false              # default false for custom providers
```
- `--oss` / `--local-provider <id>` / top-level `oss_provider = "ollama" | "lmstudio"` pick the built-in local providers.
  Built-ins: `ollama` -> http://localhost:11434/v1, `lmstudio` -> http://localhost:1234/v1, both `wire_api=Responses`,
  `requires_openai_auth=false`, no env_key, websockets off. Env overrides `CODEX_OSS_BASE_URL`, `CODEX_OSS_PORT` (experimental).
  Source: codex-rs/model-provider-info/src/lib.rs (create_oss_provider, ~L767-L975).
  A custom `[model_providers.x]` is simplest for us; `CODEX_OSS_BASE_URL` with `--oss` also works but ties to ollama/lmstudio client code (they probe /api/tags etc. [U]).
- `env_key`: if set, the env var must be non-empty or Codex errors out before any request (lib.rs `api_key()`). Any non-empty dummy string works.

### wire_api = "chat" [C]
Removed. Deserializing it fails with: "`wire_api = "chat"` is no longer supported. How to fix: set `wire_api = "responses"`".
Also `ollama-chat` provider id removed. See https://github.com/openai/codex/discussions/7782 and lib.rs L114-L144.
=> Responses API is mandatory. Chat Completions is not usable from Codex.

### Endpoints called [C/I]
- `POST {base_url}/responses`, SSE (`stream:true` always). codex-api/src/endpoint/responses.rs (path "/responses").
- `GET {base_url}/models?client_version=<ver>` (codex-api/src/endpoint/models.rs). IMPORTANT: it decodes
  `ModelsResponse { models: [ModelInfo] }` (Codex catalog format, key `models`, not OpenAI `{"object":"list","data":[...]}`).
  ModelInfo has many required fields (slug, display_name, supported_reasoning_levels, shell_type, visibility, supported_in_api,
  priority, support_verbosity, truncation_policy, ... see codex-rs/protocol/src/openai_models.rs L441+).
  Failure to decode only logs; Codex then falls back to built-in/unknown-model defaults [I, not traced end to end].
  Safe plan: return 200 with `{"models":[]}` or a full ModelInfo list, or also add `data` for other clients (same JSON object can carry both keys). Set `model` explicitly in config.toml so Codex doesn't need discovery. Context window: set `model_context_window` in config.toml (unknown slug has `context_window: null`).
- No `/chat/completions`, `/v1/completions`. Websocket transport only if `supports_websockets=true` (we leave false).
- Optional: `ETag` response header on /models is read (cache validation) [C].

### Request body (HTTP) [C] codex-api/src/common.rs `ResponsesApiRequest`, core/src/client.rs ~L1395-1470
Fields in order: `model`, `stream:true`, `service_tier?`, `input[]`, `tools?`, `tool_choice:"auto"`, `parallel_tool_calls:bool`,
`reasoning:{effort?,summary?}|null`, `store:false`, `stream_options?` (only for OpenAI providers), `include:["reasoning.encrypted_content"]`,
`prompt_cache_key`, `prompt_cache_options?`, `text?` ({verbosity?, format json_schema for output_schema}), `client_metadata{}`.
- `store` is always `false`. `previous_response_id` is NOT sent over HTTP (only in the websocket path). Server can be stateless. [C]
- `include` always has `reasoning.encrypted_content`; local server should ignore it (no encrypted content to return; Codex tolerates `encrypted_content: null`) [I].
- `parallel_tool_calls` = true normally; ignore or honor.
- `reasoning` sent as object with `effort`/`summary` per model info; ignore unknown values.
- Be lenient: ignore unknown top-level fields (new ones appear often: client_metadata, prompt_cache_options, request_country, access_programs).
- `input` item types (ResponseItem, codex-rs/protocol/src/models.rs L1147+), all `type`-tagged:
  - `message` {role: user|assistant|developer|system, content:[{type:input_text|output_text|input_image,...}], id?, status?, phase?}
  - `reasoning` {id?, summary:[{type:"summary_text",text}], content?:[{type:"reasoning_text"|"text",text}], encrypted_content:null|string}
  - `function_call` {name, namespace?, arguments:<JSON string>, call_id, id?, status?}
  - `function_call_output` {call_id, output: string OR content-item array (input_text/input_image)}
  - `custom_tool_call` {call_id, name, input} and `custom_tool_call_output` {call_id, output} (freeform tools)
  - `local_shell_call`, `tool_search_call`/`_output`, `web_search_call`, `image_generation_call`, and `additional_tools` {role, tools:[{type:namespace,...}]}
  - Lenient parsing needed: llama.cpp issue #30859 shows `additional_tools` item (Codex "Code Mode"/unified_exec, gated by a server-side OpenAI flag) breaking a strict parser with 400.
    Rule: skip unknown input item types instead of 400.
- `tools` types (tools/src/tool_spec.rs `ToolSpec`): `function` {name,description,parameters,strict}, `namespace` {name,tools:[...]}, `tool_search`,
  `web_search`, `custom` (freeform: {type:"custom",name,description,format:{type:"grammar",syntax,definition}}).
  Which ones go out depends on ModelInfo: `apply_patch_tool_type` (Some(Freeform) => `custom` apply_patch; None => no apply_patch tool at all; the captured Codex 0.172 request offers none, and apply_patch is only a shell-command convention in its instructions),
  `shell_type`, `web_search_tool_type`. Unknown-slug fallback ModelInfo has apply_patch_tool_type=None, shell_type=UnifiedExec [C, om.rs L1285-1310].
  So for a model absent from /models, expect mostly `function` tools (shell/exec_command, update_plan, view_image, MCP tools as functions/namespaces).
  Still skip (don't 400 on) `custom`, `web_search`, `namespace`, `tool_search`. llama-server skips unsupported tool types with a warning (issue #30859). Namespace tools: you may flatten to functions named `ns.name`/`ns__name` [U on exact naming; Codex emits `namespace` on function_call items].
  `custom` tool call results: if you do support them, emit `custom_tool_call` output items with `input` string.

### SSE events Codex parses [C] codex-api/src/sse/responses.rs `process_responses_event` (L415-600)
Framing: standard SSE, `data:` JSON with `type` field (event: line not needed). Unparseable JSON data is skipped. No `[DONE]` needed.
Needed:
- `response.created` {response:{id}}  (needs `response` object)
- `response.output_item.added` {item}  (optional UI nicety, item must parse as ResponseItem or it's skipped)
- `response.output_text.delta` {delta}  (streams text to UI; needs `delta`)
- `response.output_item.done` {item}  **the authoritative event.** Final `message` / `reasoning` / `function_call` items come from here. Tool calls are executed from this event only.
- `response.completed` {response:{id, usage?:{input_tokens, input_tokens_details?:{cached_tokens}, output_tokens, output_tokens_details?:{reasoning_tokens}, total_tokens}, end_turn?}}
  `id` is REQUIRED (ResponseCompleted.id: String); usage optional. Stream must end with this or Codex errors "stream closed before response.completed" (then retries up to stream_max_retries).
- `response.incomplete` {response:{incomplete_details:{reason}}}: treated as error unless reason=="interrupted"; use `response.failed` / `error` deliberately.
- `response.failed` {response:{error:{code,message}}} -> API error. Codes with special handling: context_length_exceeded, insufficient_quota, rate_limit_exceeded, server_is_overloaded (retryable) etc.
- `error` {error:{...}} event -> error.
Optional (used if present): `response.reasoning_summary_text.delta` {delta, summary_index}, `response.reasoning_summary_text.done` {item_id,text,summary_index},
`response.reasoning_summary_part.added` {summary_index}, `response.reasoning_text.delta` {delta, content_index} (raw thinking shown in UI), `response.custom_tool_call_input.delta`.
Ignored (safe to emit or omit): `response.in_progress`, `response.content_part.added/done`, `response.output_text.done`,
`response.function_call_arguments.delta/done`, `response.reasoning_summary_part.done`, any other `*.delta`.
=> Minimum viable stream: created, [output_item.added], output_text.delta*, output_item.done (message and/or function_call/reasoning), completed. Emit full OpenAI sequence anyway for other Responses clients.
Function call item at done: `{type:"function_call", id:"fc_..", call_id:"call_..", name, arguments:"<json string>", status:"completed"}`.
Reasoning item: `{type:"reasoning", id:"rs_..", summary:[{type:"summary_text",text}], content:[{type:"reasoning_text",text}], encrypted_content:null}`.
Round trip: Codex replays these items verbatim (with `id`s, `status`) in next request `input`; accept `reasoning` with `summary` only, or `content` only (llama.cpp #32360 broke on this).
Server-timing: errors on HTTP non-2xx: Codex reads JSON `{"error":{message,type,code}}` for message, 429/5xx are retried (request_max_retries) [I].

## 2. Other servers' Responses support
- **Ollama** https://docs.ollama.com/api/openai-compatible (openai-compatibility): `/v1/responses` non-stateful only. Supported: streaming, function tools, reasoning summaries.
  Unsupported: `previous_response_id`, `conversation`, `truncation`. `/v1/models` has `created`, `owned_by` (default "library"). [C]
  Codex works with it since `store:false` and full history resend. Known Codex gaps (freeform/custom tools, web_search): not listed as supported; Codex falls back to function tools for unknown models [I].
- **LM Studio** https://lmstudio.ai/docs/developer/openai-compat/responses : `/v1/responses` with streaming SSE (`response.created`, `response.output_text.delta`, `response.completed` named), `reasoning.effort`, `previous_response_id` (stateful), Remote MCP tools (`type:"mcp"`, opt-in). Full field list not documented [C]; Codex gaps [U].
- **llama.cpp llama-server**: `POST /v1/responses`, implemented by converting Responses -> chat completions (tools/server/README.md L1707-1750, server-chat.cpp `server_chat_convert_responses_to_chatcmpl`). Supports `extra_params` for sampler params. Known open gaps (GitHub issues, useful as a checklist):
  - #30859 unknown input item (`additional_tools`) -> 400 "Cannot determine type of 'item'" (breaks Codex)
  - #32360 `reasoning` input item without non-empty `content` rejected (breaks thinking models turn 2)
  - #30773 truncated tool call reported completed, no `function_call_arguments.done`
  - #19173 cannot cancel stream via /v1/responses (disconnect handling)
  - #32849 assistant message `phase` unsupported; #31568/#23235 namespaced tools pending; PR #27751 Codex item-parsing fix open.
  Lessons: tolerate unknown items/tools, tolerate reasoning shapes, always emit output_item.done with complete items, emit completed with id, stop generation on disconnect.

## 3. OpenCode (anomalyco/opencode, formerly sst/opencode; latest v2.5.1 on 2026-12-09)
Docs source (en): https://github.com/anomalyco/opencode/tree/dev/services/site/src/docs/content/providers.mdx (v2 format) and `.../docs/v1/content/` (legacy). https://opencode.ai/docs/providers/ currently serves the v2 format.
Legacy (v1) format [C], docs v1 providers.mdx "Atomic Chat" example (still the commonly used and likely still accepted [U]):
```json
{ "$schema": "https://opencode.ai/config.json",
  "provider": { "bismuth": {
    "npm": "@ai-sdk/openai-compatible", "name": "Bismuth (local)",
    "options": { "baseURL": "http://127.0.0.1:PORT/v1", "apiKey": "local" },
    "models": { "my-model": { "name": "My Model", "limit": {"context": 32768, "output": 8192} } } } } }
```
v2 format [C] (docs/content/providers.mdx "Custom"):
```jsonc
{ "providers": { "bismuth": { "name": "Bismuth", "env": ["BISMUTH_API_KEY"],
    "package": "@opencode/ai/providers/openai-compatible",   // or ".../openai-compatible/responses"
    "settings": { "baseURL": "http://127.0.0.1:PORT/v1" },
    "models": { "my-model": { "name": "My Model" } } } } }
```
Model ids must match `id` from `GET /v1/models`; LM Studio/Ollama/vLLM auto-discovery exists for those hosts only (LM Studio via `/api/v1/models`) [C]. Generic openai-compatible: models declared in config [I].
v2 now has its own native client (packages/ai/src/protocols/openai-chat.ts) rather than the Vercel SDK; the Vercel `@ai-sdk/openai-compatible` (packages/openai-compatible/src/chat/openai-compatible-chat-language-model.ts) is the v1 path. Behaviour is near-identical:
- `POST {baseURL}/chat/completions`, `stream:true`. [C]
- `stream_options:{include_usage:true}` sent by OpenCode v2 by default (`model.capabilities.streamUsage ?? true`, openai-chat.ts L857). Vercel SDK sends it only if provider `includeUsage` set [C]. => Emit a final chunk with `choices:[]` and `usage:{prompt_tokens,completion_tokens,total_tokens}` when requested. Missing usage is tolerated (usage optional) [I].
- Other body fields: `messages`, `tools` (`type:function`), `tool_choice`, `parallel_tool_calls` (only when tools present), `max_tokens` or `max_completion_tokens` (chosen by baseURL heuristic; accept both), `temperature`, `top_p`, `reasoning_effort` (if configured). Replayed assistant messages may carry `reasoning_content`/`reasoning` fields and `tool_calls`; accept and ignore unknown message fields.
- Stream chunk shape: `{id, created, model, choices:[{index, delta:{role?, content?, reasoning_content? | reasoning?, tool_calls?:[{index,id?,type?:"function",function:{name?,arguments?}}]}, finish_reason}], usage?}`.
  Both `reasoning_content` and `reasoning` are read (reasoning_content preferred) [C]; v2 also accepts `reasoning_text`.
  Tool calls: first delta for an index should carry `id` + `function.name`; later deltas append `function.arguments` by `index`. Vercel SDK buffers deltas until `name` is seen; `index` null is tolerated but send it. Whole args in one delta is fine.
  Reasoning before text; reasoning block closes when `content` or `tool_calls` begin.
- finish_reason mapping [C]: `stop`->stop, `length`->length, `content_filter`, `tool_calls`/`function_call`->tool-calls, else "other". Send `tool_calls` when tools were called (not `stop`) or the agent loop won't execute tools.
- Terminate with `data: [DONE]`. Error chunk in stream: `{"error":{"message":...}}` accepted as error [C].

## 4. Goose (block/goose)
- Provider `openai` with custom host: `OPENAI_HOST` (legacy) / `OPENAI_BASE_URL` (preferred), `OPENAI_BASE_PATH` (default `v1/chat/completions`; versionless `chat/completions` when base URL lacks /v1), `OPENAI_API_KEY` (optional: empty => NoAuth), `OPENAI_TIMEOUT`, `OPENAI_CUSTOM_HEADERS`.
  Source: crates/goose/src/providers/openai_def.rs and crates/oi-kit-providers/src/openai.rs [C].
- API used: Chat Completions by default (streaming). It switches to `v1/responses` only if the base path ends in "responses" or the model name is an OpenAI Responses-only model (`is_openai_responses_model`) [C, openai.rs L492-514].
- Models list from `GET v1/models` (`OPEN_AI_DEFAULT_MODELS_PATH`) [C]. Also supports declarative custom providers (crates/goose/src/config/declarative_providers.rs; JSON in config dir, `engine: openai`) [I/U on exact fields].
- Docs page https://block.github.io/goose/docs/getting-started/providers returned 404; not verified from docs.

## 5. Edge behaviours
- **Disconnect mid-stream**: clients simply drop the HTTP connection (Codex Esc/interrupt, OpenCode abort signal, Goose cancel). Server must detect closed socket (write failure / EOF) and cancel generation + free the slot. llama.cpp #19173 shows this is a real bug class. Don't treat as error; no cancel endpoint needed (Codex over HTTP has none) [I].
- **/v1/models shape**: OpenAI: `{"object":"list","data":[{"id":"m","object":"model","created":1700000000,"owned_by":"bismuth"}]}`. Codex wants `{"models":[ModelInfo...]}` (see 1). One JSON object with both `data` and `models` keys serves everyone [I]. OpenCode/Goose use `data[].id`.
- **Error JSON**: `{"error":{"message":"...","type":"invalid_request_error","param":null,"code":"model_not_found"}}`. Vercel schema: message required string; type/param/code nullish; code string or number [C: openai-compatible-error.ts]. Use proper HTTP status (400/401/404/429/500/503). For Responses streaming, after headers sent use `event: error` / `response.failed` with `response.error{code,message}`.
- **Authorization**: Codex sends `Authorization: Bearer <env_key value>` only if `env_key` (or experimental_bearer_token/auth) configured; with built-in oss providers none [C/I]. Goose: omitted if key empty [C]. OpenCode/Vercel SDK: sends `Authorization: Bearer <apiKey>` when apiKey set; v1 SDK may send `Bearer undefined`-style absence when unset [U]. Server should not require auth (or accept any non-empty token); if you require a token, tell users to set a dummy. Also accept extra headers (`originator`, `session_id`/`x-codex-*`, `User-Agent`, `OpenAI-Beta`).

## 6. Timeouts (server loads a model for 5-60 s)
- **Codex**: `stream_idle_timeout_ms` default 300000 (5 min) = max gap between SSE events; applies once the stream is open. Idle expiry -> "idle timeout waiting for SSE" -> retry (stream_max_retries 5). `request_max_retries` default 4 for HTTP failures. Connect timeout/headers: no explicit shorter limit found in provider-info [U]. A 5-60 s load before first byte is safe at defaults. Recommend sending response headers + `response.created` immediately (and SSE comment keepalives `: keepalive`, ignored by parser) while loading. If model load > 5 min, raise `stream_idle_timeout_ms`.
- **OpenCode v2** (docs providers.mdx, Timeouts): `settings.headerTimeout` default 5 min (10 for Gemini/DeepSeek), `settings.chunkTimeout` default 15 min between chunks, `settings.timeout` whole request (no default); failures retried up to 3 times. Legacy v1 (docs v1 config.mdx): `options.timeout` (off), `headerTimeout` 300000, `chunkTimeout` 300000 [C]. 60 s load is fine either way.
- **Goose**: `OPENAI_TIMEOUT` seconds; default `DEFAULT_PROVIDER_TIMEOUT_SECS` (value not read; likely 600) [U].
- Best practice: return 200 + SSE headers immediately, emit `response.created` / empty role chunk, then keepalive comments during load; a chat-completions client treats `: comment` lines as ignorable SSE.

## Key sources
- https://github.com/openai/codex/blob/main/codex-rs/model-provider-info/src/lib.rs
- https://github.com/openai/codex/blob/main/codex-rs/codex-api/src/sse/responses.rs
- https://github.com/openai/codex/blob/main/codex-rs/codex-api/src/common.rs (ResponsesApiRequest)
- https://github.com/openai/codex/blob/main/codex-rs/core/src/client.rs (request build)
- https://github.com/openai/codex/blob/main/codex-rs/protocol/src/models.rs (ResponseItem), openai_models.rs (ModelInfo)
- https://github.com/openai/codex/blob/main/codex-rs/tools/src/tool_spec.rs
- https://github.com/openai/codex/blob/main/codex-rs/codex-api/src/endpoint/models.rs
- https://github.com/openai/codex/discussions/7782 (chat removal)
- https://docs.ollama.com/api/openai-compatibility ; https://lmstudio.ai/docs/developer/openai-compat/responses
- https://github.com/ggml-org/llama.cpp/issues/30859 , /32360 , /30773 , /19173 ; tools/server/README.md
- https://github.com/anomalyco/opencode (dev) packages/ai/src/protocols/openai-chat.ts ; services/site/src/docs/content/providers.mdx
- https://github.com/vercel/ai/tree/main/packages/openai-compatible/src (chat model, error schema, finish-reason map)
- https://github.com/block/goose crates/goose/src/providers/openai_def.rs ; crates/oi-kit-providers/src/openai.rs

## 7. Captured requests (2026-12-10, Codex 0.172, OpenCode 2.4.3)

Captured with a throwaway Python server that answered with canned SSE. Fixtures are in `Tests/BismuthCoreTests/Serve/Fixtures/`.

### Codex 0.172 (`wire_api = "responses"`, custom `[model_providers.cap]`, `model = "capture-model"`)
- Needs `</dev/null` for `codex exec`, or it waits on stdin. `--dangerously-bypass-approvals-and-sandbox` (inside a temp `CODEX_HOME`/`HOME`) runs the tool unattended.
- Endpoints hit: `POST /v1/responses` only. It never called `GET /v1/models` for a custom provider with an explicit model. It warns `Model metadata for capture-model not found` and uses fallback metadata.
- Body: `model`, `stream:true`, `input[]`, `tools[]`, `tool_choice:"auto"`, `parallel_tool_calls:true`, `reasoning:{summary:"auto"}` (no `effort`), `store:false`, `include`, `prompt_cache_key`, `client_metadata`. No `instructions` field: the system prompt is the first `developer` message.
- `input` turn 1: `developer` message (agent prompt), `developer` message (skills), `user` message (`<environment_context>`), `user` message (the prompt). All `message` items with `input_text` parts and an `id`.
- Turn 2 adds `function_call` (`status`, `id`, `name`, `arguments` string, `call_id`) and `function_call_output` (`id`, `call_id`, `output` string).
- Tools (no MCP): functions `exec_command`, `write_stdin`, `request_user_input`, `view_image`, `get_goal`, `create_goal`, `update_goal`; `namespace` `multi_agent_v1`; `web_search`. The shell tool is `exec_command` with `{"cmd":...}`.
- MCP (stdio `BismuthFakeMCP`, `[mcp_servers.fake]` with `command`/`args`): arrives as a `namespace` tool named `mcp__fake` with a `description` and inner `function` tools `add`, `echo`, `picture` (inner names without the prefix). Bismuth exposes them as `mcp__fake__add` etc.
- Canned replies: Responses SSE `response.created`, `output_item.added` and `output_item.done` for a `function_call` (`call_cap1`, `exec_command`, `{"cmd":"echo hi"}`), `response.completed` with `usage`. Turn 2: `output_item.added` (message), `output_text.delta`, `output_item.done`, `response.completed`. Codex accepted both, ran `echo hi` and finished.

### OpenCode 2.4.3
- The legacy format worked: `opencode.json` in the working directory with `provider.cap` (`npm: "@ai-sdk/openai-compatible"`, `options.baseURL`, `options.apiKey`, `models`) and top-level `model: "cap/capture-model"`. The v2 `providers` format was not needed or tried.
- OpenCode makes three chat requests per run: a title request (2 messages, no tools, `stream_options.include_usage:true`), then turn 1 and turn 2 of the agent. Fixtures are turns 1 and 2.
- Body: `model`, `messages`, `tools` (12 `function` tools: `edit, glob, grep, question, read, shell, skill, subagent, webfetch, websearch, write, execute`), `stream:true`, `stream_options:{include_usage:true}`, `max_completion_tokens` (not `max_tokens`). `tool_choice` and `parallel_tool_calls` were not sent.
- Its shell tool is `shell`. The canned reply called `bash`; OpenCode repaired it to `shell` and prepended a `<tool-repair>` note to the tool result.
- Turn 2: `assistant` message with `content:null` and `tool_calls`, then a `tool` message with `tool_call_id`.
- Canned replies: Chat Completions chunks, a `tool_calls` chunk (index 0, `call_cap1`, `bash`, whole arguments in one delta), a chunk with `finish_reason:"tool_calls"`, a usage chunk (`choices:[]`), `[DONE]`. Turn 2: a text chunk, `finish_reason:"stop"`, usage chunk, `[DONE]`.
