# Bismuth

Private AI chat with models that run on your Mac. Use any model you choose, with no account and no cloud service. Chats with Claude and Codex are an extra that is off until you switch it on; those chats leave your Mac.

**Status: version 0.3.2 is out**, a safety update that also fixes slow replies with tools on. Version 0.3.0 brought the new look, the Claude and Codex chats, faster replies with MTP and DFlash 2, and chats kept on disk. Site: https://mburger89.github.io/Bismuth/ . Licence: MIT.

Bismuth is a native macOS app (Swift, on MetalUI) that runs GGUF models you already have from LM Studio and Ollama. It has
tools with permission levels, web browsing, MCP servers, image input, long-chat summaries, a local OpenAI-compatible
server for other apps, and a terminal client.

**The window.** Chats look like Messages: your messages are bubbles on the right, replies on the left. The chat list is grouped into **Needs you**, **Working** and **Idle**. Many buttons are icons; point at one to see what it does. The ring in the message box shows how full the context is, and pointing at it also shows the speed of the last reply and the memory the model takes. A message you send while a reply runs waits at the end of the chat, where you can edit, steer or remove it. The see-through Glass look is off unless you turn it on in Settings › Appearance.

Models in LM Studio, Ollama, Hermes and the Hugging Face cache are found by themselves. To use a model somewhere else, choose Add model… at the bottom of the model picker (or the plus button in Settings › Models) and pick GGUF files, an MLX model folder, or a folder of models. Bismuth only remembers where they are; it never copies, moves or deletes them.

**Pictures and MLX models.** These MLX model families can see pictures: Qwen2-VL, Qwen2.5-VL, Qwen3-VL, Qwen3.5 and Qwen3.8 (with the mixture-of-experts versions of Qwen3.5 and Qwen3.8) and Gemma 3. Gemma 4 and the Qwen3-VL mixture-of-experts model are not on the list: its MLX library code reads a prompt with a picture in one pass and works out scores for every position, which can run the helper out of memory on a long chat, so Gemma 4 folders run as text-only models, and so do Qwen3-VL mixture-of-experts folders (the same library behaviour). GGUF versions of Gemma 4 can see pictures only where the picture code of the llama.cpp engine supports it today; that has not been tried on real files here. Bismuth decides from the model's files, so a conversion that kept the settings but dropped the picture weights counts as text-only. Only Qwen3.5 (4B and 2B, 4-bit) has been tried on real model files. The others were checked with the picture code of the MLX library but not with a model, so treat them as untested. Mistral 3, Pixtral, PaliGemma and Idefics3 stay text-only in MLX. A Qwen picture costs about 1,030 to 1,280 tokens, and the MLX helper has no prompt cache, so every picture in the chat is read again on every reply: pictures eat context and slow each reply down. Chats with pictures that are switched to a model that cannot see send the text read from the pictures instead.

**Faster replies with MTP.** Some models carry a small extra layer that guesses the next few tokens, which the model then checks all at once, so the same reply arrives sooner. Bismuth uses it for Qwen3.5, Qwen3.6 and Qwen3.8 GGUF files that kept the layer (not every conversion does), and for Qwen4 GGUF files with their `mtp-*.gguf` in the same folder. It turns itself on when it fits in memory beside the model at your context length, and it never shortens the context to make room. To turn it off for one model, use **Faster replies (MTP)** in that model’s settings, then choose the model again. On the one Mac it was measured on (M6, 32 GB), code and thinking came out between about 1.4 and 2.2 times as fast, ordinary prose only about 1.1 to 1.5 times, and reading a long prompt took a little longer. A reply can differ from one made without it: where the model finds two words almost equally likely, or where a word sits right at the edge of what the sampling settings allow, one run may write a different word, and go on differently from there. MLX models don't use it.

**Even faster with DFlash 2.** For Qwen3.8 27B GGUF models there is one more switch, off by default, under **Faster replies (MTP)** in the model's settings. **Get it** downloads a small drafter model (1.1 GB, Apache 2.0, from its makers on Hugging Face) into Bismuth's own folder; it then guesses the next few tokens instead of MTP, and the model checks them as before. On the same Mac it was faster than MTP in English and code (about 26 % over seven English texts) and slower in some languages, such as German, Japanese and Chinese. It uses about 2 GB more memory, is used only when it fits at your context length, and needs **Faster replies** on. If it can't be used, replies go on with MTP and the settings say why. **Delete file** removes the drafter again.

**Chats kept on disk.** With GGUF models, Bismuth keeps what the model has read of each chat, so going back to it, even after a restart, can start faster. This takes up to 5 GB and is left out of Time Machine. Deleting a chat deletes what was kept for it alone. It is on unless you turn off **Keep read chats on disk** in Settings › Models, which deletes everything kept. MLX models don't use it.

**Videos.** Drop, paste or pick a video the way you would a picture. Any file macOS can open works: mp4, m4v, mov, qt, 3gp, avi, mpg and mpeg. Bismuth pulls frames from the file itself, so nothing is installed and the file is read where it is, never copied, changed or uploaded. The model sees frames with their times, not the sound: it can tell you what happens when, but not what is said. How many frames go depends on the context length: they may use up to a quarter of it, which is about 8 frames in a short context and 17 or more in a long one, picked at the scene changes first and then spread over the rest. A model that can see can also look closer at one part of a video with the `watch_video` tool, which gives it up to 16 more frames for a start and end time you or the model choose; the original file has to be where it was. On Qwen vision models two neighbouring frames cost about as much as one picture, so a video is cheaper than the same frames as pictures. On MLX, when a picture comes after a video in the same request, each moment goes as one frame instead of two (same cost, less detail). A model that cannot see gets a short text line instead. Not working yet: sound, WebM and MKV files, and videos sent from the phone app (the phone shows a chat with a video as a chat with a picture).

**Chats with Claude and Codex.** If you use Claude Code or Codex, you can chat with them in Bismuth too. Bismuth runs the program you installed and signed in to, on your own account, and never reads or stores your login. It is off until you turn on **Use Claude and Codex** in Settings › Claude and Codex. That page also shows whether each program is installed and signed in, with the command to run in Terminal if not (`brew install --cask claude-code` then `claude auth login`, or `brew install --cask codex` then `codex login`). Installed programs then appear in the model picker under **Online, on your account**.

These chats are not local: your messages and pictures go to Anthropic or OpenAI, or to another service if you set one up in Claude Code or Codex. They are marked with a cloud in the model picker, the title bar and the chat list; pointing at it says **Leaves this Mac**. A chat stays with whoever it started with: in a chat with local models, Claude or Codex, choosing one of the other two starts a new chat (only a chat you haven't sent anything in just changes over). Chats with local models are not sent to any of them.

In Bismuth, Claude and Codex can answer and, while **Let them search the web** is on, search and read the web. They can't run commands or open or change files on your Mac, and Bismuth's own tools and your MCP servers aren't offered to them. If one starts a tool that isn't allowed, the reply is stopped; a file edit that Codex tries is refused. Neither can watch videos. If an update of Codex means it can no longer be limited like this, Bismuth doesn't start it and says so.

Your Claude or Codex plan has usage limits. In these chats the ring shows the limit closest to full, and pointing at it lists each one with when it starts again. Settings lists them too. When a limit is reached, the chat and its row in the list say so. Bismuth gets the figures only from the installed program, and shows none if the program reports none. Asking Claude for them needs Claude Code 2.1.358 or later.

Claude Code and Codex keep their own copy of these chats in their own history, so deleting a chat in Bismuth doesn't delete theirs. If you have personal notes for Codex in `~/.codex/AGENTS.md` (or `AGENTS.override.md`), Codex sends them with these chats too; Bismuth can't turn that off, and Settings says when the file is there. Switching **Use Claude and Codex** off stops their replies and programs, and Bismuth no longer looks for them; the chats stay readable.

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
- `BismuthAgents`: starts and talks to Claude Code and Codex. `BismuthFakeAgent`: scripted stand-in for tests.
- `BismuthKit` / `Bismuth`: MetalUI views and the app.
- `bismuth-bench`: benchmarks.
