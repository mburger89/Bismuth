# iPhone Companion Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An iPhone app (SwiftUI, separate repo) that works as a live remote for Bismuth on the Mac over Tailscale, with pairing, photos and push notifications sent by the Mac straight to APNs.

**Architecture:** The terminal client's protocol moves into a platform-neutral package (`Packages/BismuthWire`) that both apps build. The Mac gains a Tailscale-only TCP listener feeding the existing `ControlServer`, per-connection chats on top of an `AppModel` that keeps every open or running chat live (replies no longer stop when nobody watches), device pairing, and an APNs sender. The phone app keeps its logic in a SwiftPM package (`BismuthMobileKit`, tested with `swift test` on the Mac) and its SwiftUI screens in an XcodeGen-generated app target.

**Tech Stack:** Swift 6.1 language mode 6, MetalUI (Mac UI), SwiftUI + PhotosUI + VisionKit (phone), Network.framework (phone transport), POSIX sockets (Mac listener, as `SocketServer`), CryptoKit ES256 (APNs token), URLSession HTTP/2 (APNs), Security (Keychain), Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-13-iphone-companion-design.md` (Bismuth repo), binding.

## Global Constraints

- Bismuth repo work: branch `feat/phone`, worktree `~/Developer/worktrees/bismuth/phone` (from `docs/phone`). Phone repo: new private repo `~/Developer/BismuthMobile`, first commit on `main`, all work on branch `feat/v1` in that checkout (no worktree; nothing else uses it).
- The phone repo finds BismuthWire through `Context.environment["BISMUTH_WIRE_PATH"]`, default `../../Bismuth/Packages/BismuthWire` (relative to `BismuthMobileKit/`). While `feat/phone` is unmerged every build and test of the phone repo sets `BISMUTH_WIRE_PATH=$HOME/Developer/worktrees/bismuth/phone/Packages/BismuthWire`.
- Mac: off by default; with the Phone switch off nothing listens, nothing is observed, nothing is sent. Port **11536**. Bind only to Tailscale addresses: IPv4 in `100.64.0.0/10`, IPv6 in `fd7a:115c:a1e0::/48`. Never `0.0.0.0`/`::`, never Funnel.
- Pairing code: 8 characters from `ABCDEFGHJKLMNPQRSTUVWXYZ23456789`, single use, expires after **10 minutes**, invalidated after **5** wrong attempts. Device key: 32 random bytes, base64url. Keychain service **"Bismuth Phone"**, account = device UUID string; APNs key account **"apns-key"**.
- Push texts, exactly: approval **"Bismuth needs your OK"**, finished **"Run finished"**, stopped **"Run stopped"**, failed **"Something went wrong"**. Payload carries only those texts, the chat UUID and (approvals) the block ID. Category **`APPROVAL`** with actions **`ALLOW`** ("Allow") and **`DENY`** ("Deny"), both `.authenticationRequired`.
- Push rules: approval is sent unless a phone has that chat open in the foreground. Finished / stopped-not-by-a-user / failed are sent when (the reply was started from a phone OR the Mac has had no input for **120 s**) AND no phone app is in the foreground. A Stop pressed by a user on any device never pushes.
- APNs: `https://api.push.apple.com` (production) / `https://api.sandbox.push.apple.com` (development), `POST /3/device/<token>`, headers `authorization: bearer <jwt>`, `apns-topic: <phone bundle id>`, `apns-push-type: alert`, `apns-priority: 10`. JWT ES256, header `{"alg":"ES256","kid":<keyID>}`, claims `{"iss":<teamID>,"iat":<seconds>}`, reused for **50 minutes**. 410, or 400 with reason `BadDeviceToken`, clears that phone's token.
- Photos: phone downsizes to **2048 px** long side, JPEG quality **0.8**; at most **8** images per message (`ComposerModel.imagesPerMessage`).
- Phone offline cache: chat list plus the last **100** blocks of the **20** most recently opened chats, `FileProtectionType.complete`, cleared on Unpair.
- Phone: bundle ID **`dev.bismuth.BismuthMobile`** (the Mac app is `dev.bismuth.Bismuth`), display name **"Bismuth"**, icon from `Bismuth/Packaging/icon-1024.png`, deployment target **iOS 26.0**, `aps-environment` development.
- Replies keep running when nobody watches: only Stop, delete, quit, a model switch or the run ending stops one.
- No prompt text is added (CLAUDE.md rule; `NoContentSteeringTests` stays green). The "Stopped: the model changed." notice is a `.notice` block, which never enters a prompt; Task 5 verifies that.
- Every Bismuth test that needs the fake engine: `swift build --product BismuthFakeEngine` first. Live GPU work (Task 13 only) takes the shared `gpu.lock` as in earlier plans.
- Tests use temp dirs, `MemorySecretStore`/`TestSecretStore`, never the real Keychain. No broad `pkill`; kill only PIDs you started. No bare `git stash`. Never commit `.superpowers/`. Delete scratch files you make.
- Commit trailers: the controller gives them in each dispatch.

## Review Focus

1. **The phone drops mid-reply (locked, backgrounded, Wi-Fi to cellular)** → the reply keeps running on the Mac; on reconnect the phone re-attaches, gets a snapshot, and shows the text with nothing duplicated or lost. Test: Task 6 `phoneDisconnectMidReplyKeepsRunningAndReattachCatchesUp`, Task 10 `reconnectAfterDropReplacesBlocksFromSnapshot`.
2. **Tailscale goes down or its address changes while the switch is on** → the listener closes, the status line says why, and listening resumes on the new address without a restart. Test: Task 8 `listenerFollowsTailscaleAddressChanges`.
3. **A phone is unpaired while connected** → its connection closes at once and its next hello is refused, while other phones stay connected. Test: Task 4 `unpairClosesOnlyThatPhone`, Task 6 `revokedKeyRefusedBeforeAnyOtherReply`.
4. **An approval is answered on the Mac, then Allow is tapped on the phone's stale notification** → the reply is "Already answered.", nothing else changes, and the phone clears that notification. Test: Task 6 `lateApprovalFromPhoneIsAlreadyAnswered`, Task 11 `staleApprovalActionClearsNotification`.
5. **Bad photo uploads (corrupt bytes, 9 images, a 40 MB image)** → refused with the composer's own messages, and nothing is left in the chat's attachments folder. Test: Task 7 `badUploadsRefusedAndLeaveNoFiles`.

---

## Part A: Bismuth repo (Mac side)

### Task 1: BismuthWire package

**Files:**
- Create: `Packages/BismuthWire/Package.swift` (tools 6.1, platforms `.macOS(.v14)`, `.iOS("26.0")`, library product `BismuthWire`, language mode 6, no dependencies)
- Move into `Packages/BismuthWire/Sources/BismuthWire/` with `git mv`: `Sources/BismuthCore/Remote/RemoteProtocol.swift`, `Remote/LineFramer.swift`, `Chat/ChatRecord.swift`, `Chat/ChatBlock.swift`, `Chat/ImageAttachment.swift`, `TaskCard/TaskCard.swift`, `Support/JSONValue.swift`
- Split: `ToolCall` and `ToolOrigin` out of `Sources/BismuthCore/Tools/ToolTypes.swift` into `BismuthWire/ToolCall.swift`; the `MCPToolsInUse.findTools` name used by `ChatBlock.swift` into `BismuthWire/ToolNames.swift` (`MCPCatalogue` keeps using it from there)
- Modify: `Package.swift` (dependency `.package(path: "Packages/BismuthWire")`; `BismuthCore` depends on product `BismuthWire`), add `Sources/BismuthCore/Exports.swift` with `@_exported import BismuthWire`
- Test: `Packages/BismuthWire/Tests/BismuthWireTests/WireRoundTripTests.swift`

**Interfaces:**
- Produces: module `BismuthWire` holding every type above, public. Anything `BismuthCore`/`BismuthKit` used across the old module boundary as `internal` becomes `public` (for example `ChatBlock.appendText`, `StoredBlock.knownKinds`), with a doc comment; no `@testable` workarounds. Existing code compiles unchanged through the re-export.

- [ ] **Step 1:** Write `WireRoundTripTests` in the new package: `storedBlockRoundTrips` (a `.tool` block with arguments, a `.notice`, a `.user` with an image encode and decode equal), `serverMessageLineEndsWithNewline` (`ServerMessage.event(.chatListChanged).encodedLine().last == 0x0A`), `lineFramerSplitsAcrossAppends`.
- [ ] **Step 2:** `cd Packages/BismuthWire && swift test` → fails (package missing).
- [ ] **Step 3:** Create the package, move and split the files, wire `Package.swift`, add the re-export, make the needed symbols public.
- [ ] **Step 4:** `cd Packages/BismuthWire && swift test` → PASS. `xcodebuild -scheme BismuthWire -destination 'generic/platform=iOS Simulator' build` (from `Packages/BismuthWire`) → BUILD SUCCEEDED. Root: `swift build` → no errors, and `swift build --product BismuthFakeEngine && swift test` → same pass count as master (592) plus nothing new failing.
- [ ] **Step 5:** Commit "BismuthWire: protocol types in a package the phone can build".

### Task 2: Protocol v2 for phones

**Files:**
- Modify: `Packages/BismuthWire/Sources/BismuthWire/RemoteProtocol.swift`
- Create: `Packages/BismuthWire/Sources/BismuthWire/PairingInvite.swift`, `Packages/BismuthWire/Sources/BismuthWire/TolerantDecoding.swift`
- Test: `Packages/BismuthWire/Tests/BismuthWireTests/PhoneProtocolTests.swift`

**Interfaces (Produces, used by Tasks 4, 6, 7, 10, 11):**
```swift
RemoteProtocol.version = 2                       // terminal: exact match, as today
RemoteProtocol.phoneVersions: ClosedRange<Int> = 2...2
public enum PushEnvironment: String, Codable, Sendable { case development, production }
public struct PhoneDeviceInfo: Codable, Sendable, Equatable { name: String; topic: String; pushToken: String?; pushEnvironment: PushEnvironment? }
public struct ImageUpload: Codable, Sendable, Equatable { data: Data; typeHint: String? }
// RemoteRequest, new cases
case pair(code: String, device: PhoneDeviceInfo, minVersion: Int, maxVersion: Int)
case helloPhone(deviceID: UUID, key: String, minVersion: Int, maxVersion: Int)
case registerPush(token: String, environment: PushEnvironment, topic: String)
case foreground(Bool)
case sendImages(text: String, images: [ImageUpload])
case stopChat(chatID: UUID)
case switchModel(name: String, stopRunning: Bool)
// RemoteReply, new cases
case paired(deviceID: UUID, key: String, macName: String)
case helloPhone(version: Int, appVersion: String, macName: String, commands: [RemoteCommandInfo])
case versionMismatch(updatePhone: Bool)          // true when the phone's max < the Mac's min
case wouldStop(count: Int)
case unknown                                     // decoding fallback only
// RemoteEvent, new case
case unknown                                     // decoding fallback only
public struct PairingInvite: Codable, Sendable, Equatable {
    host: String; addresses: [String]; port: UInt16; macName: String; code: String; minVersion: Int; maxVersion: Int
    func link() -> String                        // "bismuth-pair://" + base64url(JSON)
    init?(link: String)
}
public enum RemoteProtocol { static func negotiate(phone: ClosedRange<Int>, mac: ClosedRange<Int>) -> Result<Int, VersionGap> }  // highest common; VersionGap.updatePhone / .updateMac
```
`ServerMessage` decoding never fails on an unknown reply or event case: it yields `.reply(id, .unknown)` / `.event(.unknown)`. `RemoteChatState` decodes an unknown value as `.idle`.

- [ ] **Step 1:** Tests: `unknownEventDecodesAsUnknown` (`{"event":{"someFutureEvent":{"x":1}}}` → `.event(.unknown)`), `unknownReplyKeepsItsID` (`{"reply":{"id":7,"body":{"later":{}}}}` → `.reply(id: 7, .unknown)`; match the real encoded shape of `.reply` when writing it), `negotiatePicksHighestCommon` (`2...3` vs `2...2` → 2), `negotiateGapSaysWhoUpdates` (`1...1` vs `2...2` → `.updatePhone`; `3...3` vs `2...2` → `.updateMac`), `pairingInviteLinkRoundTrips`, `pairingInviteRejectsOtherSchemes` (`"https://x"` → nil), `newRequestsRoundTrip` (each new case).
- [ ] **Step 2:** `swift test` in the package → FAIL.
- [ ] **Step 3:** Implement. The terminal path (`hello(version:)`, exact match) is unchanged; update `bismuth-cli`'s constant use if it compares the number.
- [ ] **Step 4:** Package tests PASS; root `swift build` and `swift test --filter "ControlServer|Terminal"` PASS.
- [ ] **Step 5:** Commit "Protocol v2: phone hello, pairing, uploads, tolerant decoding".

### Task 3: Tailscale-only TCP listener

**Files:**
- Create: `Sources/BismuthCore/Remote/TCPListener.swift`, `Sources/BismuthCore/Remote/TailscaleAddresses.swift`
- Modify: `Sources/BismuthCore/Remote/SocketServer.swift` (only what's needed to share `Connection` and the fd setup; `SocketServer` behaviour unchanged)
- Test: `Tests/BismuthCoreTests/Remote/TCPListenerTests.swift`

**Interfaces (Produces):**
```swift
public enum TailscaleAddresses {
    static func isTailscale(_ address: String) -> Bool      // 100.64.0.0/10 or fd7a:115c:a1e0::/48
    static func current() -> [String]                         // getifaddrs, filtered by isTailscale, IPv4 first
}
public final class TCPListener: @unchecked Sendable {
    public init(addresses: [String], port: UInt16, maxBuffered: Int = 8 << 20, allowLoopbackForTests: Bool = false)
    public func start(onConnect: @escaping @Sendable (Connection) -> Void) throws   // throws .notTailscale(addr) for any address isTailscale rejects (loopback allowed only with the test flag)
    public func stop()
    public var boundAddresses: [String] { get }
}
```

- [ ] **Step 1:** Tests: `classifiesTailscaleAddresses` (`100.64.0.1`, `100.127.255.254`, `fd7a:115c:a1e0::1` → true; `100.63.255.255`, `100.128.0.0`, `192.168.1.5`, `127.0.0.1`, `::1`, `0.0.0.0`, `fd7a:115c:a1e1::1` → false), `refusesNonTailscaleBind` (`["192.168.1.5"]` → throws), `refusesWildcard`, `loopbackForTestsAcceptsAndFramesLines` (port 0 on 127.0.0.1, a client writes two lines in three chunks, `onLine` gets both), `stopClosesConnections`.
- [ ] **Step 2:** `swift test --filter TCPListenerTests` → FAIL.
- [ ] **Step 3:** Implement with the same non-blocking dispatch-source pattern as `SocketServer` (`SO_NOSIGPIPE`, `O_NONBLOCK`, `CLOEXEC`, `SO_REUSEADDR`), one listening fd per address, accepted fds handed to `Connection`.
- [ ] **Step 4:** PASS.
- [ ] **Step 5:** Commit "TCP listener that binds only to Tailscale addresses".

### Task 4: Pairing and paired phones

**Files:**
- Create: `Sources/BismuthKit/Phone/PairingCodes.swift`, `Sources/BismuthKit/Phone/PairedPhones.swift`, `Sources/BismuthCore/Phone/PhoneSettings.swift`
- Test: `Tests/BismuthKitTests/Phone/PairingTests.swift`

**Interfaces (Produces):**
```swift
@MainActor final class PairingCodes {
    init(clock: any Clock<Duration> = ContinuousClock(), random: @escaping () -> String = PairingCodes.newCode)
    func newCode() -> String                  // replaces any earlier code
    func redeem(_ code: String) -> Bool       // single use; false after 10 min or after 5 wrong attempts on the current code
}
public struct PairedPhone: Codable, Sendable, Equatable, Identifiable { id: UUID; name: String; pairedAt: Date; topic: String; pushToken: String?; pushEnvironment: PushEnvironment? }
@MainActor final class PairedPhones {        // phones.json in the data directory; keys in the SecretStore ("Bismuth Phone")
    init(file: URL, secrets: any SecretStore)
    var phones: [PairedPhone] { get }
    func add(_ device: PhoneDeviceInfo) throws -> (PairedPhone, key: String)
    func verify(deviceID: UUID, key: String) -> Bool      // constant-time compare
    func updatePush(deviceID: UUID, token: String?, environment: PushEnvironment?, topic: String)
    func remove(_ id: UUID) throws
    var onRemove: ((UUID) -> Void)?           // ControlServer closes that phone's connections
}
public struct PhoneSettings: Codable, Sendable, Equatable { var enabled = false; var apnsKeyID: String?; var apnsTeamID: String? }  // phone-settings.json
```

- [ ] **Step 1:** Tests: `codeIsEightCharsFromAlphabet`, `codeRedeemsOnce`, `codeExpiresAfterTenMinutes` (test clock), `fiveWrongAttemptsBurnTheCode`, `newCodeReplacesOld`, `addStoresKeyInSecretsNotFile` (the key string is absent from `phones.json` bytes), `verifyRejectsWrongAndRemoved`, `phonesSurviveReload`, `unpairClosesOnlyThatPhone` (two phones; `remove` fires `onRemove` with that id only, the other still verifies).
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** PASS.
- [ ] **Step 5:** Commit "Phone pairing codes and paired-phone store".

### Task 5: Every open or running chat stays live

**Files:**
- Modify: `Sources/BismuthKit/App/AppModel.swift` (replace `departing` with a registry; `retire`, `open`, `newChat`, `delete`, `select(model:)`, `shutdown`/`runShutdown`, `sessionFor`, `replyEnded`), `Sources/BismuthKit/App/ChatSession.swift` (expose `stopOrigin`, see below), `Sources/BismuthKit/App/SidebarView.swift` (row state and Stop)
- Create: `Sources/BismuthKit/App/SessionRegistry.swift`
- Test: `Tests/BismuthKitTests/LiveSessionsTests.swift`

**Interfaces (Produces, used by Tasks 6, 7, 9):**
```swift
public enum SessionHolder: Hashable, Sendable { case window; case connection(Int) }
// AppModel
func holdSession(_ id: UUID, by holder: SessionHolder) async -> ChatSession?   // the live one if any, else loaded from the store
func newSession(by holder: SessionHolder) -> ChatSession
func release(_ id: UUID, by holder: SessionHolder)
func releaseAll(heldBy holder: SessionHolder)
func stopReply(in chatID: UUID)                      // what a list Stop does
var runningChatIDs: Set<UUID> { get }               // observable
var awaitingApprovalChatIDs: Set<UUID> { get }      // observable
func select(model:) async                            // stops EVERY running reply first; each stopped chat gets .notice(kind: .info, text: "Stopped: the model changed.")
// ChatSession
enum StopOrigin { case user, modelSwitch, shutdown }; var lastStopOrigin: StopOrigin? // set by stop(origin:) ; existing stop() == stop(origin: .user)
```
The window keeps using `current`; `open`/`newChat` hold through `.window` and release the window's previous chat without stopping it. A session is saved and dropped only when it has no holder and is not generating (checked on release and in `replyEnded`). A chat open in two places is one `ChatSession`. `delete` stops the chat wherever it lives. `shutdown` stops every live running chat.

- [ ] **Step 1:** Tests (fake engine with `delayMs` long enough to observe): `switchingChatsKeepsReplyRunning` (send in A, open B, A still generating, A's reply completes and is saved), `reopeningRunningChatGivesSameSession`, `twoChatsRunAtOnceTakeTurns` (both finish; tokens interleave by turns), `modelSwitchStopsAllRunningWithNotice` (both chats get the notice block; `lastStopOrigin == .modelSwitch`), `deleteStopsBackgroundChat`, `releasedIdleChatIsDropped` (after reply ends with no holder, `sessionFor(id) == nil`, record on disk), `shutdownStopsBackgroundChats`, `rowShowsRunningAndApproval` (sidebar row state for a background chat), `noticeNeverEntersPrompt` (render the prompt for a chat with the model-change notice; its text is absent).
- [ ] **Step 2:** FAIL. **Step 3:** Implement. Sidebar: `ChatRow` gains `state` (`idle`/`running`/`awaitingApproval`) and a Stop button while running; keep the row `Equatable`.
- [ ] **Step 4:** `swift test --filter "LiveSessions|ChatSession|AppModel|Sidebar|Durability"` PASS, then the full suite.
- [ ] **Step 5:** Measure: send→first token and tokens/s in the window with the fake engine, master vs branch, 5 runs each, numbers in the report (no worse than master within noise).
- [ ] **Step 6:** Commit "Replies keep running when nobody watches; chats stay live while open anywhere".

### Task 6: Phone connections in ControlServer

**Files:**
- Modify: `Sources/BismuthKit/Remote/ControlServer.swift`, `Sources/BismuthKit/Remote/ChatFeed.swift` (per-feed last flags/card), `Sources/BismuthKit/Remote/RemoteCommandHost.swift`
- Test: `Tests/BismuthKitTests/PhoneControlTests.swift` (reuse `TestClient`/`withServer` from `ControlServerTests.swift`; phone mode is chosen by the hello, not the transport, so these tests run over the Unix socket)

**Interfaces:**
- Consumes: Task 2 cases, Task 4 `PairedPhones`/`PairingCodes`, Task 5 holders.
- Produces: `ControlServer.init(app:path:phones:pairing:maxBuffered:onQuit:)` plus `func attachListener(_ listener: TCPListener) throws` and `func closeConnections(of deviceID: UUID)`; per client `kind: .terminal | .phone(deviceID: UUID)`; `var foregroundPhones: [UUID: UUID?]` (device → chat open in the foreground, nil when only the list is shown; derived from the phone's last `foreground(Bool)` plus the chat it has attached) for Task 9.

Behaviour for phone clients: the first line must be `pair` or `helloPhone`, anything else is refused and the connection closed. `pair` redeems the code, negotiates versions, returns `.paired`, then the client is greeted as that phone. `helloPhone` verifies the key and negotiates; a bad key gets `.refused("This phone isn't paired.")` and the connection closes, before any other reply. `open`/`newChat`/`/new` hold sessions by `.connection(id)` and never touch `current`; `attach` snapshots the client's own chat; `send`, `stop`, `rerun`, `edit`, `approve`, `deny`, card edits and `thinking` act on the client's chat. `stopChat` stops any chat. `switchModel(name, stopRunning: false)` with other running chats returns `.wouldStop(count)`; with `true` it switches. `chatListChanged` goes to every phone whenever any chat's running or approval state changes. `flagsChanged`/`cardChanged` go to the clients following the session that changed. On disconnect `releaseAll(heldBy: .connection(id))`. The terminal path behaves exactly as today.

- [ ] **Step 1:** Tests: `pairThenHelloWithKey`, `wrongCodeRefused`, `revokedKeyRefusedBeforeAnyOtherReply`, `requestBeforeHelloClosesPhone`, `phoneOpenDoesNotMoveWindow`, `windowOpenDoesNotMovePhone`, `twoDevicesShareOneSession` (phone and terminal attach the same chat; both see the same `textAppended`), `sendWhileRunningRefused` ("A reply is still running — /stop first."), `phoneDisconnectMidReplyKeepsRunningAndReattachCatchesUp` (snapshot after reconnect holds the full reply), `lateApprovalFromPhoneIsAlreadyAnswered`, `switchModelWouldStopThenStops`, `listStateChangesReachPhones`, `slashNewOnPhoneKeepsWindow`, `versionGapRefusedWithWhoUpdates`, `terminalBehaviourUnchanged` (existing ControlServer suites pass untouched).
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** PASS plus full suite.
- [ ] **Step 5:** Commit "Phone connections: own chats, pairing, model-switch confirmation".

### Task 7: Photo uploads from the phone

**Files:**
- Modify: `Sources/BismuthKit/Remote/ControlServer.swift` (handle `sendImages`), `Sources/BismuthKit/Chat/ComposerModel.swift` only if a data-intake helper must become reachable
- Test: `Tests/BismuthKitTests/PhoneUploadTests.swift`

**Interfaces:** Consumes `ImageUpload`; uses `ComposerModel.intake(_ data:typeHint:name:target:)`, the same 3 s recognised-text step as path sends, `ComposerModel.discard` on any failure. Phone connections get `maxLine` 48 MB.

- [ ] **Step 1:** Tests: `jpegUploadAttachesToPhonesChat` (image saved under `Attachments/<chatID>/`, user block holds it, the vision/OCR path matches a path send), `badUploadsRefusedAndLeaveNoFiles` (corrupt bytes → the composer's message; 9 images → `ImageIntakeError.tooMany.userMessage`; a 40 MB image → the size message; attachments folder empty after each).
- [ ] **Step 2–4:** FAIL → implement → PASS.
- [ ] **Step 5:** Commit "Photo uploads from the phone".

### Task 8: Phone host, Settings tab, close policy

**Files:**
- Create: `Sources/BismuthKit/Phone/PhoneHost.swift`, `Sources/BismuthKit/Settings/PhoneSettingsView.swift`, `Sources/BismuthKit/Phone/QRCode.swift`
- Modify: `Sources/BismuthKit/Settings/SettingsWindow.swift` (tab `.phone`, title "Phone", after Serve), `Sources/BismuthKit/App/WindowClosePolicy.swift` (`onClose(serving:phoneOn:)`; reopen rules treat phone-on like serving), `Sources/Bismuth/main.swift` (pass `phoneOn`), `Sources/BismuthKit/App/AppModel.swift` (own `PhoneHost`, settings load/save)
- Test: `Tests/BismuthKitTests/Phone/PhoneHostTests.swift`, `Tests/BismuthKitTests/Phone/PhoneSettingsViewTests.swift`, extend `WindowClosePolicyTests`

**Interfaces:**
```swift
@MainActor final class PhoneHost {
    init(app: AppModel, settingsFile: URL, phones: PairedPhones, addresses: @escaping () -> [String] = TailscaleAddresses.current, pollEvery: Duration = .seconds(15))
    var status: PhoneStatus { get }          // .off, .noTailscale, .listening([String]), .failed(String)
    func setEnabled(_ on: Bool)
    func newInvite() -> PairingInvite         // host = MagicDNS name if `tailscale status --json` is readable, else ""; addresses = current Tailscale addresses
}
```
Settings tab rows: the switch "Let my iPhone use Bismuth"; the status line ("Listening on <address>", "Tailscale isn't running on this Mac", or the error); "Pair a phone" showing the QR code (CoreImage `CIQRCodeGenerator` from `invite.link()`), the code's expiry, and "Copy pairing link"; the paired phones list with Unpair; the APNs fields (Key ID, Team ID, "Choose key file…" importing a `.p8` into the SecretStore account "apns-key"; the file isn't kept) with "Push ready" or what's missing. With the switch off the tab shows only the switch and a one-line explanation, and nothing listens or polls.

- [ ] **Step 1:** Tests: `offMeansNothingListensOrPolls`, `listenerFollowsTailscaleAddressChanges` (address provider returns [] → `.noTailscale`; then `["100.100.1.2"]` (bound with the loopback test flag substituted) → `.listening`; then a new address → rebinds), `unpairInTabClosesConnection`, `apnsKeyImportStoresInSecretsOnly`, `closeKeepsRunningWhilePhoneOn` (policy), Settings view snapshot-style tests in the pattern of `ServeSettingsViewTests`.
- [ ] **Step 2–4:** FAIL → implement → PASS plus full suite.
- [ ] **Step 5:** Commit "Phone tab: switch, pairing QR, paired phones, push key".

### Task 9: Push sender

**Files:**
- Create: `Sources/BismuthKit/Phone/APNsToken.swift`, `Sources/BismuthKit/Phone/PushSender.swift`, `Sources/BismuthKit/Phone/PushRules.swift`
- Modify: `Sources/BismuthKit/App/AppModel.swift` / `ChatSession.swift` / `ToolTurn.swift` (report approval-needed and reply outcomes with `startedFromPhone`), `PhoneHost.swift` (owns the sender)
- Test: `Tests/BismuthKitTests/Phone/PushTests.swift`

**Interfaces:**
```swift
struct APNsToken { init(keyPEM: String, keyID: String, teamID: String, now: @escaping () -> Date = Date.init) throws; mutating func bearer() -> String }  // ES256 JWS, reused 50 min
enum PushKind { case approval(chatID: UUID, blockID: String), finished(UUID), stopped(UUID), failed(UUID) }
enum ReplyOutcome { case finished, stoppedByUser, stoppedOther, failed }
struct PushRules { static func shouldSend(_ kind: PushKind, startedFromPhone: Bool, macIdleSeconds: TimeInterval, foregroundPhones: [UUID: UUID?]) -> Bool }
protocol PushTransport: Sendable { func send(_ request: URLRequest) async throws -> (Int, Data) }
@MainActor final class PushSender {
    init(phones: PairedPhones, settings: () -> PhoneSettings, secrets: any SecretStore, transport: any PushTransport = URLSessionPushTransport(), idleSeconds: @escaping () -> TimeInterval = PushSender.macIdleSeconds)
    func notify(_ kind: PushKind, startedFromPhone: Bool, foregroundPhones: [UUID: UUID?]) async
    static func payload(for kind: PushKind) -> Data
}
```
`macIdleSeconds` uses `CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)` for any input. A session records whether its current reply was started from a phone connection. `ReplyOutcome` maps from how the reply ended: user Stop → `.stoppedByUser` (no push), model switch / context full / step limit → `.stoppedOther`, an error notice / engine crash / out of memory → `.failed`.

- [ ] **Step 1:** Tests: `tokenVerifiesWithPublicKey` (decode the JWT, check header/claims, verify the signature with the key's public key), `tokenReusedFor50Minutes`, `payloadHasNoChatContent` (a chat titled and filled with `MARKER-9431` and a tool named `marker_tool`: no payload byte sequence contains either; also check the exact JSON keys `aps`, `chat`, `block`), `approvalPayloadHasCategoryAndBlock`, `rulesTable` (one case per rule line in Global Constraints, including "user Stop never pushes"), `requestShape` (host per environment, path, the four headers), `goneTokenCleared` (410 and 400 `BadDeviceToken` clear the token), `noKeyMeansNoSend`, `endToEndApprovalPush` (a fake-engine tool call awaiting approval in a phone-started chat produces one captured request).
- [ ] **Step 2–4:** FAIL → implement → PASS plus full suite.
- [ ] **Step 5:** Commit "Push notifications straight to APNs".

---

## Part B: BismuthMobile repo (iPhone app)

Part B starts once Task 2 is committed and runs beside Tasks 3–9. It needs `brew install xcodegen` once (ruling at planning; a developer tool, no project dependency).

### Task 10: Repo, packages and the connection

**Files (in `~/Developer/BismuthMobile`):**
- Create: `project.yml` (XcodeGen: app target `Bismuth`, bundle `dev.bismuth.BismuthMobile`, iOS 26.0, `DEVELOPMENT_TEAM` from `security find-identity -v -p codesigning`'s Apple Development team, entitlement `aps-environment: development`, `NSCameraUsageDescription` "Bismuth uses the camera to scan the pairing code on your Mac and to take photos you send.", package dependency `BismuthMobileKit`), generated `Bismuth.xcodeproj` (committed), `App/BismuthApp.swift` (a placeholder root view), `App/Assets.xcassets/AppIcon.appiconset` (from `Bismuth/Packaging/icon-1024.png`), `.gitignore`, `README.md`
- Create: `BismuthMobileKit/Package.swift` (platforms `.iOS("26.0")`, `.macOS(.v14)`; library `BismuthMobileKit`; dependency BismuthWire via `BISMUTH_WIRE_PATH`, see Global Constraints), `BismuthMobileKit/Sources/BismuthMobileKit/Connection/LineTransport.swift`, `.../Connection/NWLineTransport.swift`, `.../Connection/MacConnection.swift`
- Test: `BismuthMobileKit/Tests/BismuthMobileKitTests/MacConnectionTests.swift` with `FakeMac.swift` (an `NWListener` on loopback speaking the protocol from scripted answers)

**Interfaces (Produces):**
```swift
public protocol LineTransport: Sendable { func connect(host: String, port: UInt16) async throws; func send(_ line: Data) async throws; var lines: AsyncThrowingStream<Data, Error> { get }; func close() }
public enum ConnectionState: Equatable, Sendable { case notPaired, connecting, connected(macName: String), unreachable(lastSeen: Date?), updateNeeded(phone: Bool) }
@MainActor public final class MacConnection {
    public init(credentials: any CredentialStore, transport: @escaping () -> any LineTransport = { NWLineTransport() }, clock: any Clock<Duration> = ContinuousClock())
    public var state: ConnectionState { get }                 // @Observable
    public var events: AsyncStream<RemoteEvent> { get }
    public func pair(with invite: PairingInvite, device: PhoneDeviceInfo) async throws
    public func connect() async                               // tries each invite address then host; backoff 1, 2, 4, 8, 15 s, capped at 15
    public func request(_ request: RemoteRequest) async throws -> RemoteReply   // id correlation; 20 s timeout
    public func disconnect()
}
```
(`CredentialStore` comes from Task 11's interface but is defined here as `protocol CredentialStore { func load() -> PhoneCredentials?; func save(_: PhoneCredentials) throws; func clear() throws }`, `struct PhoneCredentials: Codable { deviceID: UUID; key: String; macName: String; invite: PairingInvite }`, with `MemoryCredentialStore`.)

- [ ] **Step 1:** Tests: `pairsAndStoresCredentials`, `helloWithStoredKey`, `refusedKeyBecomesNotPaired` (clears credentials), `versionGapBecomesUpdateNeeded`, `repliesMatchByID` (two concurrent requests answered out of order), `eventsStream`, `unknownEventIgnored`, `reconnectBacksOff` (test clock), `fallsBackToSecondAddress`, `reconnectAfterDropReplacesBlocksFromSnapshot` (via the event stream: after a drop, `connect()` re-sends hello and the caller can re-attach).
- [ ] **Step 2:** `cd BismuthMobileKit && BISMUTH_WIRE_PATH=… swift test` → FAIL.
- [ ] **Step 3:** Implement; `git init`, first commit on `main` (README, .gitignore), then branch `feat/v1`.
- [ ] **Step 4:** Kit tests PASS; `xcodegen generate && BISMUTH_WIRE_PATH=… xcodebuild -project Bismuth.xcodeproj -scheme Bismuth -destination 'generic/platform=iOS Simulator' build` → BUILD SUCCEEDED.
- [ ] **Step 5:** Commit "Bismuth for iPhone: project, kit package, connection to the Mac".

### Task 11: Pairing, chat state, offline cache, notifications logic

**Files:** `BismuthMobileKit/Sources/BismuthMobileKit/Pairing/KeychainCredentialStore.swift`, `Model/ChatListModel.swift`, `Model/ChatModel.swift`, `Cache/OfflineCache.swift`, `Images/PhotoPreparer.swift`, `Notifications/NotificationActions.swift`, `Preview/PreviewMac.swift` (an in-memory `LineTransport` with canned chats, for SwiftUI previews and simulator screenshots via launch argument `-preview-mac`); tests beside them.

**Interfaces (Produces, used by Task 12):**
```swift
@MainActor @Observable public final class ChatListModel { public var chats: [RemoteChat]; public func refresh() async; public func delete(_ id: UUID) async; public func stop(_ id: UUID) async }
@MainActor @Observable public final class ChatModel {
    public var blocks: [RemoteBlock]; public var flags: RemoteFlags; public var card: TaskCard; public var isReadOnly: Bool
    public func open(_ id: UUID?) async          // nil = new chat
    public func send(_ text: String, photos: [Data]) async -> String?   // refusal text
    public func stop() async; public func rerun() async; public func edit(_ blockID: String, _ text: String) async
    public func approve(_ blockID: String, always: Bool) async; public func deny(_ blockID: String) async
    public func setThinking(_ on: Bool) async; public func editCard(_ edit: CardEdit) async
    public func olderBlocks() async
}
public struct OfflineCache { init(directory: URL); func save(chats: [RemoteChat]); func save(chatID: UUID, blocks: [RemoteBlock]); func chats() -> [RemoteChat]; func blocks(for: UUID) -> [RemoteBlock]?; func clear() }   // 20 chats × 100 blocks, .complete protection
public enum PhotoPreparer { static func jpeg(from data: Data) throws -> Data }   // ≤ 2048 px long side, quality 0.8, via ImageIO
public enum NotificationActions { static let category = "APPROVAL", allow = "ALLOW", deny = "DENY"
    static func handle(actionID: String, userInfo: [AnyHashable: Any], connection: MacConnection) async -> ActionResult }  // .answered, .alreadyAnswered, .unreachable
```
`ChatModel` applies snapshot and every `RemoteEvent` (`blockAppended`, `textAppended`, `blockChanged`, `blocksTruncated`, `blockRemoved`, `cardChanged`, `flagsChanged`, `fellBehind` → re-attach) and drops `.unknown`.

- [ ] **Step 1:** Tests: `snapshotThenEventsBuildTranscript`, `fellBehindReattaches`, `offlineShowsCacheReadOnly`, `cacheKeepsTwentyChatsHundredBlocks`, `cacheClearedOnUnpair`, `photoDownsizedTo2048`, `sendRunningRefusalSurfaced`, `allowActionApproves`, `staleApprovalActionClearsNotification` (reply "Already answered." → `.alreadyAnswered`), `unreachableActionReported`.
- [ ] **Step 2–4:** FAIL → implement → PASS.
- [ ] **Step 5:** Commit "Chat state, offline cache, photos, notification actions".

### Task 12: SwiftUI screens and push registration

**Files:** `App/` — `RootView.swift` (state switch), `PairingView.swift` (VisionKit `DataScannerViewController` QR scan + "Paste pairing link"), `ChatListView.swift` (rows with running / waiting-for-approval badges, swipe Stop and Delete, offline banner "Can't reach your Mac" with last-seen time), `ChatView.swift` (Markdown via `AttributedString(markdown:)` with fenced code blocks as monospaced cards; thinking collapsed; tool cards with Allow once / Always allow / Deny; composer with `PhotosPicker`, camera, Send, Stop, "Reply running"), `TaskCardSheet.swift`, `ModelPickerView.swift` (`.wouldStop(count)` → confirmation "This stops N running replies. Switch anyway?"), `SettingsView.swift` (paired Mac, Unpair, notification permission status), `AppDelegate.swift` (remote-notification registration → `registerPush` with environment `development` for debug builds and topic = bundle ID; `UNNotificationCategory` per Global Constraints; action handling through `NotificationActions`; `foreground(true/false)` on scene phase changes; on each connect, remove delivered `APPROVAL` notifications whose chat is no longer awaiting approval; when an action returns `.unreachable`, post a local notification "Couldn't reach your Mac").

- [ ] **Step 1:** Build: `xcodegen generate && BISMUTH_WIRE_PATH=… xcodebuild … -destination 'platform=iOS Simulator,name=<an installed iPhone>' build` → BUILD SUCCEEDED.
- [ ] **Step 2:** UI check in the simulator with `-preview-mac`: screenshots (`xcrun simctl io booted screenshot`) of pairing, chat list (one running, one awaiting approval), a chat with thinking + tool card + code block, the task card sheet, the model-switch confirmation, offline banner, Settings; Dynamic Type at the largest accessibility size for the chat screen. Look at each screenshot; fix what's clipped or unreadable. Delete the screenshots after the report lists what was checked.
- [ ] **Step 3:** Commit "Screens, pairing scanner, push registration".

---

## Part C: Together

### Task 13: End to end, measurement, hands-on

**Files:** `docs/phone-hands-on.md`, `docs/phone-followups.md` (Bismuth repo), `README.md` (BismuthMobile, how to build with `BISMUTH_WIRE_PATH` and later without it)

- [ ] **Step 1:** Build the Mac app from `feat/phone` (`scripts/bundle-macos.sh`), run it with a temp `BISMUTH_DATA_DIR`, turn Phone on. If this Mac has no Tailscale address, say so in the report and run the same steps with the loopback test flag. Pair the simulator app by pasting the link; open a chat on each side; send from the phone with a small local model (take `gpu.lock`); watch it stream on both; send a photo; trigger a tool approval and answer it from the phone; switch chats in the window during a reply and confirm it finishes.
- [ ] **Step 2:** Measure, 5 runs each, report medians: window send→first token and frame p50/p99 with no phone vs a phone attached to the same chat; Mac-token-to-phone-text delay; with Phone off, confirm no listening socket (`lsof -nP -iTCP:11536`) and no poll timer.
- [ ] **Step 3:** Write `docs/phone-hands-on.md` for the user: real-phone install from Xcode, creating the APNs key on the developer site and choosing it in Settings, pairing by QR, every goal in the spec as a check item, approval from the lock screen with Face ID, a run-finished push while away, unpair. Write `docs/phone-followups.md` (the SleepGuard approval-cap limit, the quit confirmation, anything parked).
- [ ] **Step 4:** Commit in both repos.
