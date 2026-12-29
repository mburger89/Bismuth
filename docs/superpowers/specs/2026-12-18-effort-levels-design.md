# Effort levels — design

> **Changed 2026-12-22:** the Thinking toggle moved from the message box to the model's settings. Decide where the Effort menu
> goes before starting this work.

Approved by the user 2026-12-18: "real effort levels", levels read from the model's template with a built-in list as
backup, an effort menu in place of the Thinking toggle for models that have levels, saved per model, shown at the end of
the status line.

## Intent

The status line (merged 2026-12-18) shows model · context · speed. The user wants the effort too, as Claude Code shows
it. Bismuth only has a Thinking on/off switch, so "effort" means adding real levels for models that offer them (Qwen4:
low, high, xhigh; Inkling 2: minimal … max; gpt-oss-style: low, medium, high), and showing the current one.

## Goals

- Each model's own levels, found without an app update where possible.
- One control: for a model with levels, an Effort menu (Off + its levels) replaces the Thinking toggle; a model with only
  on/off keeps the toggle.
- The status line ends with the effort: `· high effort`, `· no thinking` (Off), or for an on/off model `· thinking` /
  `· no thinking`. Clicking it opens the same menu (on/off models: a menu with Thinking on / off).
- The same on the phone (menu where the Thinking toggle is today; line shows it) and in `bismuth-cli` (`/effort`).
- Saved per model, like Thinking today (`ModelSettings`).

## Non-goals

- Passing an API client's `reasoning_effort` through the local model server as a level (it still maps to on/off).
- Effort for models whose template takes no effort variable (they stay on/off).
- Any text Bismuth writes itself into the prompt: the level is a template variable; whatever the model's template does
  with it is the model's own text (no-steering rule, `NoContentSteeringTests`).

## Approaches (user picked 3)

1. Read levels from the template: works for new models, could misread an odd template.
2. A built-in list per family: exact, needs an app update per new model.
3. **Template first, built-in list as backup for known families** — chosen.

## Design

- **Finding levels.** From the model's chat template (GGUF `tokenizer.chat_template`, MLX folder template): the template
  must use `reasoning_effort`; the levels are the known effort words it names, in order of strength, from the vocabulary
  `minimal, low, medium, high, xhigh, max`. The words for "no effort" (`off`, `none`) are not levels — they are what Off
  sends (the Qwen4 branch already picks the template's own word). Known families override the scan when recognised:
  Qwen4 → low, high, xhigh (default high); Inkling 2 → minimal, low, medium, high, xhigh, max (default high);
  gpt-oss → low, medium, high (default medium). Fewer than two levels found → treat as on/off.
- **Default level.** A new model's effort is unset: Bismuth leaves `reasoning_effort` undefined and the template uses its
  own default (unchanged from today). The line and menu show the family's default word when known ("high effort"),
  otherwise "default effort".
- **Saved.** `ModelSettings` gains an optional effort level; Off is `thinking = false` (no new state for Off). A saved
  level the model no longer lists is ignored (treated as unset).
- **Sent.** Thinking on + a level → `reasoning_effort = <level>`; on + unset → undefined (today); off → the template's
  own off word (Qwen4 branch).
- **Wire (phone / terminal).** Chat flags gain optional `effortLevels` and `effort`; a new command sets the effort. A
  phone only offers the menu when the Mac sends levels, so an older Mac never gets the new command. Wire version stays.
- **Copy.** `high effort`, `default effort`, `no thinking`, `thinking`; menu title `Effort`; menu items `Off` and the
  level names capitalised (`Low`, `High`, `Extra high` for `xhigh`, `Max`, `Minimal`, `Medium`).

## Left to the builder

Where the level list is computed and cached (catalog vs. load), the exact menu control in MetalUI (report any gap to
the MetalUI session rather than working around it), how gpt-oss is recognised, and test shapes.

## Order

Builds after the Qwen4 branch merges (it changes how Thinking off picks its word in `PromptRenderer`).
