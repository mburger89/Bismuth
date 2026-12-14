# iPhone companion (design)

Approved direction 2026-12-13, updated 2026-12-14 after the builder check. The user chose the phone as a remote for Bismuth on the Mac (not models on the phone), Swift and SwiftUI in a separate repo, and real push notifications (they have a paid Apple Developer account).

## Intent

Bismuth runs models, chats, memory and tools on the Mac. Away from the desk the user already reaches it through the `bismuth` terminal client over SSH from the Moshi app. The companion makes that a proper iPhone app: the same chats, live, with taps for approvals, photos from the phone, and a notification when a run needs the user or has finished.

## Goals (first version)

- **The same chats as the Mac, live.** The phone lists and opens the Mac's chats. A chat started on either device appears on the other at once. A reply streams on every device that has the chat open. While a chat's reply is running, that chat takes no new message from any device (as in the window today): the composer shows "Reply running" with Stop. A tool approval can be answered on any device; the first answer wins (as today for the terminal).
- **Everything the terminal client can do:** list, open, start and delete chats; send, stop, rerun, edit a message; approve (once or always) or deny tool use; view and edit the task card; the thinking switch; pick the model; slash commands.
- **Photos:** from the camera or the photo library, sent with a message and handled by the Mac exactly like images added in the window (vision models see them, text-only models get the recognised text).
- **Its own open chat.** Opening a chat on the phone never changes which chat the Mac window shows, and the reverse.
- **Push notifications** when a tool needs approval, when a run finishes or stops, and when something fails (engine crash, out of memory, a run ending in an error). Approval notifications carry Allow and Deny buttons that require Face ID (or the passcode) before they act.
- **Reachable from anywhere** the phone has internet, through the user's Tailscale network, and from nowhere else.
- **Offline reading.** When the Mac can't be reached the phone shows the chat list and the recently opened chats as it last saw them, read-only, with a clear "Can't reach your Mac" state, and reconnects by itself.

## Non-goals (later, if ever)

- Running models on the phone.
- More than one Mac per phone.
- Changing Bismuth's settings from the phone (permission level, sandbox, MCP servers, model settings, serving). The phone answers approvals; it does not change policy.
- Pictures in answers on the phone (the phone shows the link text; the Mac view is unchanged).
- An iPad-tuned layout (the iPhone layout may run on iPad as it falls out).
- App Store release. Version 1 is installed on the user's own phone from Xcode or TestFlight.
- A relay server, CloudKit, or anything else that runs outside the user's own devices besides Apple's push service.

## Anti-goals

- **Anything reachable from the internet or the home network.** The Mac listens only on its Tailscale address. Never Tailscale Funnel, never `0.0.0.0`.
- **Chat content passing through Apple or anyone else.** A push carries the kind of event and opaque IDs only: no chat text, no chat title, no tool name or arguments.
- **The phone moving the Mac window,** or the window moving the phone.
- **Any cost when no phone is paired.** With the Phone switch off nothing listens, nothing observes, nothing is sent. Chat speed in the window is unchanged with a phone connected.
- **Steering the model.** The companion adds no prompt text (the CLAUDE.md rule; `NoContentSteeringTests` stays green).
- **A second source of truth for chats.** The Mac's chat store is the only one. The phone's offline copy is a read-only cache it can throw away.

## Approaches

1. **Phone as a remote for the Mac (chosen).** Reuses the Mac's models, chats, memory, tools and the terminal client's protocol. Costs: a network door on the Mac, and the Mac has to be awake and reachable.
2. Models on the phone. MLX runs on iOS and a 4B model fits recent iPhones, but iOS allows no helper processes (the engine would live in the app, against Bismuth's core split), the shell tool and sandbox have no iOS equivalent, and chats would not be shared. Effectively a second product. Rejected for now.
3. UI options: a MetalUI iOS backend (large, MetalUI-side work) or SwiftUI. The user chose SwiftUI in a separate repo.

Push delivery: **the Mac sends straight to Apple's push service (APNs) with a token-signing key from the user's developer account (chosen).** No server to run. Rejected: a small relay server (one more thing to host and secure) and CloudKit subscriptions (needs the Mac app fully signed with iCloud entitlements, which it isn't, and its pushes can be late).

## Design

### Shape

- **Bismuth repo (Mac side):** a "Phone" switch and pairing in Settings; a network listener on the Tailscale address; per-connection open chats; image upload; the push sender.
- **New private repo `~/Developer/BismuthMobile`:** the iPhone app, SwiftUI, app name "Bismuth", the Islands icon. Whether it goes public is decided later.
- **Shared protocol:** the terminal client's protocol types move into a small platform-neutral Swift package inside the Bismuth repo, `Packages/BismuthWire` (the requests, replies and events, `StoredBlock` and the block types it needs, `TaskCard`, the line framer). It builds for macOS and iOS and depends on nothing from llama.cpp, MLX or AppKit. `BismuthCore` re-exports or depends on it so existing code is unchanged. The phone repo depends on it as a local path package (`../Bismuth/Packages/BismuthWire`).

### The connection

- **Off by default.** Settings gets a Phone tab: the switch, the pairing QR code (with "Copy pairing link" beside it; the phone can paste the link instead of scanning, which also lets the simulator pair), the list of paired phones with Unpair, and a status line (listening on which address, or why not).
- **Tailscale only.** The listener binds to the Mac's Tailscale addresses (the 100.64.0.0/10 IPv4 and fd7a:115c:a1e0::/48 IPv6 interface addresses), port 11536. If Tailscale is not running the status line says so and nothing listens; when the address appears later the listener starts. Traffic between tailnet devices is already encrypted end to end by WireGuard, so the connection adds no TLS of its own.
- **Same messages as the terminal.** Line-framed JSON over TCP, the existing request/reply/event protocol at a new version, plus the additions below. The terminal client keeps working unchanged over its Unix socket.
- **Pairing.** The QR code holds the Mac's Tailscale name and address, the port, the Mac's display name and a one-time pairing code (single use, expires after 10 minutes, a new one each time the pairing view opens). The phone connects and presents the code with its device name. The Mac answers with a long-lived device key (32 random bytes). The Mac keeps the key in its Keychain under that device; the phone keeps it in its Keychain. Every later connection opens with `hello` carrying the device key; a wrong or revoked key is refused before anything else is answered. Unpair revokes the key and closes that phone's connection. Several phones may be paired.
- **Keeping Bismuth running.** While the Phone switch is on, closing the window keeps Bismuth running windowless, the same rule as while serving (`WindowClosePolicy`). Open at login (from the serve work) covers restarts.
- **Sleep.** `SleepGuard` already keeps the Mac from idle sleep while any chat runs, and phone-started runs use the same chats, so they are covered. A connected but idle phone does not keep the Mac awake. A sleeping Mac is unreachable (Tailscale cannot wake it); the phone shows that state. Known limit: `SleepGuard` lets go after a run has only been waiting for approval for its cap, so an approval left unanswered long enough can find the Mac asleep. Version 1 documents this. Changing the cap is a follow-up.

### Replies keep running when nobody is looking (user decision, 2026-12-14)

- Today switching chats in the window stops the running reply (`AppModel.retire` calls `stop()`; `departing` holds sessions winding down after that stop). iOS drops the phone's connection soon after the app leaves the foreground, so tying a run to a watcher would stop every phone-started run and make the run-finished and approval pushes impossible.
- **The user chose: replies keep running everywhere.** Switching chats in the window, closing a chat on the phone, or a phone disconnecting never stops a reply. Only Stop, delete, quitting Bismuth, a model switch (below) or the run ending stops it. This changes the Mac window's behaviour on purpose.
- The sidebar (and the phone's chat list) shows which chats are running or waiting for approval, and each running chat can be stopped from the list as well as inside it.
- Several chats can run at once. They take turns on the one engine through `EngineTurnLine` (per generation step, as chats and API clients do today), so each is slower while another runs. A single running chat is as fast as today.
- Quitting Bismuth stops every running reply, as quitting stops the window's reply today (there is no quit confirmation today; adding one is a follow-up). Ruling at planning, 2026-12-14: the design first said "asks first, as it does today", which was wrong.

### Chats open on more than one device

- Today the app holds one live chat (`AppModel.current`, the window's) plus `departing`, and the terminal's `open` switches the window. The Mac side must hold one live `ChatSession` per chat that is open on any device or running: the window's, each phone connection's, and every running chat. A chat open on two devices is the same session object, so streaming, approvals and the task card are shared.
- A phone connection opens and starts chats for itself only (including `/new`). The window's `current` changes only from the window (and from the terminal client, which keeps its present behaviour).
- A session that is neither open anywhere nor running is saved and released as today.
- **Model picks.** The loaded model is app-wide (one model in memory). Picking a model from any device changes it everywhere and stops every running reply. When other replies are running, the picking device asks first ("This stops 2 running replies. Switch anyway?"). Each stopped chat shows that it stopped because the model changed.

### Versions

- The phone is installed separately from the Mac app, so the two must tolerate some version difference. `hello` agrees on a range of protocol versions instead of one exact number, and decoding skips unknown events and block kinds instead of failing the line. When the ranges don't overlap, the phone shows "Update Bismuth on your phone" (or on the Mac). The terminal client keeps its exact-match rule.

### Photos

- The phone downsizes each photo to at most 2048 pixels on the long side, as JPEG, and sends it in the request (a new `send` variant carrying image data instead of Mac file paths). Up to 8 images per message, the window's limit.
- The Mac writes them into the chat's attachments folder and runs the same intake as the composer (vision or recognised text, the same errors).

### Push notifications

- **Setup on the Mac, once:** in the Phone tab the user enters the key ID and team ID and chooses the `.p8` APNs key file from their developer account. Bismuth stores the key in the Keychain and does not keep the file. Each phone sends its APNs device token (and whether it is a development or production build) at pairing and whenever the token changes.
- **Sending:** HTTP/2 to Apple's push service with a token signed ES256 (CryptoKit), the token reused for its allowed lifetime. Development builds use the sandbox host.
- **Payload:** an alert whose text is one of a fixed set ("Bismuth needs your OK", "Run finished", "Run stopped", "Something went wrong"), plus the chat ID and, for approvals, the approval's block ID. Nothing else. Approvals use a notification category with Allow and Deny actions, both marked authentication-required.
- **When:**
  - An approval is needed: always pushed, unless a phone has that chat open in the foreground right now.
  - A run finished or stopped, or failed: pushed when the run was started from a phone, or when the Mac has had no keyboard or mouse input for 2 minutes, and no phone has the app in the foreground. A user sitting at the Mac does not get their phone buzzing for every reply.
  - Sent to every paired phone.
- **Answering from the notification:** the action wakes the app in the background. It connects, sends the approve or deny (first answer still wins), and exits. If the Mac can't be reached it posts a local "Couldn't reach your Mac" notification. When an approval is answered anywhere, the phone removes that approval's delivered notification the next time it connects.

### The iPhone app

- **Screens:** the chat list (with live state: running, waiting for approval); a chat (messages with Markdown and code blocks, thinking in a collapsed card, tool calls as cards with their approval buttons, the task card behind a button, the composer with photo picker, Stop); a model picker; Settings (the paired Mac, Unpair, notification status).
- **States:** connecting, connected, can't reach your Mac (with the last-seen time), not paired (the scanner).
- **Offline cache:** the chat list and the last 100 blocks of each of the 20 most recently opened chats, stored in the app's container with complete file protection. Cleared on Unpair.
- **Platform:** current iOS and Xcode. Accessibility: Dynamic Type and VoiceOver labels throughout.

## Testing and measurement

- **Mac side:**
  - unit tests for the pairing code (single use, expiry);
  - refusal of wrong and revoked keys before any other reply;
  - the listener refusing to bind anywhere but a Tailscale address;
  - per-connection chats never moving the window, and a chat open on two connections sharing one session;
  - a reply that keeps running when the window switches chats and when the phone disconnects, and a second running chat waiting its turn;
  - a model pick stopping every running reply and saying why in each;
  - version ranges: overlapping ranges connect, unknown events are skipped, non-overlapping ranges get the update message;
  - image upload intake;
  - push payloads containing none of the chat's text, title or tool names (a test that feeds marked text through and checks the bytes);
  - JWT signing against a known key;
  - the push decision rules.
  - The push sender is tested against a local fake APNs endpoint.
- **Phone side:** unit tests for the protocol client against a fake server; the offline cache; notification action handling; a simulator UI pass over each screen.
- **Live:** the real phone on the tailnet against the real app: pairing, a chat started on each device seen on the other, a reply streaming on both, a photo, an approval from the lock screen, a run-finished push while away. These are written as a hands-on list for the user (`docs/phone-hands-on.md`).
- **Measurement:**
  - window chat speed and frame time with a phone connected and streaming, against no phone (must not be worse);
  - the time from a token on the Mac to text on the phone over Tailscale (reported, not gated);
  - nothing listening and no observation armed with the switch off.

## Left to the builder

- Exact type and file names, and how `ControlServer` is split between the Unix socket and the network listener.
- How `BismuthCore` adopts `BismuthWire` (re-export or move).
- The iOS project setup (Xcode project or a generator).
- Markdown rendering on the phone.
- The new protocol version number and the shape of the added messages.
