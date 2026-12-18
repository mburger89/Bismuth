# Adding models by hand: design

Approved 2026-12-17.

## Why

Bismuth only lists models it finds in four places (LM Studio, Hermes, Ollama, the Hugging Face cache), and in the Hugging Face cache only MLX models. A model anywhere else, and every GGUF in the Hugging Face cache, can't be used. `ModelCatalog` already scans extra folders, but nothing in the app sets any.

## What it does

1. **GGUF models in the Hugging Face cache are listed**, one entry per file of the current snapshot, when the header reads and has a chat template. Image, video and embedding files there stay out.
2. **Add model…** at the bottom of the model picker, and in Settings › Models. It takes GGUF files, an MLX model folder, or a folder of models; several at once. Nothing is copied, moved or written: Bismuth remembers the place.
3. **Settings › Models** lists the places Bismuth searches by itself and the places the user added, each with a status line, and **Remove**, which only forgets the place. Files are never deleted.
4. **A reason when something can't be used.** Never based on the model's name or content.
5. **Linked files and folders work.** A linked file is measured by its target; linked folders are followed, once each.

Added models are ordinary catalogue entries, so the phone and the local server list them with no further work.

## Rules

- Added places are scanned again whenever the picker opens, as the built-in ones are.
- Inside an added **folder**, a GGUF with an unreadable header or no chat template is left out and counted in the status line. A **file** added directly is always listed if its header reads (a model without a chat template gets the existing ChatML fallback).
- Adding any part of a split model adds the first part. An `mmproj` file is refused with an explanation.
- The same file is listed once: an added entry whose real path a built-in place already lists is dropped (its status still counts it).
- `/`, `/Users`, `/Volumes` and the home folder itself are refused as too broad.
- A missing place stays in the list. Its models show as offline, because an unplugged drive and a deleted file look the same.
- Removing the place of the loaded model does not stop a reply.

## Approaches considered

- **Add button plus the Hugging Face fix (chosen).**
- Only the button: every Hugging Face model would have to be added by hand.
- Scan the whole Mac: slow, and it would pick up image and video model files.

## Not included

Downloading models in the app; dropping a model on the window; adding a place from the phone.
