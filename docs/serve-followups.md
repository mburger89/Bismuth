# Local model server: follow-ups

Items the reviews ruled could wait past the merge, copied from the ledger in `.superpowers/sdd/2026-12-10-local-server/progress.md` (each `minor (deferred)` line, grouped by task), then the features left out on purpose. Add what the hands-on pass (`docs/serve-hands-on.md`) finds at the end.

## Left out on purpose

- **Passing thinking back to the model.** Reasoning from the client (Responses `reasoning` items, `reasoning_content` on assistant messages) is dropped. Models that want their earlier thinking in the next turn do not get it.
- **`tool_choice: "required"`.** Treated as `"auto"`, and so is a named function. Only `"none"` is honoured. A grammar that forces a call would make both exact.
- **A menu-bar icon.** While serving with the window hidden, the only sign is the Dock icon.
- **LAN access.** The server binds `127.0.0.1` only. Letting other machines in needs a key by default, TLS or a clear warning, and a Host/Origin rethink.
- **The Ollama API.** Only the OpenAI-style Chat Completions and Responses routes exist.

## Deferred minors, by task

### Task 1

- #4 no head-read deadline / no connection cap (local-only slowloris)
- #5 quadratic rescan of CRLFCRLF on 1-byte segments
- #7 half-close may drop a synchronous response
- #8 header values written raw (CR/LF), caller framing headers duplicated
- #9 parser leniency (te hasSuffix chunked, HTTP/1.0 keep-alive)
- #10 ServeError copy polish (64 KB hard-coded, 0 MB, escaped slashes)
- #11 #expect inside server handler closure
- #12 second start() leaks first listener
- stop() racing between listener store and stateUpdateHandler set can still hang start(); `started` set before NWListener creation so a failed start can't be retried on the same instance (Task 6/7 must create a fresh HTTPServer per start); stopBeforeReadyEndsStart doesn't really exercise .cancelled

### Task 2

- #4 opencode turn2 doesn't assert call name/content; #5 fixture tests don't assert skipped lists; #6 data:;base64 ext "img"; #7 empty late system message becomes empty user msg; #8 no RED run (process)

### Task 3

- whitespace-only held text emitted before a call; held text vs later thinking order; test gaps (second call index, hermes+startsInThinking, split </think>, orphan-tag boundary space); golden compare doesn't pin raw framing; unused toolNames comment

### Task 4

- chatAndAPITakeTurns can't detect overlap (comment); settle() yields timing-dependent; perf test extra; commit trailer says Sonnet

### Task 5

- opensThinking test lacks thinking-dependent template / render-failure case; resolveOrder gaps; flake noise in Kit run
- ensureLoaded ready-path adoption not exercised against a serve-loaded model (defensive path)

### Task 6

- #4 emit treats failed write as gone (guard on streamStarted); #9 fallback client name first word only; 250 ms waitUntil bounds may flake on load
- sweep by folder mtime could remove another instance's >1h-old live request folder; activePhases/activeClientGone internal test accessors

### Task 7

- regenerate not tested against host (old key 401/new works); port-change test doesn't assert old host .off; copy empty key when nil; context warning glyph inline + integer K; port field test doesn't assert shown value; AppFixture.relaunch() lacks serveSecrets/port override; opencode output 8192 guess

### Task 8

- HeadlessLaunchTests SIGTERM without wait/SIGKILL; blocking String(contentsOf:) poll; .requiresApproval reads as off; unregister failure leaves flag off while system item stays
- onQuit wired just after onTerminateRequest (negligible window); normalLaunchOpensTheWindow gated BISMUTH_LIVE_WINDOWS not run; SMAppService route unverified (user hands-on)


## From the live runs (Task 9)

- **Codex with Nemotron 4B succeeded 2 of 5.** In the misses the model replied in prose, or called a tool Codex did not offer: Codex 0.172 has no `apply_patch` tool (it is only a shell-command convention in its instructions), so a 4B model calling it as a tool is a model error. Try a larger model before blaming the server. Consider naming skipped tool types to the model, and recording tool names (never arguments) in the activity entry so this is visible without a capture.
- **Chat time to first token after a server request is much lower than after a chat** (128 ms against 1,260 ms): the two prompts share a cache prefix differently. Worth a look at what in the chat prompt breaks the shared prefix.
- **Codex warns "Model metadata for `<slug>` not found"** and falls back to defaults. Harmless; it can be silenced only by Codex.
- **`bismuth-bench serve` models the host from its parts** (HTTP server, decoder, encoder, engine client). The bench target cannot link `BismuthKit`, so the app's own turn line and model resolution are measured by `BISMUTH_PERF=1` `ServeHostPerfTests`.
- **Codex sandboxed re-run: 0 of 5** with Nemotron 4B (`--sandbox workspace-write`; Codex 0.172 has no `--full-auto`). Skipped list on every request: `tool web_search` only. One run showed the call path working: the model called a tool with escalated permissions and Codex rejected it. The model rarely emits calls for Codex's tool set at this size, so the Codex pass needs a larger model to be a useful test. Confirmed: Qwen3.6 35B A3B at 32K passed Codex 3 of 3 and OpenCode 2 of 2 on the same server, so the 4B misses are model size, not the server.

## From the final whole-branch review

- The window-closing lookup diffs `NSApp.windows` and is fragile; it goes away with MetalUI #520.
- `.starting` runs need no deadline: between handler entry and `.waiting` a run only does local synchronous work (body decode, image temp write, model lookup, the stream opening write) and nothing awaits a client or the engine, so a timer could not interrupt it (cancellation is cooperative) and each step ends by itself; the 32-request cap bounds how many.
- A trickled body is bounded only by silence: `HTTPServer.armIdle` restarts on every read, so a client sending a byte every <60 s keeps its connection open. That happens before the handler, so it makes no run, but the connection count is still uncapped (see Task 1 #4).
