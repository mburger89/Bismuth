# Pictures in answers (short design)

Approved by the user 2026-12-11 ("1", then "With the option on setting for 2").

## Intent

The user asked a model to "show me an image of a cat". Bismuth cannot show a picture in a chat: MetalUI's Markdown draws `![alt](url)` as its alt text. The model went round in circles (searched, hit a captcha, a cookie banner, considered `curl`), restating the request each step. Letting answers show pictures fixes the task and the circling.

## Approaches

1. **Click to load (chosen as the default).** A web picture shows as a card with its alt text, host and a "Load image" button; nothing is fetched until the user clicks.
2. **Load automatically (chosen as an opt-in Settings switch, off by default).** Fetching a model-chosen address is a channel a prompt-injected page could use to send chat content out, so it is the user's explicit choice.
3. Local pictures only (the model downloads first). Not chosen as the main path; local pictures are shown directly as part of 1 (below).

## Design

- **What is a picture:** an image node in an assistant answer's Markdown (`![alt](url "title")`). Thinking blocks and tool output are unchanged.
- **Web pictures (`http`, `https`):** a card (alt text, or "Picture" when empty; the host; a "Load image" button). Clicking fetches and the picture replaces the card, fitted to the column width (max height 480 pt, aspect kept). Right-click: Copy Image, Save Image…, Open in Browser. A failed load shows the reason on the card with "Try again".
- **Settings › Permissions:** a switch "Load pictures in answers automatically", default off, beside the network switch. Note under it: "The model picks these addresses, so a web page it read could use one to send out what's in the chat." When on, web pictures load as the answer shows them, except while the network switch is off (a click still works: it is the user's own action).
- **Fetching rules (both ways):** an ephemeral session (no cookies, no cache shared with anything, not the hidden browser's data store); `http`/`https` only; refuse localhost, `.local`, private and link-local addresses and redirects to them (the same rule as the browser's R21 check); `Content-Type` must be `image/png`, `image/jpeg`, `image/gif`, `image/webp` or `image/heic`, and the bytes must decode as an image; at most 20 MB; 15 s timeout; no request headers beyond the defaults (no Referer).
- **A loaded picture stays:** saved under the chat's attachments folder (`BismuthPaths.attachmentsDirectory(chatID:)`), keyed by URL, so it shows after relaunch with no new fetch. Deleting the chat deletes it (existing attachment cleanup).
- **Local pictures** (`file://` URLs, absolute paths, `data:image/...` URLs): shown directly with no click and no network, only when the file is inside the readable folders (`Scopes.readable`, minus the deny list); otherwise the card says it is outside the folders Bismuth may read. Same type and size limits.
- **No prompt text:** the model is told nothing new (the CLAUDE.md rule; `NoContentSteeringTests` stays green).
- **Chats only:** the local model server's output is unchanged.

## Dependency: MetalUI

MetalUI's `MarkdownView` has no way for a host to draw an image node. Bismuth asks the MetalUI session for a hook (a host-supplied view per image node, at least for a paragraph that is only an image, with no cost when unset and streaming appends unchanged). Bismuth's part (card, loader, cache, setting) is built and tested on its own and wired to the hook when it lands. Until then nothing user-visible changes.

## Left to the builder

The loader's type names and file layout; the card's exact spacing (follow the tool card / `BlockChrome` look); how the URL-keyed file names are made (hash).
