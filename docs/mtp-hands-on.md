# MTP hands-on checklist

MTP has one switch, "Faster replies (MTP)" in the model's settings, on by default. Replies just arrive faster, which the
status line's tokens per second shows. To compare, turn the switch off, or start Bismuth from a terminal with
`BISMUTH_ENGINE_MTP=0`, which turns it off for every model. Each line says what to do and what "good" looks like. Note
anything that is not good in `docs/mtp-followups.md`.

Use a model with a built-in MTP layer (Qwen3.6 or Qwen3.8), with room in memory for it, unless a line says otherwise.
At contexts above 8k, or with a picture part loaded, a 35B may not have room for MTP on a 32 GB Mac. That is by design:
MTP gives way, the context does not.

- [ ] **A tool call.** Ask for something that needs a tool, such as reading a file in the chat's work folder. Good: the
  call is well formed, the tool runs, and the reply goes on from its result.
- [ ] **Stop.** Ask for a long piece of code and press Stop halfway. Good: the reply ends at once, the partial text stays,
  and nothing more appears.
- [ ] **A second turn.** Then ask a follow-up about it. Good: the reply starts about as quickly as without MTP, makes
  sense, and is as fast as the first.
- [ ] **A new context length.** With a chat under way, change the context length of the loaded MTP model, let it reload,
  and send again. Good: the model loads, the reply makes sense, and it is still faster than without MTP if the new
  length leaves room for it.
- [ ] **Off and on again.** In a loaded MTP model's settings, turn "Faster replies (MTP)" off, choose the model again
  and ask for code. Then turn it on, choose the model again and ask once more. Good: the model reloads each time, replies
  are slower with it off and fast again with it on.
- [ ] **A picture.** Attach a picture with a question, then ask a follow-up without one. Good: both answers describe the
  picture correctly, and the speed stays up.
- [ ] **A separate MTP file.** Load Qwen4 with its `mtp-*.gguf` in the same folder and ask for code. Good: the MTP file is
  not listed as a model of its own, and the reply is clearly faster than with `BISMUTH_ENGINE_MTP=0`.
- [ ] **A model without MTP.** Chat with a model that has none, such as an MLX model. Good: it loads and replies as
  before, with no new message or error.

## Results

2026-12-22, release build of the app with its own data folder, driven through `bismuth` in a terminal, on a Qwen3.5 9B (Q8_0)
with a built-in MTP layer and its picture part.

- **Speed:** the same request for code ran at 24 tokens per second, and at 16 with `BISMUTH_ENGINE_MTP=0` (one run each).
- **A tool call:** good. The call was well formed, ran after approval, and the answer used its result.
- **Stop:** good. The reply ended and the text so far stayed.
- **A second turn:** good, after a finished reply and after a stopped one.
- **A picture:** good, with a follow-up question without one.
- **A model without MTP:** good. Switching to an MLX model and back in the same chat worked.
- **A new context length:** partly checked. A chat reopened after a restart with a changed length went on correctly. Changing
  it in the window while the model is loaded is still open.
- **A separate MTP file:** not checked in the app. The live test on Qwen4 passed the same day.
