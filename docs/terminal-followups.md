# Terminal client: follow-ups

Open items after the terminal client merged (2026-12-09).

- **Windowless start (plan Task 12).** Done 2026-12-10 after MetalUI PR 518 (974ed103): `bismuth` starts the app with `--headless` (accessory, no window); a reopen shows the window. Diagnostics print to stderr only with `BISMUTH_DIAG=1`. Parked Minor: `LauncherTests.quitConnectWaitsForAServerThatIsStillStarting` releases its lock before `server.start`, so a poll landing in that microsecond gap would fail the test (production holds the lock while binding, so it has no gap). Fix if it ever flakes: start the server first, then release.
- **First real SSH or mosh launch.** The LaunchServices start (`open -g -a … --env BISMUTH_*`) could not be tested over real ssh on this Mac, because key login to localhost is refused. The first Moshi session is the check (docs/terminal-hands-on.md).
- **Message shown twice after `/model`.** Seen once in the Task 13 live check. A message sent before any model was chosen appeared twice in the window after `/model` loaded one. The compaction review found no re-send path in the app. Reproduce it with the terminal attached.
- **Parked Minors from the fix-wave re-review:**
  - N3: a second app with another `BISMUTH_DATA_DIR` can't be started while the normal app runs (`open` reuses it). This only affects dev and test use.
  - N5: `\r` in tool output shows as `\x0D`.
  - N6: non-shell approvals print every argument, so a large file write is long on a phone.
- **Bench:** there is no test for `BenchFormat.number`'s below-0.1 branch.
- **Pre-existing failures:** `HiddenBrowserTests.neverQuietTimesOut` and `timersAndAnimationFramesRunWhileHidden` fail on master's lineage (c063553 too), independent of display sleep.
