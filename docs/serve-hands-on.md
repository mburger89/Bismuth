# Local model server hands-on checklist

Bismuth can serve its models to other apps on your Mac, such as Codex and OpenCode, over an OpenAI-style web address. It is
off until you turn it on. Each step says what to do and what "good" looks like. The setting lives in Settings, in the tab
called "Serve".

Never let a test or a script do the two config steps below for you. You copy the snippets by hand into your own files.

## 1. Turn it on

1. Open Settings, then the "Serve" tab.
2. Switch on "Serve models to other apps".
   - Good: the status reads "Serving · idle" and the address under "Apps on this Mac can use Bismuth's models at" is `http://127.0.0.1:11535/v1`.
3. In a terminal, run `curl http://127.0.0.1:11535/v1`.
   - Good: `{"ok":true,"name":"Bismuth"}`.
4. Run `curl http://127.0.0.1:11535/v1/models`.
   - Good: a list of the models that fit your memory, by short name.
5. If the port is taken, the status reads "Can't serve: port 11535 is in use. Choose another port." Change "Port" (1024 to 65535) and the status turns to "Serving · idle".
6. Your model's context: if the model is set to less than 32K, a warning says "<model> is set to <N>K context. Coding agents need 32K or more." with a "Model settings…" button. Press it and raise "Context length" to 32768.

## 2. Codex

The Codex snippet starts with `model = ...` and `model_provider = "bismuth"`. Put in `~/.codex/config.toml`, those two lines change your default Codex model for every Codex run. To avoid that, use a profile: Codex 0.172 reads `$CODEX_HOME/<name>.config.toml` as a layer on top of your normal config.

1. In the Serve tab, press "Copy" on the Codex line ("config.toml snippet").
2. Save the text as `~/.codex/bismuth.config.toml` (a profile; your normal Codex is untouched). If you would rather make Bismuth your default, put it in `~/.codex/config.toml` instead and skip `--profile` below. Check with `codex --help` that your Codex has `--profile`.
3. In an empty folder, run `codex --profile bismuth exec --sandbox workspace-write --skip-git-repo-check "create a file named hello.txt containing hi, then print it"`. Codex 0.172 has no `--full-auto`; `--sandbox workspace-write` is its sandboxed equivalent, and an older Codex takes `--full-auto` in its place. Do not use the "dangerously bypass" flag.
   - Good: Codex makes `hello.txt` with `hi` in it and prints it. In Bismuth the status flips to "Serving · Codex is generating" while it works, and back to "Serving · idle" after. The activity list in the Serve tab shows two or more requests, each ending "done".
   - With "Require a key" on, set `BISMUTH_API_KEY` to the key shown in the tab first.
   - A small model may answer in words instead of calling a tool. Try again, or pick a larger model.

## 3. OpenCode

1. Press "Copy" on the OpenCode line ("opencode.json snippet").
2. Save it as `opencode.json` in the folder you run OpenCode from (or merge it into your own OpenCode config).
3. Run `opencode run "create a file named hello.txt containing hi, then print it"` there.
   - Good: the same file and the same activity entries, with the client shown as OpenCode.
   - With "Require a key" on, set `BISMUTH_API_KEY` to the key shown in the tab first; the snippet reads it from there.

## 4. A web page cannot reach it

1. Run `curl -i -H "Origin: https://example.com" http://127.0.0.1:11535/v1/models`.
   - Good: `403`, with a JSON error body, and no `Access-Control-Allow-Origin` header.
2. Run `curl -i -H "Host: example.com" http://127.0.0.1:11535/v1`.
   - Good: `403`.
3. Run `curl -i -X OPTIONS http://127.0.0.1:11535/v1/models`.
   - Good: `403`.

## 5. The key

1. Switch on "Require a key". A key starting `bismuth-` appears, with "Copy" and "Regenerate".
2. Run `curl -i http://127.0.0.1:11535/v1/models`.
   - Good: `401`.
3. Run it again with `-H "Authorization: Bearer <the key>"`.
   - Good: `200`.
4. Press "Regenerate". Good: the old key now gets `401` and the new one `200`.

## 6. Window and background

With serving on, closing the window is a real close (no hidden window):

1. Close the Bismuth window.
   - Good: the Dock icon stays, the window is gone for real (no hidden window in Mission Control or Cmd-Tab's window list), and `curl http://127.0.0.1:11535/v1` still answers.
2. Click the Dock icon.
   - Good: a new window opens with your chats as you left them, and it draws normally (look for a window that is blank or stale).
3. Close the window again, then press ⌘Q or choose Quit from the Dock menu.
   - Good: the app exits, and `pgrep bismuth-engine` prints nothing.
4. Close the window with serving on, then stop serving without a window (`bismuth-cli` or the control socket, whatever turns serving off).
   - Good: a window opens by itself, not an app with nothing to see.
5. With the window closed and serving on, press ⌘Q (the menu bar is the app's).
   - Good: the app ends and no `bismuth-engine` is left.
6. Switch serving off in the tab and close the window.
   - Good: the app quits, as it always did, and `pgrep bismuth-engine` prints nothing.
7. Start Bismuth with `--headless` and serving on, then stop serving.
   - Good: still no window and no Dock icon. A Dock click or `open -a` then opens one.
8. Start Bismuth normally.
   - Good: the window opens.

## 7. Open at login

**Release gate.** The `SMAppService.mainApp` route and the login-launch detection are unverified until you run this section on a real login. Do not ship before it passes.

1. Switch on "Open at login".
   - Good: either it stays on, or a line says "Waiting for approval in System Settings › Login Items". In that case open System Settings, Login Items, and allow Bismuth.
2. Log out and in again (or restart).
   - Good: Bismuth is in the Dock, no window opens, and `curl http://127.0.0.1:11535/v1` answers.
   - With serving off and Bismuth added to Login Items by hand, a login start does open the window.
   - If a window opens at login, tell us: the fallback is a launch agent, which is not built yet.
3. Switch "Open at login" off.
   - Good: Bismuth leaves System Settings › Login Items.

## 8. Turn taking

1. Start a long reply in a Bismuth chat and, while it runs, start a Codex or OpenCode request.
   - Good: the chat's composer reads "Waiting for Codex…" (or OpenCode) only for the chat that waits; whoever came first finishes first.
2. While an agent generates, press "Stop" on the window's status line ("Serving · <client> is generating").
   - Good: the agent sees its request end and the status returns to "Serving · idle".
3. Ask an agent for a model you did not pick.
   - Good: Bismuth loads it, the window shows "Loaded for <client>", and your own pick and last model are unchanged.
4. While an agent generates, pick another model in the window's model picker.
   - Good: the picker shows your choice at once, the agent's reply finishes untouched, and only then does your model load. The top bar reads "Waiting for Codex…" (or OpenCode) next to the model name until the agent finishes and the load starts.
5. With the window closed while Codex runs a task, open Activity Monitor and look at Bismuth's CPU.
   - Good: it stays low between tokens.

## Measured numbers

Engine-side bench numbers from `bismuth-bench serve` (release build, fake engine, no model; an in-process host built from the same parts, not the app itself). Appended to `Bench/results/perf-history.jsonl`. The in-app figures come from the `BISMUTH_PERF=1` test and are listed separately.

| What | Result |
|---|---|
| Bench: request to the engine's `generate` (decode and set-up included), 200 requests | median 0.126 ms, p95 0.172 ms |
| Bench: encode cost per streamed delta (parser plus encoder) | 0.90 µs median |
| Bench: cancel to engine idle, 20 hang-ups (engine side only) | median 3.2 ms, max 7.2 ms (engine side only; the in-app figure below includes noticing the closed socket) |
| In-app (not the bench): request to `generate` and disconnect to idle (`BISMUTH_PERF=1` test, Task 6) | 0.069 ms and 44 ms |

Live runs on 2026-12-11 with Nemotron 4B (Q4_K_M, context 32,768), through the real engine, in temporary config folders:

| What | Result |
|---|---|
| `codex exec --sandbox workspace-write` (0.172) creates `hello.txt` with `hi` and prints it, 5 tries | 0 of 5 (an earlier run with the sandbox off, flag `--dangerously-bypass-approvals-and-sandbox`, gave 2 of 5). Every request ended "done" and listed only `tool web_search` as skipped. In four runs the model wrote the command as text (a fenced bash or JSON block) and made no tool call. In the fifth it did call a tool, but asked to run outside the sandbox, which Codex refused in exec mode ("approval policy is Never"); the next turn was text again. Codex 0.172 has no `apply_patch` tool (only a shell-command convention in its instructions), so the earlier `apply_patch` calls were model errors. |
| Qwen3.6 35B A3B (Q4_K_M, context 32,768, fit badge "fits"): `codex exec --sandbox workspace-write`, 3 tries | 3 of 3, 13.6 to 15.2 s each, 2 requests each (first about 9,660 prompt tokens, 11.5 to 12.1 s; second 1.2 to 2.5 s). Skipped on every request: `tool web_search` only |
| Qwen3.6 35B A3B: `opencode run`, 2 tries | 2 of 2, 80.5 s (the model thought for 2,862 tokens in the first request) and 24.4 s; 4 requests each |
| `opencode run` (2.4.3), same task, 5 tries | 5 of 5, about 15 s each, 4 requests each |
| First request, Codex | about 9,400 to 10,000 prompt tokens, 13 to 19 s to the full reply. Later turns 1.2 to 5.7 s (prompt cache) |
| First request, OpenCode | about 7,130 prompt tokens, about 11 s. Later turns 1.3 to 2.4 s |
| Time to first token, same message: server request against a Bismuth chat, 5 pairs | server 269 ms (268 to 289); chat 128 ms when it ran right after a server request, 1,260 ms when it ran after another chat. The engine's prompt cache decides this, so read it as "same order of magnitude", not a verdict |
| In-app send to engine `generate` with serving off, master against this branch (Task 4, fake engine, median of 50) | master about 10.0 ms, branch about 9.6 ms: no slower. This is the figure that sees the app change |
| Chat time to first token with serving off, master against this branch (engine bench only, `--followup`, two interleaved rounds) | first message 96.8 and 97.0 ms (master) against 95.9 and 98.7 ms (branch); second message 75.7 and 75.6 ms against 76.0 and 75.4 ms. No difference. The bench drives the engine, not the app window |

A 4B model is weak at Codex's tool set. Codex works with the larger Qwen3.6 35B A3B (3 of 3 above), so use a model of that class for Codex; see `docs/serve-followups.md`.
