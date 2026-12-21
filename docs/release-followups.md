# Signed releases: follow-ups

What the first signed release left open (2026-12-17).

- **Updating itself was checked going from 0.1.0 to 0.2.0** (2026-12-21, with a separate data folder): the check,
  the background download, the "ready" line and the install on quit all worked, and 0.2.0 then opened normally.
  "Restart to update" (install and relaunch) was not tried.
- **Opening the release notes rebuilds the chat pane.** The notes overlay wraps the pane only while it is open (so typing
  costs the same as before), and opening it swaps the pane's tree: the chat's scroll position and focus may reset.
- **Keystroke cost with the banner showing** (an update ready) and with the notes open was not measured; with the
  updater idle it is unchanged (47 element requests, `ComposerKeystrokeCostTests`).
- **Install-now after a failed Sparkle install** leaves the app running with its helpers stopped, as in Alloy; quit and
  reopen. Not seen, only read in the code.
- **The model list is empty while macOS asks about a removable drive.** On the first launch of a newly signed build, if
  a model folder is on an external drive (for example a symlinked `~/.lmstudio/models`), the scan waits inside
  `contentsOfDirectory` until the user answers the removable-volume prompt, and the list shows no models meanwhile. A
  permission given to an earlier signing identity does not carry over. Show "scanning" or "waiting for permission"
  instead of an empty list.

# 0.2.0: follow-ups

What 0.2.0 left open (2026-12-21).

- **Open at login was not checked on 0.2.0.** Its code is unchanged since 0.1.0. Check it at the next logout: no
  window should open, and the app should start serving.
- **Pasting several files:** attachments land in the order they finish loading, not the order they were pasted. There is
  one message line, so a broken file's message hides the "Up to 8" message. Sideways scrolling of the attachment row was
  not tried by hand.
- **MLX, a picture after a video in one request:** that request sends one frame per moment, because the library puts all
  pictures before all videos. Lifted once mlx-swift-lm takes media in the order of its markers.
- **MLX models without pictures:** Gemma 4 and the Qwen3-VL mixture-of-experts models (the prompt is read in one pass
  and can use up the Mac's memory), and PaliGemma, Idefics3, Pixtral and Mistral 3 (their processors take one picture).
- **HLG video:** frames use Bismuth's own fixed tone maths, because Apple's result depends on the SDK the app is stamped
  with. Consider the correct SDK stamp for the app. HDR colours were not compared across models, and HDR video straight
  from an iPhone was not tested.
- **Reading ahead after tool replies:** with several large pictures it can take more than 1.5 s to stop when a message is
  sent; if no message follows, up to 25 s of GPU time at 16k tokens is spent for nothing. Only Qwen3.5 9B and Nemotron
  were run live.
- **Qwen3.5 4B mixes up five files in one message** (described colour cards as the grey bars).
- **The window reopens at its default size.**
- **Loop guard** compares raw arguments, so `work/a.png` and `a.png` count as two calls.
- **Shortening a chat** deletes its picture files just before the shortened chat is saved; a crash in between leaves the
  chat pointing at missing pictures (they go to the model as text lines).
- **Text between two tool calls of one reply** splits them into two messages when it is only whitespace; the context
  estimate is then a few tokens low per step.
- **Through a symbolic link outside the readable folders**, a model can tell a protected location from an outside one
  without a question.
- **The video strip** keeps an inner bottom margin of 0 that can go once the MetalUI fix for tall composers is in.
