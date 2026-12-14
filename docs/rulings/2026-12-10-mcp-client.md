# Rulings: MCP client stage (2026-12-10)

Every decision the controller made on the user's behalf while building stage 3, copied verbatim from the SDD ledger in the order made. Each says what it costs if wrong.

- Ruling R-P1: Task 7 may modify Sources/BismuthFakeMCP/main.swift to add `--env-echo NAME` and a `--read-test <path>` probe — the plan's test steps require them — costs nothing if wrong.
- Ruling R-P2: Task 13's `mcp.launch` is measured as a BISMUTH_PERF=1-gated BismuthKitTests perf test that appends to Bench/results/perf-history.jsonl; `mcp.findTools500` and `mcp.catalogueTokens` stay in bismuth-bench — bench target can't link BismuthKit — if wrong, the bench gains a Kit dependency later.
- Ruling R1: Task 3 fixes (a), (b), (c) since the client depends on them (big results, cancel) — avoids a fix round now; (d) arrays: MCP 2025-06-18+ dropped batching, client never sends batches, keep skipping; (e) parked — cost if wrong: small rework in Task 3.
- Ruling R5: MCPTransport gets a flat custom Codable ({"type":"stdio",...}) in the same fix round, though the reviewer rated it Minor — user-edited file format that Tasks 6/8/12 build on; changing later breaks files — cost if wrong: a little extra work now.
- Task 7: implementer DONE_WITH_CONCERNS (2393e3a). Concern 2 = spec conflict (server profile ignored global scopes' folders; spec says global scopes plus extras) → sent back pre-review. Ruling R7: configured workingDirectory auto-added to readable (not writable) — user configured it; cost if wrong: slightly broader read for that server. Note: ImageIntakeTests.ingestRunsOffMainActor timing flake seen once in full suite.
- Ruling R7 amended: workingDirectory added to readable only when it's not /, /Users, home or an ancestor of home — security bound; cost if wrong: a server wanting to read its cwd=home gets a denial (user grants home via scopes).
- Ruling R7b: plan() rejects invalid server names (defence in depth) — cost: none.
- Ruling R7c: ProcessSweep marker set after merging server env — sweep identity can't be spoofed — cost: none.
- Ruling R7d (spec contradiction, reviewer ⚠️): spec line "add a chat's Work folder as an extra writable folder" can't work (data dir is deny-listed; only the server's state folder is carved out). Global constraint "never a chat's Work folder" wins; fix the spec sentence and Settings copy in Task 13 docs — cost if wrong: a server can't write chat files (user picks another folder).
- Ruling R8a: call() refuses handles whose tool/server is now disabled (MCPServerStopped) — a switched-off tool must never run — cost: none.
- Ruling R8b: refresh doesn't write cache after a deliberate stop/removal — keeps removeServer cleanup true — cost: none.
- Ruling R8c: responsiveness test single attempt, worst gap ≤16 ms at ~2 MB schemas; may run serialized/alone, no best-of-N.
- Ruling R9: server `never` beats every tool rule; otherwise tool rule beats server rule (plan) — blocking a server must block all its tools — cost: none.
- Ruling R9b: MCP image bytes validated via CGImageSource, raster formats only, real extension — untrusted bytes to engine — cost: SVG images dropped.
- Ruling R9c: ask reason "this reply read outside content." when taint came from MCP — copy accuracy — cost: none.
- Ruling R9d: remove test stdout print; empty tool name → <server>_tool.
- Ruling R10: direct mode doesn't start never-listed servers at reply start — servers are listed on add/enable/import/restart (Task 12 must call refresh on those) — cost if wrong: a freshly-added server's tools appear only after its first listing.
- Ruling R10b: grammar tool-name rule emitted as a prefix trie (same language); real per-token measurement moves to Task 13's GPU block — cost if wrong: trie still slow at 500 names → cap later.
- Ruling R10c: catalogue counts from permission-filtered specs; never-listed servers show no count — 4B model shouldn't read "(0 tools)" — cost: none.
- Ruling R12a: remove clears the server's permission rules; rename moves rule keys + state folder — cost: none.
- Ruling R12b: secrets never read back into plain fields; untouched secret keeps value — cost: none.
- Ruling R12c (Task 4 ATS concern): no ATS exception added; editor warns on plain http:// to non-local hosts — cost if wrong: users with http LAN hostnames (non-.local) see failures; add NSAllowsLocalNetworking later.
- Ruling R12d: editor save rolls back newly written secrets on a later failure — no orphan Keychain items — cost: none.
- Ruling R12e: stop the server before rename/remove filesystem work — no orphan folder/stale cache — cost: none.
- Ruling R12f: MCP edits before mcp.json load can't wipe stored servers (data loss) — cost: none.
- Ruling R12g: unsandboxed confirmation test requires the alert.
- Ruling R14: added Task 14 (brief written by controller): global `Scopes.sandbox` switch (default on) disables sandbox-exec for shell AND all local MCP servers; confirmation alert to turn off; red "Sandbox off" badge next to the Full access indicator + terminal; with sandbox off the network switch governs only web tools and HTTP servers (unsandboxed-stop rule only while sandbox on); permissions/approvals/taint unchanged — user's explicit request; meets the spec's "nothing unsandboxed silently" via confirmation + badge — cost if wrong: user wanted MCP-only (easy to narrow).
- Ruling RF1: fix wave covers I1–I6, real-data-dir tests, minors 1–7 (held specs per step, HTTP tools hidden when network off, web_ prefix reserved, quit budget 1.5 s, coalesced list_changed, start spin, remove confirmation), test health a–c, flaky comparison vs master — cheap and the merge makes the file format a contract — cost: larger fix wave.
- Ruling RF2: accept MCP 2024-11-05 over stdio only (older SDKs; tools-only stdio unaffected); HTTP keeps three versions — cost if wrong: an odd stdio server misbehaves (user sees errors).
- Ruling RF3 (breaker adjudication, load-bearing): remove the automatic 404 retry; lost session → drop run, call fails once, next call reconnects — double-running a non-idempotent tool is worse than one failed call — cost if wrong: one failed call after a server restart (model/user retries). Tiny fix dispatched to the fix-wave agent with a scoped check.
