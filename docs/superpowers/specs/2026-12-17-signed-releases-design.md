# Signed releases and auto-updates (design)

Approved by the user 2026-12-17 ("Can we sign this like alloy" → "Full, like Alloy" → design approved).

## Intent

Ship Bismuth the way Alloy ships: a Developer ID signed, notarized app in a notarized DMG, published as a GitHub
release on the public repo, and copies already installed update themselves through Sparkle.

## Goals

- `scripts/release-macos.sh <version>` cuts a release locally: bundle, sign every piece of code inside-out (hardened
  runtime, secure timestamp), notarize and staple the app, build, sign, notarize and staple `Bismuth.dmg`, verify with
  `spctl` (including the app inside the finished DMG), then ask `Publish v<version>? [y/N]` before anything public.
- On yes: a GitHub release `v<version>` on `mburger89/Bismuth` with `Bismuth.dmg` and `Bismuth-<version>.dmg`, then a
  Sparkle feed `site/appcast.xml`, served at `https://mburger89.github.io/Bismuth/appcast.xml`.
- In the app: Sparkle 2.10.1 (Alloy's exact pin), an update banner, "Check for Updates…" in the app menu, an Updates
  section in Settings, release notes shown from Markdown. Installing an update runs Bismuth's normal quit shutdown first.
- First version 0.1.0 (Info.plist already says so), notes in `docs/releases/0.1.0.md`.

## Non-goals

- No App Store, no sandbox, no delta updates, no beta channel.
- No change to how the public repo is published (`tools/publish-public.sh` stays the only route).

## Anti-goals

- A shipped app whose feed or key can be changed from its environment.
- Sharing Alloy's update-signing key: Bismuth gets its own EdDSA key (Keychain account `bismuth`).
- Anything public happening without the explicit `y` at the prompt.

## Approach

Port Alloy's working pipeline (`scripts/release-macos.sh`, `scripts/bundle-macos.sh` Sparkle parts,
`Packaging/macOS/dmg/`, `Sources/AlloyKit/Update/*`, their tests) and adapt names, paths and the three Bismuth helpers.
Alternatives (a hand-rolled updater, GitHub-release-only updates without Sparkle) were dropped: Alloy's path is proven
with this exact certificate and notary profile.

## Decided

- Notary profile: reuse the existing `alloy-notary` keychain profile (it belongs to the Apple account, not the app).
- Feed on the existing Pages site (`site/`, deployed by `.github/workflows/pages.yml` on `site/**`).
- Real-build check before publishing: install the notarized build on this Mac and see both engine helpers start and
  reply, since a hardened-runtime problem in a helper only shows when it runs.
- The site's "Not released yet" line changes to a download link only after the release is public.
