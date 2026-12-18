# Bismuth

Private AI chat that runs entirely on your Mac. Use any model you choose; nothing leaves the machine.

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
