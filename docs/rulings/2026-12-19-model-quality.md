# Rulings: model quality batch (2026-12-18 to 2026-12-19)

Decisions made while building, without stopping to ask. Each line says what was decided, why, and what it costs if it was wrong.

## Pictures

- Qwen-VL pictures get at least 1,024 tokens, as llama.cpp recommends, although Unsloth Studio leaves the lower default. Cost: a picture may use more of the context than in Studio, so older ones drop out sooner.
- The planned test of that minimum against the lower one was skipped, because the pictures were read correctly in 11 of 12 looks. Cost: up to about 25% more context per picture than needed.
- A picture that a model without vision reads as text gets no "you already read this" note. Cost: none known.
- Transparent pictures are flattened onto white, even where the system already does it. Cost: one extra draw per picture.
- The terminal client can't hide tool pictures; neither the spec nor the plan asked for it. Cost: a small addition later.
- The new wording of the `read_file` description was made together with the file tools. Cost: none known.

## Prompts and summaries

- The "context is filling up" note is removed from results that come before the newest summary. Cost: none known, since a summary resets the window.
- The text sent for a summary now includes the model's thinking, cut to 800 characters a block. Cost: longer summary requests and some noise in summaries.
- Three older picture texts are not on the list of approved model-facing texts yet. Cost: they stay unchecked a little longer.

## Phone

- A retry after a lost connection is checked by reading the code; the race could not be reproduced in a test. Cost: an older Mac app could get one request it refuses.

## Tests and process

- The 22 proposals from the check of the plan were adopted. Cost: rework of the task concerned.
- Tasks that touch different files ran side by side. Cost: merge conflicts.
- Only the last task used real models. Cost: problems with real models show up late.
- A test that fails because the code does not compile yet counts as failing first. Cost: a test could pass without checking its behaviour; reviewers read the assertions for this.
- A test fixture's expected cache version was raised with the scan version. Cost: none known.
- One live-test helper stays outside the live-test switch, so its test always runs. Cost: none known.
- One task was merged before a stall in the test suite was explained, because the stall was older. Cost: that task could have added to it.
- The full suite counted as green although a few tests failed under load: each passed when run alone, and the two hidden-browser tests passed with the display awake. Cost: a real slowdown could hide behind "load".
- No extra speed run at the fitted context, because on the test Mac that is the context the first run used. Cost: Macs with more memory are unmeasured.
- Commits name the model that wrote them, so the trailers differ. Cost: none.
