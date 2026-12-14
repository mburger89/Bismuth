# No content steering (short design)

Approved by the user 2026-12-11.

## Intent

The user wants people to be able to run any model they choose, uncensored ones included, while keeping every Bismuth feature that helps. Bismuth must never censor or steer what a model says. Today it already does not: there is no Bismuth system prompt, no safety or content-policy text, no output filtering, and no model blocklist (any GGUF in the LM Studio, Ollama, Hermes or extra folders loads). This change makes sure it stays that way.

## Goals

1. A guard test that runs a real chat through the app with the fake engine, captures what Bismuth sends to the engine, and fails if any text appears that is not one of:
   - the user's system prompt and messages,
   - tool output (possibly trimmed, with Bismuth's trim marker),
   - tool descriptions and parameter schemas,
   - the named helper texts: the task card block, the web-content wrapper, the repeat-read note, the MCP lookup line, the compaction summary framing and the summariser prompt.
   New wording sent to the model then fails the test until someone adds it to the list on purpose.
2. A written rule in the repo (`CLAUDE.md`, read by agents, and a short line in `README.md`): "Bismuth never censors or steers what a model says. Text Bismuth adds to a prompt exists only to make the app work (tools, context, task tracking, prompt-injection defence), never to shape what the model may say. Any model the user picks runs as it is."

## Non-goals

- No change to features, the permission levels, the sandbox or the deny list (those limit actions, not speech).
- Nothing about the model's own chat template or training: a template's built-in default system message is the model's, not Bismuth's.

## Approaches

- **Runtime guard on captured engine requests (chosen):** checks what actually reaches the model; catches new wording on the paths the test exercises.
- Scan the source for string literals sent to the model: catches more paths but is brittle and noisy. Rejected.
- A runtime switch that removes all helper texts: the user wants the helpful features kept. Rejected.

## Left to the builder

How the allowlist is expressed (exact strings vs. prefix/frame patterns); which scenario steps exercise each helper text; where the test file lives (BismuthKitTests).
