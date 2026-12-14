# Compaction and task card: follow-ups

Items the final review (`.superpowers/sdd/2026-12-09-compaction-and-task-card/final-review.md`) ruled can wait past the merge. The
fixed ones (I1, I2, I3, M1, M3, M8, M9, M10) are not listed. Add what the hands-on pass finds
(`docs/compaction-hands-on.md`) at the end, with the model, the context length and the steps.

## Performance (main actor)

- M5. `wireMessages` costs 3.34 ms at 1,000 blocks, once per step (`Sources/BismuthKit/App/ChatSession.swift`, `ChatLog.swift:327`). Build the messages in a detached task from a copy of `log.blocks` plus the resolved image paths; keep only `recordImageDelivery` on main. Bench before and after, in the stage that targets long chats.
- M4. `refreshCardFacts` rescans every block about four times per tool call (`ChatSession.swift:211-217`, `TaskFacts.swift:67`, `:82-85`). Measure it in `AppCostBench`, use `utf8.count`, or append facts per settled block.
- M6. Early-reply frame hitch (two frames of 20.8 and 25.5 ms, 4.7 s and 6.3 s into the first reply). Pre-existing, seen on master's lineage. Attach Time Profiler (never `--launch`) around the first reply with `FrameMarker.replyStart`; suspects are first Markdown layout and glyph-atlas growth.
- M7. Digit-heavy text is undercounted by the estimate (`PromptEstimate.messageTokens`). The `contextFull` retry covers it at the cost of one prefill. Count digit runs at 2 characters a token.

## Compaction behaviour

- M11. A between-runs `/compact` plans without the tools (`ChatSession+Compaction.swift:86-87`, `:103-104`), so the next run can start into a second compaction. Pass the tools the chat would offer.
- M12. `TaskCardState.history` grows without bound, one snapshot per `task_update`, and is written on every save (about 300 KB over 200 steps). Store only changed snapshots, or drop those older than the newest compaction's anchor.
- M13. A request that alone exceeds the context runs a full summary, then hits the loop guard, and its compaction block stays (`ChatSession+Compaction.swift:158-185`; Task 11 Minor 9). Pre-check request plus newest step against the context.

## Routed elsewhere

- M2. "The message re-runs after a model is chosen and shows twice" is not reachable on this branch (`startReply` callers: `send`, `rerunLast`, `edit`, the autopilot). Re-check on the terminal branch after the merge (CLI double-attach, Task 4 ledger).

## Tests

- M14. `CompactionTurnTests` `Rig` leaks its temp folder and fake engine when `#require` fails (Task 11 Minor 10). The 8K test's upper bound of 13 compactions is too loose. Missing tests: Stop during the detached plan; a summary failing through an engine error (the `catch` branch); a planner at a tiny context; a whitespace-only reply right after the request.

## Repeat-read note (task-16-r45-review.md)

- r45 2. The stamp is taken after the read, so only an outside writer can hit the window.
- r45 3. The note names the whole-file read, not the newest range read. Align the comment.
- r45 4. Same basenames can't be told apart, and `keep = 0` loses the full line. Matters in code repos.
- r45 5. An empty live wrapper. Unreachable at 1.5K context or more.
- r45 6. "Done so far" spans requests. Right for "continue" after I1; wrong only across finished tasks.
- r45 7. The planner's projection is very conservative. Tuning.
- r45 8. Integer parsing is duplicated.
- r45 9. Remaining test gaps (the failed read and the summary-so-far rule are done in 613a260).

## Per-task Minors

- Task 1: in-flight to stopped mapping, `.blocked` doc note, string-only targets, three more.
- Task 2: weak prefix tests, `appendedToLast` stablePrefix untested, render-diff cost (7.8 ms a step in debug at 4K, on the engine).
- Task 3: bench bookkeeping (643 vs 600), a single load sample, no millisecond assertion.
- Task 4: `N other`, decision staging is O(d squared), test gaps.
- Task 5: plan item errors are unnamed, an item over 20 fails the call, `plan: []` wipes silently, case-sensitive dedupe.
- Task 6: eight test-comment and coverage minors.
- Task 7: chunking renders all covered blocks, a magic 200, fingerprint default 0, `toolsChars` is 0 on failure.
- Task 8: tie order, the lowercased-snippet fallback, a negative test.
- Task 9: a lost unique-call-id assertion, an extra header, a prefix-only no-notice check.
- Task 10: redundant scans, facts on main on a cache miss, a rerun wipes a user edit, a dangling streaming-edit anchor, undo equality includes history.
- Task 11: Minors 3 and 5 to 8 and 11 (1, 2 and 4 are done; 9 is M13; 10 is M14).
- Task 12: `toolRevision` on reclassify, accessibility labels.
- Task 13: cache eviction, a stale-cache test, the divider does not reuse `NoticeRow`.
- Task 14: "Stopped the reply to switch…" is decided before `choose`; no real-session `/new` and `/model` test.
- Task 15: dead bench code, checkpoint test names, planner edge cases, no RED.
