# Signed releases: follow-ups

What the first signed release left open (2026-12-17).

- **Updating itself is unverified until 0.1.1.** 0.1.0 is the first build with Sparkle; the first real check, download,
  install and relaunch happens when 0.1.1 is in the feed. Check it then, before announcing 0.1.1.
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
