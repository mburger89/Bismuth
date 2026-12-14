# iPhone companion follow-ups

Parked items from the build of the iPhone companion (the `feat/phone` branch in this repository and the BismuthMobile app).
Nothing here blocks use. One line each.

## Known limits

- SleepGuard approval cap: SleepGuard lets the Mac sleep once a run has only been waiting for approval for its cap, so an approval left unanswered long enough finds the Mac asleep; raising or removing the cap while a phone is paired is not done.
- Quitting Bismuth stops every running reply with no confirmation (there is none for the window's reply today either); a "Quit and stop N replies?" question is not added.
- A Mac cannot reach its own Tailscale address (its packets to it go into the tunnel and are dropped), so the end-to-end test binds the same real listener to loopback when run on one Mac (`BISMUTH_E2E_LOOPBACK=1`); the Tailscale path itself is covered only by the hands-on list.
- Frame time in the Mac window with a phone streaming needs the real UI and is on the hands-on list, not measured by a test.
- The app does not report the engine's token count, so the end-to-end tokens-per-second is estimated at 4 characters per token (the comparison with and without a phone is unaffected).
- The end-to-end token-to-phone lag (median 0.01 ms over loopback) is below the 2 ms sampling resolution of both sides: it shows the lag is small, not a measured delay.

## Mac side (from task reviews)

### Pairing and settings
- Phone pairing: the chmod of `phones.json` happens after the atomic write, leaving a short window.
- Phone pairing: a failed `updatePush` save is only logged.
- Phone pairing: tests do not cover redeeming an expired code twice, random-code injection, or the rollback when an add fails.
- Phone tab: the pairing button shows while the listener is not listening.
- Phone tab: stale comments and a few coverage gaps; test app models carry a keychain note.

### Control server and sessions
- `foregroundPhones` can name a deleted chat until the next publish.
- `ownChat` has side effects that its name does not say.
- The `attachListener` lifecycle has no guard.
- Flags and the task card going to non-window followers are untested.
- The delete-during-hold test depends on timing.
- Lines queued after an unpair are dropped by a guard checked by reading only (no deterministic test).
- `projectorArrived` waits for no running chat, which may delay a projector reload while phones run.
- The turn line's `waitingFor` is nil when another chat holds the turn, so there is no "Waiting for..." line.

### Photos
- A slash command sent with images drops the images silently.
- The upload tests lean on a 10 s client timeout and cover only the 32 MB Unix limit, not the 64 MB TCP limit.
- The JPEG upload test compares recognised text on a solid-colour image, which is weak.

### Push
- The APNs key is read from the Keychain on the main actor for every push, and the PEM stays cached in memory.
- The dropped-connection and phone-off push tests use fixed 100 ms and 200 ms sleeps.

## Phone app (from task reviews)

### Connection and cache
- Cache write errors are swallowed silently; they should be logged.
- The chat model's listener task is never cancelled (there is one instance, so it only matters if that changes).
- The credentials helper is duplicated across tests.
- The JPEG quality of 0.8 is not asserted.
- The stale-connection backoff test is time-based.
- Slash commands stay empty until the first reconnect after pairing, because the pairing reply carries none.

### Screens
- Debug-only screen hooks sit inside the views.
- There are no UI or notification-path tests.
- A QR left in frame after a failed pairing may not fire again until it leaves view.
- The `chatSwitched` path and the chat view's `.task(id:)` both call open, giving a duplicate open and attach (harmless).

## Parked from the final review

- A phone wipes its pairing on any `helloPhone` refusal, including a Mac-side Keychain read failure (M1).
- The 64 MB line limit applies before authentication; close connections that do not greet within a few seconds (M2).
- The model picker sends the display name, not the id (M3).
- A new empty chat stays read-only after a reconnect, because the Mac drops it when the phone disconnects (M4).
- The phone never sends `detach` when leaving a chat, so `foregroundPhones` still names it (M5).
- ApprovalCleanup goes by chat state, not block, so an old notification can stay while a newer approval waits (M6).
- The push environment comes from `#if DEBUG`, while the entitlement is fixed to `development` (M7).
- Turning the switch on during launch shows "another Bismuth" for up to one poll (M9).
- The late-approval test answers twice from the phone, not Mac then phone (M10).
- `foregroundPhones` is per connection; making it per device (last `foreground` of any connection wins) is not done; keepalive bounds the staleness instead.
- Reconnecting re-opens the chat the phone last had open even if you've since gone back to the list, opens it twice (once per reconnect path), and doesn't re-check which chat is showing after its waits.
- The Mac's reply to "forget this phone" can be lost in a race with the removal; the phone clears itself anyway.
- A paired phone that registers another phone's push token removes that phone's record (needs a stolen token; low risk).
- Unpair on the phone shows no progress for up to 3 s and can be tapped again meanwhile.
- A duplicate guard in `PairedPhones` and an orphaned doc comment in the phone's `AppState`.

## To check by hand

- The sidebar row's Stop button may also select the row; it is on the hands-on list.

## Running the end-to-end pair again

Two gated live tests meet through a scratch folder (take the GPU lock first if other sessions share the Mac):

1. In this repository: `swift build --build-tests`, then
   `BISMUTH_LIVE=1 BISMUTH_E2E_LOOPBACK=1 BISMUTH_E2E_DIR=<empty folder> swift test --skip-build --filter LivePhoneEndToEnd`
   (leave out `BISMUTH_E2E_LOOPBACK` on a Mac where another device on the tailnet runs the phone half). It writes `link.txt`.
2. Once `link.txt` exists, in the BismuthMobile repository's `BismuthMobileKit` folder:
   `BISMUTH_WIRE_PATH=<this repo>/Packages/BismuthWire BISMUTH_E2E_DIR=<same folder> swift test --skip-build --filter LiveMac`.
3. The Mac test writes `mac.json` (timings and checks); delete the folder afterwards.
