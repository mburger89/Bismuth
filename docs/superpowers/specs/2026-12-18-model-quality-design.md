# Models run as well as in Unsloth — design

Approved by the user 2026-12-18 ("Looks good"). Check model: the Unsloth Qwen3.6-35B-A3B UD-Q4_K_M file on the test
Mac (the user did not name the laptop's model).

User request 2026-12-18: the same local model "stays on track better and gives better answers" in Unsloth Studio; a
task Bismuth "struggled all day" with (review the user's images, fix the prompt so the images match the script's intent,
build a contact sheet) got further in an hour in Unsloth. The user: "let's start on the fixes and enhancements — I want
models to run really well in Bismuth like Unsloth."

## Intent

Close the gap between Bismuth and Unsloth Studio on the same model file, for chat and for agent work with tools and
pictures, without Bismuth ever steering what a model says.

## What Unsloth does that Bismuth doesn't (research 2026-12-18, Unsloth's own code and docs)

- Applies per-family recommended sampling automatically and switches it with thinking on/off (e.g. Qwen4 thinking:
  temperature 1.0, top_p 0.95, top_k 20, min_p 0; Qwen3.5/3.6 add presence_penalty 1.5). Bismuth uses one setting for
  every model (0.7 / 0.95 / 40 / 0.05) and has no presence penalty.
- Picks the largest context that fits memory (floor 8,192). Bismuth starts every model at 8,192.
- Keeps earlier reasoning in history for templates built for it (Qwen3.8, Qwen4: `preserve_thinking`). Bismuth always
  drops it.
- Lets the model see pictures. Bismuth's `read_file` gives "Binary file … Not shown." for image files, and gives Qwen-VL
  fewer image tokens than llama.cpp asks for (≥ 1024), so detail is lost.
- Repairs malformed tool calls and repeated calls (Bismuth's loop guard covers repeats; on its own branch now).

## Goals (in build order)

1. **Pictures.** Build the `read_file`-on-images part of the approved tool-images design
   (`2026-12-18-tool-images-design.md`, part 1) and give vision models the image-token minimum their projector needs
   (Qwen-VL: at least 1,024 tokens per image, as llama.cpp warns), so a picture keeps its detail. The rest of the
   tool-images design (Hide, setting, phone) follows in the same build.
2. **Per-model sampling.** A new model's sampling comes from, first to last:
   1. the model file's own recommendation, when it has one (GGUF `general.sampling.*` keys; MLX `generation_config.json`);
   2. a built-in table per model family, for thinking on and thinking off (the values Unsloth publishes and applies:
      Qwen3.x, Qwen4, Gemma 3/4, gpt-oss, DeepSeek, Llama — exact values in the plan, with their source);
   3. today's defaults.

   A presence penalty joins temperature, top-p, top-k and min-p in the model's settings and the local model server.
   Turning Thinking on or off switches between the two sets unless the user changed a value by hand (a changed value
   is kept). Settings show where the values came from (`Recommended for Qwen4 (thinking)`, `From the model file`,
   `Custom`) and a **Use recommended** button.
3. **Context that fits.** A new model starts at the largest context that fits this Mac's memory (the existing fit
   check), capped at the trained length and at 32,768, never below 8,192 (or the trained length if smaller). Existing
   models keep the context the user has.
4. **Keep thinking between tool steps.** For templates that read earlier reasoning (`reasoning_content` or a
   `preserve_thinking` switch), Bismuth passes the reply's reasoning back within the current turn's tool steps, as the
   template expects; templates that don't use it are unchanged. Compaction still drops old reasoning.
5. **The task card stops crowding the prompt.** The card moves from a trailing user message to the end of the system
   message, so the user's last message is the last user turn the template sees; the "call task_update with your plan"
   nudge after two tool calls is removed. The card's content is unchanged.
6. **Check it.** A side-by-side run of one agent task with pictures (the shape of the user's task, on test images) in
   Bismuth before and after, and in Unsloth Studio, on the same model file. Coordinated with other sessions before it
   uses the GPU. Results go in the perf history.

## Non-goals

- No tool-call "healing" that rewrites what the model wrote, beyond the loop guard and today's one retry.
- No change to compaction's design in this batch.
- No native tool formats for non-Hermes templates in this batch (Gemma, gpt-oss, Llama keep Bismuth's generic format);
  a follow-up.
- Values the user changed by hand are never overwritten; only the **Use recommended** button resets them.

## Constraints

- No-steering rule: sampling values, context and reasoning passed back are not prompt text. Moving the task card
  changes where existing app text sits, not what it says; removing the nudge removes app text. `NoContentSteeringTests`
  stays green and its allowlist shrinks by the nudge.
- Speed: a larger default context must not slow typing or streaming; prefill cost is reported in the check.
- Memory: the fit check decides; the 32,768 cap keeps load time and memory sane on a 32 GB Mac.
- Wire: the phone and terminal show sampling only where they already do; new fields are optional.

## Approaches

- **Sampling source.** (a) A built-in table only — exact, needs an app update per family. (b) The model file only —
  most files carry nothing. (c) **File first, then the table, then today's defaults** — chosen: correct for files that
  say, good for the families that don't.
- **Context.** (a) Keep 8,192 — compacts early. (b) Everything that fits, like Unsloth — can mean 128K+ windows, slow
  loads and prefill. (c) **What fits, capped at 32,768** — chosen.
- **Thinking history.** (a) Always keep — wastes context for templates that drop it anyway. (b) **Follow the template**
  — chosen.

## Rulings after the builder check (2026-12-18)

1. **Precedence follows Unsloth.** For a family in the built-in table, the table's set for the current thinking mode
   wins, whole (Unsloth Studio ignores the file's keys too). For any other model, the file's `general.sampling.*` /
   `generation_config.json` keys win key by key over today's defaults. "From the model file" shows only then.
2. **Every model moves to the recommended values unless the user changed them.** Each sampling field and the context
   length remember whether the user set them in Settings ("custom"); a Thinking switch is not a custom change. Fields
   not marked custom follow the recommended set (sampling) or the fit rule (context) on every load. No migration.
3. **Card placement keeps the prompt cache.** The task card is appended to the newest tool result of the current turn
   (the renderer's existing `.appendedToLast` path), or to the user's message before any tool step — not the system
   message, whose change on every step would force a full re-prefill. The user's message stays the last user turn.
4. **Reasoning follows the template.** Bismuth always passes `reasoning_content` for the current turn's steps; a
   template that reads it keeps what it wants. Where a template has a `preserve_thinking` switch, Bismuth turns it on
   for the families Unsloth turns it on for (Qwen3.8, Qwen4) and leaves it off otherwise.
5. **Where Unsloth's code and docs disagree, the code wins** (what Studio actually applies): Qwen3.5/3.6 thinking is
   0.6 / 0.95 / 20 / 0 with presence 1.5.
6. **Pictures cost what they cost.** Each picture is counted at its real token cost (from the projector), not a flat
   share, and pictures stay pictures, newest first, while they fit within half the context; older ones fall back to
   their recognised text as today.

## Calls made in this design (the user can overrule)

- The 32,768 cap on the default context.
- A hand-changed value survives a Thinking switch.
- Existing models move to the recommended values unless the user changed a value by hand (ruling 2).
- Unsloth's values are used as published facts with their source; Bismuth does not copy Unsloth's code.

## Left to the builder

How family is recognised (architecture and template, as for effort levels), the settings layout, where the image-token
minimum is set per projector type, how the template's use of reasoning is detected, and test shapes.
