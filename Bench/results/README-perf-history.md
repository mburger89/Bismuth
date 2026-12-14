# perf-history.jsonl

One JSON object per line, one line per `bismuth-bench run`, appended to `Bench/results/perf-history.jsonl`
(git-ignored). Same shape as Alloy's perf history. Raw traces and logs are deleted once the line is written.

Fields: `date` (yyyy-MM-dd), `scenario` (`gguf-chat-<model short name>`), `run` (label, `--run`), `bismuth` and
`metalui` (short git SHAs), `load` (1-minute load average, or null), `unit` (`ms, tok/s, MB`), `metrics`, `note`.

Metrics: each metric is its median under its name and `[min, max]` under `<name>Range`, over the reps.
`bismuthLoadMs`, `bismuthTtftMs`, `bismuthTps`, `bismuthPromptTps`, `bismuthFootprintExclMmapMB` (the helper's peak
`ri_phys_footprint`, which excludes mmapped model weights, so it understates a model's memory cost), `bismuthResidentMB`
(peak `ri_resident_size`, includes resident mmapped weights); both sampled every 100 ms, and with `--lmstudio`: `lmstudioLoadMs`, `lmstudioTtftMs`, `lmstudioTps`.

Cold rep: every rep sends a unique prompt (a leading `Run <n>-<tag>.` line) so no prefix cache can hit. Rep 1 is
cold (shader warm-up) and is also stored alone as `bismuthTtftColdMs` / `lmstudioTtftColdMs`; the medians cover all
reps. Token counts per side: `bismuthPromptTokens`, `bismuthGeneratedTokens`, `lmstudioPromptTokens`,
`lmstudioGeneratedTokens`; the bench warns when they differ by more than 5%.

With `--lmstudio` a run writes two lines: first the Bismuth phase (note starts `phase=bismuth`, written before
LM Studio starts so a failure there loses nothing), then the complete line (`phase=complete`, all metrics). Without
`--lmstudio` there is one line. Filter on `phase=complete` when comparing. Load average is sampled before the run.

Verdict (printed, not stored): `PASS` when Bismuth's median TTFT <= LM Studio's and median tok/s >= LM Studio's.

Query: `jq -c 'select(.scenario=="gguf-chat-nemotron") | {run,bismuth,t:.metrics.bismuthTps}' perf-history.jsonl`

Equal work: the bench sets `ignoreEOS` on the engine and `"ignore_eos": true` for LM Studio so both generate the requested number of tokens; a NOTE is printed if LM Studio returns fewer. If the bench starts the LM Studio server it pins `--port 1234`; an already running server is used on whatever port `lms server status --json` reports and is never restarted or stopped.

Definitions (engine): `bismuthTtftMs` is run start to the first emitted piece. `bismuthTps` is (generated - 1) tokens over the
interval from the first to the last sampled token (G samples bound G - 1 token intervals). It does not start at the end of the
prompt decode: Metal is asynchronous, so the prompt's compute finishes inside the first sample. Runs recorded before this definition
(up to 2026-12-07) under-report `bismuthTps` by 1 to 2% with checkpointing and far more without it. `bismuthPromptTps` is unchanged:
decoded prompt tokens over the prompt-decode call phase (it excludes the asynchronous tail, so it overstates true prompt throughput).
The engine's checkpoint diagnostics (`checkpoint:` and `prefix reuse:` lines) are debug-only (`BISMUTH_ENGINE_DEBUG=1`).
