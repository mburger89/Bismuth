# Stage 1 hands-on checklist

A walkthrough of the real app with real models. Each line says what "good" looks like. Note anything that is not good in
`docs/stage-1-followups.md` (App/UI section) with the model and steps.

Launch: `scripts/bundle-macos.sh` (only if `build/Bismuth.app` is missing or stale), then `open build/Bismuth.app`.
PhoneCAP must be mounted for the Hermes and LM Studio models.

- [ ] **Launch.** The window opens at once (before chats load), with the sidebar and an empty-state hint to pick a model.
- [ ] **Model picker.** Lists every model from LM Studio, Hermes and Ollama, with a fit badge per row. Nothing is loaded yet.
- [ ] **Nemotron 4B badge and load.** Badge reads "fits". Selecting it loads in a few seconds; the top bar shows it as loaded.
- [ ] **Each other model.** Pick Qwen2.5-Coder 7B, Inkling 2 Mini, Qwen3.8 27B and Qwen3.6 35B in turn and read the badge.
  Good: 7B and Inkling "fit"; the 27B and 35B "fit" or say "needs higher GPU limit" with a readable explanation (popover). Never a crash or a hang.
- [ ] **Chat, thinking on.** On a reasoning model (Nemotron or Qwen3.6) send "Why is the sky blue?". A thinking block streams first, then the answer.
  Good: tokens appear smoothly, no stutter while typing in the sidebar search.
- [ ] **Chat, thinking off.** Turn the Thinking toggle off, send a new message. Good: no thinking block, answer starts quickly.
- [ ] **Collapse and expand thinking.** Click the thinking header. Good: it folds to one line and unfolds with the same text; scroll position stays put.
- [ ] **Stop mid-reply.** Send a long request ("write 800 words") and press Stop after a second. Good: streaming stops within a moment, the partial reply stays, and you can send again.
- [ ] **Edit a message.** Edit an earlier user message and resend. Good: later messages are replaced by a new reply to the edited text.
- [ ] **Rerun.** Rerun the last reply. Good: a fresh reply replaces the old one, with different wording at a normal temperature.
- [ ] **Switch models mid-chat.** Pick another model in the same chat, send a follow-up. Good: it loads, the reply uses the new model's name, the earlier history is kept.
- [ ] **Search history.** Type a word from an old chat in the sidebar search. Good: matching chats stay, others hide, clearing the box restores the list.
- [ ] **Delete a chat.** Delete one from the sidebar (also try deleting while a reply streams). Good: it disappears and does not come back after relaunch.
- [ ] **Change context length.** Open settings, change the context length (for example 8192 to 4096) for the loaded model, then choose the same model
  again in the picker. Good: the model reloads (brief loading state) and the next reply works; the setting is still there after relaunch.
- [ ] **Quit mid-reply, relaunch.** Start a long reply, press Cmd+Q within a few seconds. Good: the app quits within about 3 s; after relaunch the chat
  shows your message and the partial reply.
- [ ] **Last model restored.** After relaunch the top bar shows the model you used last, and sending a message loads it without picking again.
- [ ] **Optional: unplug PhoneCAP, relaunch.** Eject the drive, relaunch. Good: PhoneCAP models stay in the list marked offline (greyed, with a reason), chats
  open, internal-drive models (if any) still work, nothing crashes. Replug and relaunch: they come back online.
