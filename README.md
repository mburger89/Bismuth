# Bismuth

Private AI chat that runs entirely on your Mac. Use any model you choose, with no account and no cloud service.

**Status: in development, not released yet.** Site: https://mburger89.github.io/Bismuth/ . Licence: MIT.

Bismuth is a native macOS app (Swift, on MetalUI) that runs GGUF models you already have from LM Studio and Ollama. It has
tools with permission levels, web browsing, MCP servers, image input, long-chat summaries, a local OpenAI-compatible
server for other apps, and a terminal client.

Models in LM Studio, Ollama, Hermes and the Hugging Face cache are found by themselves. To use a model somewhere else, choose Add model… at the bottom of the model picker (or Add… in Settings › Models) and pick GGUF files, an MLX model folder, or a folder of models. Bismuth only remembers where they are; it never copies, moves or deletes them.

## For developers

A native macOS chat app for local LLMs, built on MetalUI. Models run in a separate `bismuth-engine` process
(llama.cpp); the UI process never links llama.

- Spec: `docs/superpowers/specs/2026-12-07-bismuth-design.md`
- Stage 1 plan: `docs/superpowers/plans/2026-12-07-stage-1-chat-on-gguf.md`
- Bismuth never censors or steers what a model says: any model you pick runs as it is, and `NoContentSteeringTests` guards it.

## Releasing

One-time setup on the release Mac:

- Install a Developer ID Application certificate in the login Keychain.
- Store notarisation credentials: `xcrun notarytool store-credentials <profile-name>`.
- Create the Sparkle signing key: `.build/artifacts/sparkle/Sparkle/bin/generate_keys --account bismuth` (run `swift package resolve` first). It prints the public key.

Then, from a clean `master` that is pushed and published (`tools/publish-public.sh`), with `docs/releases/<version>.md` written:

    export BISMUTH_SIGN_IDENTITY="Developer ID Application: ..."
    export BISMUTH_NOTARY_PROFILE=<profile-name>
    export BISMUTH_SPARKLE_PUBLIC_KEY=<public key from generate_keys>
    scripts/release-macos.sh 0.1.0 --dry-run    # ad hoc, publishes nothing
    scripts/release-macos.sh 0.1.0              # signs, notarises, asks "Publish v0.1.0? [y/N]"

The script writes `build/release/<version>/Bismuth.dmg` and `Bismuth-<version>.dmg`, creates the GitHub Release on `mburger89/Bismuth`, and updates `site/appcast.xml` (commit and publish the site afterwards). If only the appcast step failed, rerun with `--appcast-only`.

## Build

Requires macOS 14, Swift 6.1 and a sibling checkout of MetalUI at `../MetalUI`.

    swift build
    swift test
    swiftlint lint --strict

## Layout

- `BismuthCore`: shared types, wire protocol, models, chat storage (no UI, no llama).
- `BismuthEngine` / `bismuth-engine`: llama.cpp runtime and the engine process.
- `BismuthFakeEngine`: scripted engine for tests.
- `BismuthKit` / `Bismuth`: MetalUI views and the app.
- `bismuth-bench`: benchmarks.
