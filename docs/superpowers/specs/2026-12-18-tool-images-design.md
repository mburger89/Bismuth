# Pictures the model reads, shown in the chat

Approved 2026-12-18 (short design).

## Why

When the model reads an image, the user wants to see it right there in the chat, under the step that read it, and to be
able to hide it when pictures take up too much room.

## Today

- Tool steps that hand the model a picture (web page snapshots, MCP tools that return images) already show it as a
  thumbnail (240 pt wide) under the step; a click opens it full size.
- `read_file` on an image file returns "Binary file, N bytes. Not shown." — the model can't see local image files.
- No picture can be hidden.

## What changes

1. **`read_file` on an image file** (the same types the composer accepts) gives the model the picture through the path
   MCP images already use (`ToolOutput.imageForModel`, saved in the chat's snapshot store), so the step shows it below
   like any tool picture. A model that can't see images gets the recognised text instead, as attached images do. The
   step's title reads "Read <file name>" as today.
2. **Per-picture Hide.** Every tool picture has a small `Hide` control; hidden, it collapses to one line
   `Image hidden · Show`. The choice is remembered per picture with the chat.
3. **Setting:** "Start new chats with pictures from tools hidden" (off by default). New chats start with every tool
   picture hidden; each can still be shown one by one.
4. The phone shows the same: tool pictures under their step, with Hide/Show per picture.

## Approaches

- Per picture (chosen by the user) — clear, handles the one that's in the way.
- One switch for the whole chat — rejected: hides pictures the user wants to keep in view.

## Constraints

- No text added to the model's prompt beyond what an image result already carries (`NoContentSteeringTests` unchanged).
- Pictures decode off the main thread as snapshot thumbnails do today; hiding one must not re-render the transcript.

## Left to the builder

- Exact look of the Hide control and the hidden row; where the per-picture choice is stored (the tool block record is
  the natural place).
- Image size limits for `read_file` (reuse the attachment intake limits).
