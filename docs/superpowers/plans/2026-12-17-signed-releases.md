# Signed Releases and Auto-Updates Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Bismuth ships like Alloy: Developer ID signed and notarized app and DMG, a GitHub release on the public repo, and Sparkle auto-updates from a feed on the Bismuth Pages site.

**Architecture:** Port Alloy's proven pieces (`~/Developer/Alloy`: `scripts/release-macos.sh`, the Sparkle parts of `scripts/bundle-macos.sh`, `Packaging/macOS/dmg/`, `Sources/AlloyKit/Update/*`, `Tests/ReleaseScriptTests`, `Tests/AlloyKitTests/UpdateTests.swift`) and adapt names, paths and Bismuth's three helpers. Tasks 1 and 2 touch disjoint files and run in parallel; Task 3 is the real release, run by the controller.

**Tech Stack:** Swift 6 / SwiftPM, MetalUI, Sparkle 2.10.1 (binary xcframework), bash, codesign, notarytool, hdiutil, gh.

**Spec:** `docs/superpowers/specs/2026-12-17-signed-releases-design.md`

## Global Constraints

- Sparkle pinned `exact: "2.10.1"` (Alloy's pin).
- Feed URL `https://mburger89.github.io/Bismuth/appcast.xml`; file in the repo `site/appcast.xml`.
- Env: `BISMUTH_SIGN_IDENTITY` (exists), `BISMUTH_NOTARY_PROFILE`, `BISMUTH_SPARKLE_PUBLIC_KEY`, optional `BISMUTH_SPARKLE_BIN`, `BISMUTH_SPARKLE_ACCOUNT` (default `bismuth`, passed as `--account` to `generate_keys` and `generate_appcast`), test-only `BISMUTH_UPDATE_FEED_URL`.
- Info.plist key `BismuthReleaseBuild` (Bool) is written only into identity-signed builds; there `BISMUTH_UPDATE_FEED_URL` is ignored.
- Release repo `mburger89/Bismuth`; assets `Bismuth.dmg` and `Bismuth-<version>.dmg`, identical bytes; notes `docs/releases/<version>.md`.
- Nothing public without the typed `y` at `Publish v<version>? [y/N]`. Never force-push. Never `xctrace --launch`.
- Tests: temp dirs only, fake `codesign`/`xcrun`/`hdiutil`/`gh`/`spctl`/Sparkle tools on `PATH` (as Alloy's tests do); never the real Keychain, never the network, never the user's home or `/Applications`.
- Every `swift build`/`swift test` through a shared `lockf` build lock with `-j 4`, with at least 6 GB free.
- No private paths (`/Users/…`) or personal names in committed files. Commit trailers as in the brief.
- Bismuth never censors or steers model output (CLAUDE.md); nothing here adds prompt text.

## Review Focus

1. An update is installed while a reply is running → install runs Bismuth's normal quit shutdown first (`AppModel.shutdown()` through the existing termination gate), exactly as Quit would; never a second, different stop path. (Task 1 test `installNowWaitsForTheShutdown`.)
2. Dev builds (`swift run`, `swift test`, a bundle with the placeholder key or an http feed) never start Sparkle. (Task 1 tests ported from Alloy's `UpdateStartPolicy` tests.)
3. A release build ignores `BISMUTH_UPDATE_FEED_URL`. (Task 1 test `releaseBuildIgnoresTheFeedOverride`.)
4. A signed bundle with Sparkle passes `codesign --verify --strict --deep` and every nested Sparkle piece carries the runtime flag. (Task 1 bundle test, dry-run ad hoc; Task 3 real.)
5. Helpers under the hardened runtime (llama.framework library validation, MLX `default.metallib`) only fail when run → Task 3 runs both engines from the notarized app.

---

### Task 1: Sparkle in the app and the bundle (track `release-app`)

**Files:**
- Modify: `Package.swift` (Sparkle dependency, linked into BismuthKit; rpath so `Contents/Frameworks/Sparkle.framework` is found)
- Create: `Sources/BismuthKit/Update/{UpdateController,SparkleDriver,UpdateModel,UpdateBanner,ReleaseNotesFormat}.swift` (ports)
- Modify: `Sources/Bismuth/main.swift` (start the updater, app-menu item, install after shutdown), `Sources/BismuthKit/Settings/SettingsWindow.swift` (new last tab "Updates"), `Sources/BismuthKit/App/SidebarView.swift` (banner at the top)
- Modify: `Packaging/macOS/Info.plist`, `scripts/bundle-macos.sh`
- Test: `Tests/BismuthKitTests/UpdateTests.swift` (port), `Tests/BismuthCoreTests/BundleScriptTests.swift` (additions)

**Interfaces:**
- Produces: the same public types as Alloy (`UpdateDriving`, `UpdateStartPolicy.canStart(bundleURL:info:environment:)`, `UpdateFeedPolicy.override(info:environment:)`, `UpdateController`, `UpdateModel`, `SparkleDriver`), renamed `Alloy*` → `Bismuth*` where names carry the app.
- Produces for Task 2: `scripts/bundle-macos.sh` reads `BISMUTH_SPARKLE_PUBLIC_KEY`; with `BISMUTH_SIGN_IDENTITY` set and the key missing it exits non-zero with `error: BISMUTH_SPARKLE_PUBLIC_KEY is not set`. It writes `BismuthReleaseBuild = true` into identity-signed builds. `Sparkle.framework` lands in `Contents/Frameworks`. The SwiftPM artifact `.build/artifacts/sparkle/Sparkle/bin/{generate_appcast,generate_keys}` exists after `swift package resolve`.
- Info.plist values: `SUFeedURL` (the feed URL above), `SUEnableSystemProfiling` false, `SUEnableAutomaticChecks` true, `SUScheduledCheckInterval` 86400, `SUPublicEDKey` `REPLACE_AT_BUNDLE_TIME`.
- Accessibility ids: menu item `menu-check-updates` ("Check for Updates…"), Settings tab `settings.tab.updates`, banner `update-banner`.

- [ ] **Step 1:** Port `UpdateTests.swift` with Bismuth names; add `installNowWaitsForTheShutdown` (a fake driver records `installNow` only after a fake shutdown finished) and `releaseBuildIgnoresTheFeedOverride`. Run, see them fail to compile.
- [ ] **Step 2:** Add the dependency and port the Update sources; make the tests pass.
- [ ] **Step 3:** Wire menu, Settings tab, sidebar banner, and install-after-shutdown in `main.swift` through the existing `TerminationGate`/shutdown path. A `ModelsSettingsViewTests`-style view test for the Updates tab (checkbox, last check, button).
- [ ] **Step 4:** Bundle script: embed and sign Sparkle inside-out (Alloy's order: XPC services, Autoupdate, Updater.app, framework) before the helpers and app; key substitution or removal; `BismuthReleaseBuild`. Add BundleScriptTests: placeholder replaced, key removed when unset ad hoc, missing key with identity fails, `codesign --verify --strict --deep` passes on the ad hoc bundle, Sparkle present.
- [ ] **Step 5:** Run `swift test --filter 'UpdateTests|BundleScriptTests|SettingsView'` and a full `swift build`; run `scripts/bundle-macos.sh` ad hoc and launch nothing. Commit.

### Task 2: The release script and DMG (track `release-script`)

**Files:**
- Create: `scripts/release-macos.sh` (port; drop Alloy's HostBuild check), `Packaging/macOS/dmg/{make-background.sh,background.png,background@2x.png,background.tiff,layout.applescript}` (Bismuth art from `Packaging/icon-1024.png` if present, else the app icon; Alloy's layout)
- Create: `Tests/BismuthCoreTests/ReleaseScriptTests.swift` (port; drop the two HostBuild tests)
- Create: `docs/releases/0.1.0.md` (draft notes, plain words, what 0.1.0 does), `site/appcast.xml` only if the script needs a seed file (Alloy's behaviour decides)
- Modify: `README.md` (a short "Releasing" section: one-time setup, the command)

**Interfaces:**
- Consumes from Task 1: the bundle script env and failure message above, `Contents/Frameworks/Sparkle.framework`, the Sparkle tools path. Until Task 1 merges, tests use the fakes; do not edit `scripts/bundle-macos.sh` or `Package.swift`.
- Produces: `scripts/release-macos.sh <version> [--dry-run | --appcast-only]`, output `build/release/<version>/{Bismuth.dmg,Bismuth-<version>.dmg}`, feed `site/appcast.xml`.

- [ ] **Step 1:** Port the tests with Bismuth names and envs, including `appcastStepWritesSiteFeed` asserting `--account bismuth` reaches the fake `generate_appcast`, and a test that each of the three helpers and `llama.framework` are verified in the dry-run bundle. Run, see them fail.
- [ ] **Step 2:** Port the script and the DMG art; make the tests pass.
- [ ] **Step 3:** Draft `docs/releases/0.1.0.md` and the README section. Commit.

### Task 3: The real release (controller, after Tasks 1–2 merge into `feat/release`)

- [ ] **Step 1:** Check the notary profile (`xcrun notarytool history --keychain-profile alloy-notary`), create Bismuth's Sparkle key in the login Keychain (`generate_keys --account bismuth`), note the public key.
- [ ] **Step 2:** `scripts/release-macos.sh 0.1.0 --dry-run`; then merge `feat/release` into master (user authorised building it), publish the source with `tools/publish-public.sh`.
- [ ] **Step 3:** Real run; answer `N` at the prompt; install the notarized app from the DMG into a scratch folder with a quarantine attribute and a temp `BISMUTH_DATA_DIR`; check `spctl`, both engines reply with a small model, the CLI runs.
- [ ] **Step 4:** Ask the user; rerun and answer `y`; commit and publish `site/appcast.xml` and the site's download link (`https://github.com/mburger89/Bismuth/releases/latest/download/Bismuth.dmg`).
