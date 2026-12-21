# Bismuth

Private AI chat that runs entirely on your Mac. Use any model you choose, with no account and no cloud service.

**Status: in development, not released yet.** Site: https://mburger89.github.io/Bismuth/ . Licence: MIT.

Bismuth is a native macOS app (Swift, on MetalUI) that runs GGUF models you already have from LM Studio and Ollama. It has
tools with permission levels, web browsing, MCP servers, image input, long-chat summaries, a local OpenAI-compatible
server for other apps, and a terminal client.

Models in LM Studio, Ollama, Hermes and the Hugging Face cache are found by themselves. To use a model somewhere else, choose Add model… at the bottom of the model picker (or Add… in Settings › Models) and pick GGUF files, an MLX model folder, or a folder of models. Bismuth only remembers where they are; it never copies, moves or deletes them.

**Pictures and MLX models.** These MLX model families can see pictures: Qwen2-VL, Qwen2.5-VL, Qwen3-VL, Qwen3.5 and Qwen3.8 (with the mixture-of-experts versions of Qwen3.5 and Qwen3.8) and Gemma 3. Gemma 4 and the Qwen3-VL mixture-of-experts model are not on the list: its MLX library code reads a prompt with a picture in one pass and works out scores for every position, which can run the helper out of memory on a long chat, so Gemma 4 folders run as text-only models, and so do Qwen3-VL mixture-of-experts folders (the same library behaviour). GGUF versions of Gemma 4 can see pictures only where the picture code of the llama.cpp engine supports it today; that has not been tried on real files here. Bismuth decides from the model's files, so a conversion that kept the settings but dropped the picture weights counts as text-only. Only Qwen3.5 (4B and 2B, 4-bit) has been tried on real model files. The others were checked with the picture code of the MLX library but not with a model, so treat them as untested. Mistral 3, Pixtral, PaliGemma and Idefics3 stay text-only in MLX. A Qwen picture costs about 1,030 to 1,280 tokens, and the MLX helper has no prompt cache, so every picture in the chat is read again on every reply: pictures eat context and slow each reply down. Chats with pictures that are switched to a model that cannot see send the text read from the pictures instead.

**Videos.** Drop, paste or pick a video the way you would a picture. Any file macOS can open works: mp4, m4v, mov, qt, 3gp, avi, mpg and mpeg. Bismuth pulls frames from the file itself, so nothing is installed and the file is read where it is, never copied, changed or uploaded. The model sees frames with their times, not the sound: it can tell you what happens when, but not what is said. How many frames go depends on the context length: they may use up to a quarter of it, which is about 8 frames in a short context and 17 or more in a long one, picked at the scene changes first and then spread over the rest. A model that can see can also look closer at one part of a video with the `watch_video` tool, which gives it up to 16 more frames for a start and end time you or the model choose; the original file has to be where it was. On Qwen vision models two neighbouring frames cost about as much as one picture, so a video is cheaper than the same frames as pictures. On MLX, when a picture comes after a video in the same request, each moment goes as one frame instead of two (same cost, less detail). A model that cannot see gets a short text line instead. Not working yet: sound, WebM and MKV files, and videos sent from the phone app (the phone shows a chat with a video as a chat with a picture).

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

A few tests have time limits and can miss them when every test starts at once. With Swift 6.4, `swift test --experimental-maximum-parallelization-width 12` runs at most 12 at a time.

## Layout

- `BismuthCore`: shared types, wire protocol, models, chat storage (no UI, no llama).
- `BismuthEngine` / `bismuth-engine`: llama.cpp runtime and the engine process.
- `BismuthFakeEngine`: scripted engine for tests.
- `BismuthKit` / `Bismuth`: MetalUI views and the app.
- `bismuth-bench`: benchmarks.
