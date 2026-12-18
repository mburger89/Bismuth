# Adding models by hand: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development. Steps use checkbox syntax.

**Goal:** Let the user add models Bismuth doesn't find by itself, and list the GGUF models in the Hugging Face cache.

**Architecture:** `ModelCatalog.scan(added:)` scans built-in and added places and reports a status per added place. `AppModel` owns the added places (saved in `model-locations.json`) and serializes scans. The picker and a new Settings tab are views over that state. The types in `ModelLocation.swift`, the stored properties on `AppModel` and the stubs in `AppModel+Models.swift` are already committed, so tracks A, B and C run in parallel in their own worktrees and merge into `feat/add-models`.

**Spec:** docs/superpowers/specs/2026-12-17-add-models-design.md

## Global constraints

- Never write, move or delete a model file or anything in another app's model folder.
- Nothing is refused because of a model's name or content.
- Tests use temp folders and `MemorySecretStore` only; never the real home folder, Keychain, or Application Support.
- User-facing strings: plain sentences, curly apostrophes and `\u{2026}` written as the surrounding code does.
- No personal names or `/Users/...` paths in committed files.
- Each track edits only the files it owns. A needed change to another track's file is reported, not made.
- Swift 6 concurrency: no scan or file I/O on the main actor.

## Review focus

- A linked folder that points at its own parent: the scan ends.
- Two scans overlapping (picker opened while an add is rescanning): the newest list wins; an added model never vanishes.
- An unplugged drive at launch: added models stay listed as offline and the place is not forgotten.
- A `model-locations.json` written by a newer build or damaged: set aside, never overwritten.
- An added folder that contains a built-in place, or sits inside one: no model twice.

## Track A: the scan (BismuthCore)

**Owns:** `Sources/BismuthCore/Models/ModelCatalog.swift`, `Sources/BismuthCore/Models/MLXFolder.swift`, `Tests/BismuthCoreTests/Models/ModelCatalogTests.swift`, `MLXCatalogTests.swift`, new `AddedLocationScanTests.swift`.
**Consumes:** `ModelLocation`, `ModelLocationStatus`, `ModelScan`.
**Produces:** `ModelCatalog.scan(added: [ModelLocation]) -> ModelScan`; `scan()` stays and equals `scan(added: []).entries`.

- [ ] Linked files are measured by their target (size and date) in every `stat`, including shards and projectors. Ids and `fileURL` keep the link's path.
- [ ] Linked folders are followed in every tree scan, each real folder at most once per root; a cycle ends. A dangling link is skipped and does not mark the root failed.
- [ ] Hugging Face GGUF: for each `models--org--repo`, every listable `.gguf` in the current snapshot (subfolders too) whose header reads and has a non-empty chat template. id `hf:<org>/<repo>/<path in snapshot>`, `displayName` by the existing rule, source `.huggingFace`, `fileURL` inside the snapshot, projector by the existing sibling rule, missing parts by the existing rule. MLX entries and ids are unchanged.
- [ ] Added folder: a tree scan with source `.folder`, id `folder:<absolute path>`. A GGUF with an unreadable header or no chat template is left out and counted. MLX folders as today, including when the added folder is itself the model.
- [ ] Added file: one entry, listed whenever its header reads.
- [ ] Duplicates: an added entry whose real path equals an entry from a built-in root or another added place is dropped. `ModelRoots.extraFolders` keeps its present behaviour (every GGUF listed).
- [ ] Offline: entries remembered under an added place that is missing, or whose scan failed, stay with `isOffline = true`. Entries of a place no longer in `added` go.
- [ ] Status for every added place: `.found(models:leftOut:)` (models counts dropped duplicates too) when at least one model was found; `.missing`; else `.problem` with exactly one of:
  - `This MLX model type isn’t supported yet: <model_type>.` (the folder itself has `config.json` with an unsupported `model_type` and `.safetensors` files)
  - `Bismuth can’t read this file as a GGUF model.`
  - `Bismuth couldn’t read this folder.`
  - `No models in this folder.`
  - `No chat models in this folder. <n> other GGUF file(s) left out; add one directly to use it.` (singular and plural written out properly)
- [ ] Measure `scan()` on the built-in roots of this Mac before and after (release build, 5 runs, warm, read-only, cache file in a temp folder) and report both.

## Track B: the app model and saving

**Owns:** new `Sources/BismuthCore/Models/ModelLocationStore.swift`, `Sources/BismuthCore/Support/BismuthPaths.swift`, `Sources/BismuthKit/App/AppModel.swift`, `Sources/BismuthKit/App/AppModel+Models.swift`, tests `Tests/BismuthCoreTests/Models/ModelLocationStoreTests.swift`, `Tests/BismuthKitTests/AddModelsTests.swift`.
**Consumes:** `ModelCatalog.scan(added:)` (a stub until track A merges: it ignores `added`).
**Produces:** `addModels(_:)`, `removeModelLocation(_:)`, `addedLocations`, `locationStatus`, `addModelProblems`, `scannedFolderLabels` (now also the added folders), `builtInFolderLabels` (built-in only).

- [ ] `ModelLocationStore(file:)`, an actor: `load() -> [ModelLocation]`, `save(_:) throws`. File `model-locations.json` in the data directory (`BismuthPaths.modelLocationsFile`), JSON `{"locations":[{"path":…,"kind":"file"|"folder"}]}`. Damage handling as in `SettingsStore`: set aside, or block writes when it can't be.
- [ ] `ModelLocationStore.check(_ url: URL, existing: [ModelLocation], home: URL) -> Result<ModelLocation, ModelLocationProblem>` (static, does file I/O; `ModelLocationProblem: Error` has `message: String`). Messages start with the item's name in curly quotes:
  - an `mmproj` file: `“x” only adds image support to another model. Add the model file it belongs to.`
  - a file that isn't `.gguf`: `“x” isn’t a GGUF file. For an MLX model, add its folder.`
  - `/`, `/Users`, `/Volumes`, the home folder: `“x” is too broad to search. Choose the folder your models are in.`
  - already added (same real path): `“x” is already added.`
  - not there: `“x” isn’t there any more.`
  - a part of a split model becomes its first part; if that is missing: `The first part of “x” is missing.`
- [ ] Locations load before the first scan in `start()`. `refreshModels()` passes them and publishes `models` and `locationStatus` together.
- [ ] Scans are serialized: a call during a scan waits for one more scan that starts after it, and calls waiting together share it. A result is published only if its locations are the current ones.
- [ ] `addModels` checks each URL off the main actor, keeps order, saves, rescans, and replaces `addModelProblems` (empty when all went in). If saving fails nothing is added and the problem is `Couldn’t save the list of added models: <reason>`.
- [ ] `removeModelLocation` forgets, clears its status, saves, rescans. A running reply is not stopped.

## Track C: the picker and Settings

**Owns:** `Sources/BismuthKit/App/ModelPickerView.swift`, `Sources/BismuthKit/Islands/TitleIsland.swift`, `Sources/BismuthKit/Settings/SettingsWindow.swift`, new `Sources/BismuthKit/Settings/ModelsSettingsView.swift`, `README.md`, new `docs/add-models-hands-on.md`, tests `Tests/BismuthKitTests/ModelsSettingsViewTests.swift` plus additions to the existing picker tests.
**Consumes:** the state and functions of track B (stubs until it merges; tests set the state directly).

- [ ] Picker: below the list, and in the empty state, a button `Add model…` (id `model-add`). It closes the picker and sets `app.addingModels`. Problems from the last add show above the button, one line each (id `model-add-problem-<index>`).
- [ ] Title island: `.fileImporter` bound to `app.addingModels`, allowing GGUF files and folders, several at once, confirmation label `Add`. On success it calls `addModels`, then opens the picker. Cancel does nothing.
- [ ] Settings tab `Models`, first in the strip but not the default tab, id `settings.tab.models`. Two sections: `Searched automatically` (`builtInFolderLabels`) and `Added by you` (path with home as `~`, status line, `Remove`), an `Add…` button with its own importer, and the problems. Empty state: `Nothing added yet.` Footer: `Models stay where they are. Remove only takes a place off this list; it never deletes files.`
- [ ] Status text: `3 models`, `1 model`, with ` · 2 other files left out` when `leftOut > 0` (singular `1 other file left out`); `.missing` is `Not found. The drive may be disconnected, or it was moved.`; `.problem` shows its sentence; no status yet is `Looking…`. One pure static function, tested.
- [ ] README line on adding models; hands-on list (add a file, a folder, an MLX folder; unplug and replug the drive; remove; the phone shows an added model).

## After the tracks merge

- [ ] End-to-end tests over the real scan: add a folder and choose its model; add an unsupported MLX folder and see why; remove it.
- [ ] Full test run, one whole-branch review, real-app check, scan time before and after.
