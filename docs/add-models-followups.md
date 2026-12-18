# Adding models by hand: follow-ups

What adding models leaves out on purpose, what is known to be limited, and the measurement. Add what the hands-on pass (`docs/add-models-hands-on.md`) finds.

## Left out on purpose

- **Downloads.** Bismuth does not fetch models; use `hf`, LM Studio or Ollama.
- **Dropping a model on the window**, and adding a place from the phone.
- **A failed add still keeps the place.** An empty folder, an unsupported MLX folder or an unreadable GGUF stays in Settings › Models with its reason, so a drive that is unplugged, or a folder that is filled later, keeps working.
- **Removing the place of the chosen model** ends the choice once the reply that is running has finished: the next message says "Choose a model first." A running reply keeps its model to the end.

## Known limits

- **A link to a single GGUF file can't be picked** in the file dialog: it shows as "Alias" and is greyed out. A folder holding links works. This may need a change in MetalUI's file importer (allowing links whose target is an allowed type).
- **Settings › Models doesn't rescan while it is open.** Statuses refresh when the picker opens; a rescan when the tab appears would keep them current.
- **Two models with the same title look the same in the picker.** Show where an added model lives, or its source, when titles clash.
- **The offline line names a drive** ("the drive holding this model isn't connected") also when a folder was only renamed or moved.
- **Transcription models with a chat template** (for example MOSS-Transcribe) are listed as chat models. Nothing is filtered by name, on purpose.
- **A moved Hugging Face cache added by hand** lists MLX models under their commit hash and every old snapshot; `models--*` folders inside an added place are not read the way `scanHuggingFace` reads them.
- **Left-out GGUF headers are read again on every scan**, because only listed entries are cached. Cheap with the current cache; it grows with large folders of non-chat GGUF files.
- **Two Bismuth processes on one data folder** can overwrite each other's `model-locations.json`, as with the other stores.
- **A link to a broad folder** (`/`, `/Users`, `/Volumes`, the home folder or its standard folders, or a folder above the place) is skipped quietly. A link to a whole external drive is followed, and so is a place that is a whole drive: such a scan can be slow, and the picker waits for it.
- **Layout.** `Add…` sits alone in a tall row under "Added by you"; the dialog opens in Documents and doesn't remember the last folder. For the next UX pass.

## Not verified

- A real external drive unplugged and plugged back (a folder rename stood in for it).
- The `~` label of an added place inside the home folder, in the real app.
- An added model on the phone and through the local server, in the real apps (covered by tests only).

## Measurement

`ModelCatalog.scan()` over this Mac's built-in places (LM Studio, Hermes and Ollama on an external drive through links, the Hugging Face cache at home), release build, warm, five scans per run, before and after alternated four times, 2026-12-17. The Mac was busy with other sessions' builds (load average 100–400), so the ranges are wide.

| | Entries | Per scan |
|---|---|---|
| master (47fb0d4) | 8 | 7–14 ms |
| this branch | 15 | 21–45 ms |

The seven new entries are the GGUF chat models in the Hugging Face cache. The added time is reading their headers, the headers of GGUF files left out (image, video and embedding models), and following links. The scan runs off the main actor. In the real app, the picker showed its full list 0.1–0.23 s after the click with five added places.
