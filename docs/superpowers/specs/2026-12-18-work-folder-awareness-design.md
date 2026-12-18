# The model knows what's in its work folder

Short design, approved 2026-12-18. The user chose both parts.

## Why

The model loses track of the files in its chat's work folder (after compaction, or many steps into a run) and fetches or
writes the same file again. The user wants it to know what is there, so it doesn't make duplicates.

## Today

Each chat has a work folder (`Work/<chatID>`); `run_shell` runs there. The model only learns its contents by calling
`list_directory` or `ls`. Bismuth has no write or download tool of its own; files are made through `run_shell`.

## What changes

1. **File list on the task card.** The card gets a line "Files in your work folder:" followed by entries
   `name (size)`, newest first, folders ending in `/`, up to 40 entries, then "(+N more)". Subfolders are listed as paths
   relative to the work folder (e.g. `data/input.csv`). Hidden files (starting with `.`) are left out. An empty or
   missing folder adds no line. The list is refreshed after any step that ran a tool that can change the folder
   (`run_shell`, MCP tools), and when the card is rendered for a new prompt; it survives compaction because the card does.
2. **Duplicate note on shell results.** Bismuth notes the folder's files (path, size, change time) before a `run_shell`
   call. After it, every new or changed file whose size matches another file is compared by content (SHA-256, files up
   to 256 MB). A match adds a line to the tool result:
   `[Bismuth: logo-2.png is identical to logo.png.]` One line per duplicate, at most 5, then "(+N more identical files)".
   The note states a fact only.

## Approaches

- Both (chosen by the user): the list prevents most duplicates up front; the note catches the rest when they happen.
- List only: misses duplicates made within one long step chain before the list refreshes.
- Note only: the model still re-fetches files it forgot, then gets told afterwards.

## Constraints

- No-steering rule: both texts are facts about files, added to `NoContentSteeringTests`' allowlist on purpose. No
  instruction like "don't download again".
- Cost: scanning the folder must stay cheap — walk at most 5,000 entries and stop; skip hashing when sizes differ. The
  snapshot and compare run off the main thread.
- Token cost: the list is capped (40 entries) so a busy folder adds a few hundred tokens at most.
- The user's chats are private; nothing here leaves the Mac.

## Left to the builder

- Size formatting (reuse the app's existing byte formatter).
- Where on the card the line sits (after "Tools in use").
