# Shared notes between chats (design)

Status: approved by the user, 2026-12-19. Ported from Alloy's shared-knowledge design (Alloy `docs/superpowers/specs/2026-11-09-alloy-shared-knowledge-design.md`, the "already read" notes and the notes tools), adapted to Bismuth's local models.

## 1. Why

The user has seen one Bismuth chat re-read files another chat had already gone through. For a local model a read is expensive in a way it is not for a hosted one:

- **time:** every read is prefilled on the user's own GPU, and a big file can take many seconds;
- **context:** local contexts are small, so a re-read file crowds out the task.

A short summary another chat left costs a few dozen tokens. The feature lets chats reuse what other chats already learned about a file, so the model can skip a read or read only the part it needs.

A chat can't see another chat's conversation. "Sharing" here means Bismuth keeps a small shared store about files and tells the model what is in it.

## 2. Goals

1. **Notes tools.** The model can look up what Bismuth's chats know about a file, and save a short summary of a file it read.
2. **"Already read" lines.** When the user sends a message, Bismuth adds one short line for each relevant file another chat has read: which chat, when, whether it has changed since, and the summary if one exists.
3. **Guidance.** The system prompt says, in one or two lines, to check the notes before reading a file and to leave a summary after reading one the model will rely on.
4. **Measure it.** Bismuth counts reads of files a current note already covered, and shows the count, so the user can see whether models use the notes.

## 3. Non-goals

- **Stepping in at the read (user decision, 2026-12-19: approach A).** read_file always returns the file. Bismuth never swaps a file's text for a note. If the count (goal 4) shows small models ignore the notes, a later change may add that as a setting.
- **Summaries made by Bismuth.** Bismuth never spends GPU time writing summaries on its own. Summaries come only from the model's normal work.
- **A "get the text again" tool.** Alloy has one; Bismuth's own read_file already reads fresh from disk, with offset and limit.
- **Fork.** Alloy's session fork is not part of this.
- **The local model server and the terminal client's one-shot mode.** Requests to `/v1/chat/completions` don't use Bismuth's tools; nothing changes there.
- **The phone.** No wire change in this version (my call). The added lines are part of what the Mac sends to the model, and the phone shows the chat as it does today.

## 4. Anti-goals (failures even if it "works")

- **A model acting on stale knowledge.** Every read-index entry and summary is tied to the file's state when it was recorded. Once the file changes, Bismuth says it changed, and a stale summary is clearly marked stale. A stale answer is worse than a re-read.
- **Steering.** The guidance and every line Bismuth adds state facts about files and how to use the tools. Nothing tells the model what it may say. All new prompt text is added to `NoContentSteeringTests`' allowlist on purpose.
- **Clutter.** The lines are short and capped; the chip is quiet.
- **Silent behaviour.** The user can always see what was added to a message and what the model looked up or saved (as ordinary tool blocks).
- **A slower app.** Nothing here runs on the main actor except reading in-memory state. Lookups and stamp checks touch the disk off the main actor. No scanning of folders.

## 5. Constraints

- Bismuth's rules: no content steering (CLAUDE.md); the user's chats are private and never leave the Mac; MetalUI only, theme tokens, an accessibility identifier on every interactive view.
- Tests use temp dirs and never the real data directory, home folder, Keychain or zsh.
- Tool descriptions and the guidance must stay short: every word is prefilled on every request of every chat. Together they should add well under 150 tokens.
- **Permissions (my call, after the builder check).** A summary is partly a file's contents, so the notes follow read_file's rule. When read_file is allowed in a chat, the notes tools are offered without asking and the lines are added. When read_file is ruled "never", or the chat offers no tools, there are no notes tools, no lines and no guidance in that chat. They are registry tools that go through `PermissionPolicy`, not chat tools like `task_update`.
- **Web-touched summaries stay in their own chat (user decision, 2026-12-19).** A summary saved by a chat that was tainted (it had read web or outside-MCP content) at the moment of writing is marked tainted in the store. Tainted summaries are shown only to the chat that wrote them: never in another chat's lines, `notes_lookup` results or covered-read count. Summaries other chats see therefore come only from chats that never saw outside content, so reading them never taints a chat, and the existing ask-before-changes protection is unchanged. A chat that becomes tainted later does not change summaries it wrote before.
- **Local data.** Notes lines and `notes_lookup` results count as local data read, the same as a read_file result, for the existing ask-before-sending-out rule.

## 6. Approaches

- **A. The model decides (chosen by the user).** Bismuth shows what other chats know; read_file is unchanged. Safe: the model never misses detail it needed. The saving depends on the model following the guidance, which goal 4 measures.
- **B. Bismuth steps in at the read.** read_file on a file with a current note returns the note first and the text only when asked again. Saves context every time, but a model may act on a summary when it needed the exact lines. Rejected for now; revisit with the count.

## 7. How it works

### 7.1 The read index

When a `read_file` call in any chat succeeds, Bismuth records: the resolved path, the line range read (offset, limit, and whether it was the whole file), the chat, the time, and the file's stamp. The stamp is the same size-and-modification-time check `RepeatRead.Stamp` already uses (reuse it; add the inode if it is cheap).

Bismuth keeps no copy of file contents.

An entry is **current** when the file's stamp now equals the recorded stamp, **changed** otherwise.

### 7.2 Summaries

`notes_write` records a summary for a path, but only of a file this chat has read and that is unchanged since that read (my call, after the builder check). If this chat never read the file, or the file changed since its last read (for example the model edited it with run_shell), the write is refused with one line saying so, and nothing is saved. This keeps a summary from describing text the file no longer holds. The summary records: the text (capped at 1,000 characters; longer text is cut and the result says so), the chat that wrote it, the time, and the file's stamp at that moment. A path can hold several summaries from different chats; a chat writing again for the same path replaces its own earlier summary.

A summary is **current** when the file is unchanged since it was written, **stale** otherwise. Stale summaries are kept and shown as stale, and removed 30 days after they went stale (builder may tune).

### 7.3 The tools

- **`notes_lookup(path)`.** Returns, for the file: which chats read it, when and which part, current or changed; and every summary, each marked current or stale. The chat's own reads and summaries are included. A path no chat has read returns a one-line "no notes". The path goes through `PathScope` like read_file's does; a path outside the chat's scopes is refused the same way.
- **`notes_write(path, text)`.** Saves the summary and returns one line confirming it. The file must exist and be inside the chat's scopes.

Exact descriptions are the builder's call, short and factual.

### 7.4 "Already read" lines on the user's message

**When:** as the user's message is sent to the model. Bismuth picks files that:
- (a) the message names: a path in its text, or an attached file; or
- (b) this chat read since its last compaction.

and that hold a **current summary written by another chat** (my call, after the builder check). A file another chat only read, with no summary, gets no line: without a summary the line gives the model nothing it could use instead of reading. Files only this chat has touched are never noted.

Paths are found only in the message text. Bismuth attaches only images, copied under the chat's attachments folder, so attachments never match.

**Told once per chat:** a file is noted to a chat once, and again only when its state or its summaries change. That state is kept per chat and persisted. It starts over when the chat is compacted (my call): the message that carried the line may have been compacted away.

**Content:** one line per file, for example:

```
Sources/Notes.swift: read in "refactor" chat at 14:02, unchanged since. Summary: <current summary>
Sources/Old.swift: read in "refactor" chat at 14:02, changed since. Summary (stale): <summary>
```

The chat is named by its title. Up to 8 files and under 2,000 characters in total; the rest are dropped, newest reads first. The lines go in one clearly separated block after the message text, with a one-line heading that says these are notes from other chats (wording is the builder's, allowlisted). Never any file text.

**UI:** a small chip under the user's message ("notes: 3 files") that expands to show exactly the block that was added. It is stored with the message, so reopening the chat shows the same thing.

### 7.5 Guidance

One or two lines in the system prompt, only when the setting is on, for example: "Bismuth keeps notes about files that chats have read. Before reading a file, check notes_lookup; after reading a file you'll rely on, save a short summary with notes_write. Stale notes are hints only." The builder may shorten it. Allowlisted in `NoContentSteeringTests`.

### 7.6 Counting re-reads

A **covered read** is a read_file of a file that, at that moment, had a current summary written by another chat (my call, after the builder check). A summary covers any line range of the file. Another chat's plain read does not cover anything, since Bismuth has no tool that serves its text instead.

Counts per chat and in total. Shown in the chat's details next to its other figures (builder picks the place), as "Notes used: N lookups · reads a note covered: M". Never a warning.

### 7.7 Storage and lifetime

- One store for the whole Mac, in Bismuth's data directory, surviving restarts. Every entry is checked against the disk before it is shown as current.
- **Deleting a chat (my call):** removes its read-index entries and the summaries it wrote. Summaries are model-written text from that chat, and the user expects a deleted chat to be gone.
- Size: entries for files that no longer exist are dropped when looked up; the store is pruned of entries older than 30 days.

### 7.8 Setting

**"Share notes between chats"** in Settings, on by default. Off: no notes tools in the tool list, no lines, no guidance, no recording. Turning it off keeps the store; a "Clear notes" button next to it empties it.

## 8. Order

My call: after the model-quality batch and next-step suggestions, in the user's existing order (effort levels, work-folder awareness, Files panel), shared notes goes after work-folder awareness, because both touch what the model is told about files. The user can move it.

## 9. Left to the builder

- Tool names if `notes_lookup`/`notes_write` clash with anything; descriptions and guidance wording (short, factual, allowlisted).
- The store's file format.
- How paths in the message text are found (a conservative match on paths that resolve inside the chat's scopes).
- Where the count shows in the chat's details.
- How the chip looks, within the theme.
