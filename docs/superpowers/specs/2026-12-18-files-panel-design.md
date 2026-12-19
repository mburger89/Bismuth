# Files panel — design

User request 2026-12-18: "Can we add a file viewer to this app?" — to "look at the artifacts the model makes, or
resources it pulls in". The user picked approach A: a Files panel beside the chat.

## Intent

When the model works, what it makes (scripts, documents, pictures, data in the chat's work folder) and what it pulls in
(files it reads, pages it opens) only show as paths and text inside tool steps. After a long run the user can't easily
find or look at any of it. The panel makes everything a chat touched findable in one place and viewable without leaving
the app.

## Goals

- A right-hand **Files** pane per chat, shown or hidden with a toolbar button and a shortcut (⌥⌘F), resizable, its
  open/closed state and width remembered per window.
- Two sections:
  - **Made** — the chat's work folder, newest first, folders expandable. Files new or changed during the current reply
    carry a small "new" / "changed" mark until the next message.
  - **Pulled in** — every file the model read (`read_file`, `list_directory` results are not files and are left out) and
    every page it opened (`web_open`, `web_read`, `web_follow`; a `web_search` results page is listed as the search),
    in the order first used, each with the step number(s) that used it.
- Selecting an item shows it in the lower part of the pane (list above, viewer below, split draggable):
  - code and plain text: MetalUI's code view, read-only, with syntax colouring for the languages it already knows;
  - Markdown: rendered (the chat's Markdown renderer), with a "Source" toggle;
  - pictures: the image, fit to the pane, click for full size (as answer pictures do);
  - PDF and HTML files: through WebKit in a hosted native view;
  - a page the model read: the text Bismuth gave the model (reader text), with the page's title and address and an
    "Open in Browser" button — not a live reload of the page;
  - anything else: name, size, kind and **Quick Look** / **Open With…** / **Show in Finder** buttons.
- A path or address in a tool step is clickable and selects that item in the panel (opening the panel if closed):
  the paths and addresses a tool was given (`read_file`'s path, the web tools' addresses), and paths inside shell
  commands and results that name an item already in one of the two lists. Anything else stays plain text — the panel
  never opens a path that isn't in its lists.
- Files read from outside the work folder show their content as it is now, with "changed since step N" when the file's
  change time is later than that step's finish time.

## Non-goals

- No editing in the viewer (read-only; "Open With…" hands off to another app).
- No phone or terminal version in this design (a later step can send the lists over the wire).
- No new tools for the model and no change to what the model sees.
- No search across files.

## Anti-goals

- The chat must not get slower: typing, streaming and scrolling the transcript keep today's budgets
  (`ComposerKeystrokeCostTests` 47; no dropped frames while a reply streams with the panel open).
- Nothing leaves the Mac; the panel never fetches a page again on its own.

## Constraints

- MetalUI: native view hosting (WebKit for PDF/HTML), `SplitView`, `CodeView`, `Image` exist. Any gap goes to the
  MetalUI session, not worked around.
- HTML and PDF in WebKit load nothing from the network and run no scripts by default, and file access is limited to
  the file's own folder. A **Load remote content** button per file allows network loads for that file, as web pictures
  in answers load only on a click today.
- Cost: the work-folder listing walks at most 5,000 entries (same cap as the work-folder-awareness design) and runs off
  the main thread; refreshed after steps that can change the folder (`run_shell`, MCP tools) and when the panel opens.
  The code view opens files up to 10 MB; larger text files offer Quick Look. Pictures decode off the main thread at
  pane size.
- "Pulled in" is built from the chat's own tool blocks (already saved), so it survives relaunch and compaction without
  new storage. Reader text for pages comes from the saved tool result.
- Tests use temp dirs and the fake engine; never the user's home folder.

## Approaches

- **A. Files panel beside the chat** — chosen: one place for everything a chat touched, findable after long runs.
- B. An "Open" button on each tool step with a viewer window — cheaper, but no list; old files mean scrolling.
- C. A list that hands files to macOS (Quick Look, Finder) — least work, but leaves the app and doesn't cover pages.

## Calls made in this design (the user can overrule)

- Order: builds after work-folder awareness and reuses its folder scanner and before/after snapshot (so "Made" leaves
  out hidden files and doesn't follow links, like the model's list).
- "Changed since step N" compares the file's change time with the step's finish time (no new saved fields; misses
  edits that keep an old change time).
- Clickable paths: tool arguments plus shell paths that match a listed item; nothing outside the lists opens.
- WebKit: no network, no scripts by default; "Load remote content" per file.

- Read-only, no editing.
- Pages show the reader text the model got, not a live page.
- Files outside the work folder show current content with a "changed since" note, not a snapshot from read time.
- Shortcut ⌥⌘F; per-window open/closed state and width.
- Phone and terminal later.

## Left to the builder

The panel's exact layout and empty states, how list items look, the WebKit host details, how "new"/"changed" are
computed (likely the same before/after snapshot the work-folder-awareness design takes around `run_shell`), and tests.
