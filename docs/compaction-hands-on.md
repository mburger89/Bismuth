# Compaction and task card hands-on checklist

A walkthrough of the real app with real models, covering compaction of long runs, the task card, the slash commands and
the step limit setting. Each line says what to do and what "good" looks like. Note anything that is not good in
`docs/compaction-followups.md`, with the model, the context length and the steps.

Launch: `scripts/bundle-macos.sh` (only if `build/Bismuth.app` is missing or stale), then `open build/Bismuth.app`.
PhoneCAP must be mounted for the LM Studio models. Use Nemotron 4B at an 8K context length (Settings, model settings)
unless a line says otherwise: at 8K a research run compacts every 2 or 3 steps, which is what these lines need. Set the
chat to Trusted so reads and searches do not stop to ask, and turn Network on for the web task.

A compaction takes 6 to 22 seconds on a quiet GPU. If another job is using the GPU (ComfyUI, a render), expect longer.

## A real research task that compacts

- [ ] **Run it.** In a new chat ask "Search the web for the history of bismuth as a metal, open at least five pages, and
  write a summary with a source for each claim." Good: the run keeps going through many tool steps. When the context
  fills, the status line reads `Compacting…` with the usual Stop, then the run carries on by itself.
- [ ] **The divider.** Good: after each compaction a line in the transcript reads `Compacted · N earlier steps kept on
  the task card · Show summary` (`1 earlier step` when N is 1). The tool steps above it are still there to scroll back to.
- [ ] **Show summary.** Click `Show summary`. Good: the summary text opens under the divider, it is about what you asked
  and what was found so far, and the link now reads `Hide summary`. Click it again and the text folds away.
- [ ] **The answer.** Good: the final answer covers pages read before the first compaction as well as after it, and it
  does not start by talking about the task card or the summary.
- [ ] **No stall.** While `Compacting…` shows, scroll the transcript and type in the message box. Good: the window stays
  smooth.
- [ ] **A skipped summary.** If a summary ever fails (or you Stop during one and send again), the divider reads
  `Compacted · summary skipped · N earlier steps kept on the task card` and the run still goes on. Note when it happens.

## Stop during `Compacting…`

- [ ] **Stop.** Start the research task again in a new chat. When `Compacting…` shows, click Stop. Good: the run ends,
  no divider is added for that compaction, and the chat reads as it did before it started. The earlier steps are all
  still shown.
- [ ] **A different request after Stop.** After a Stop, send a request about something else. Good: the card keeps the old
  goal until you edit or clear it in the card (there is no way for the app to tell a new task from a follow-up).
- [ ] **Carry on.** Send "Carry on." Good: the run starts again, compacts when it needs to, and finishes. The card keeps
  the original goal (the strip still names the research task, not "Carry on."), and the plan and decisions are still there.

## The card strip and panel

- [ ] **The strip.** After the first `task_update` the model makes, a one-line strip shows at the top of the chat with the
  goal and a count such as `3 of 7 done`. Good: it updates as steps are ticked. A chat with no tools shows no strip.
- [ ] **The panel.** Click the strip, or type `/task`. Good: the full card opens (goal, plan checklist, now and next,
  decisions, and the record of steps done), and the fields are editable.
- [ ] **Your edit wins.** While a run is going, or between runs, change the goal to something specific (for example
  "Only use pages from the last two years") and press Return. Good: the field shows it as edited by you. On the next step
  the model follows it: its next search or answer reflects the new goal, and it does not change your goal back.
- [ ] **Edit a plan item.** Change the text of an open plan item, and click away to commit. Good: the edit stays, and the
  model's next `task_update` keeps your plan unless you asked for a change.
- [ ] **The goal is set for you.** In a new chat send a task that needs a tool (for example "Read every file in
  ~/Documents/notes and list each file's first line"). Good: as soon as the first tool call runs, the strip and panel show a
  goal made from your request (its first 200 characters, cut at a sentence end when there is one, else at a word with `…`),
  marked as set by the app. The model is shown it as `Goal (from your request): …`.
- [ ] **The model's goal replaces it.** If the model calls `task_update` with a goal, the app goal is replaced by the
  model's, and the old one is not listed under earlier goals. A goal you wrote yourself is never replaced by the app.
- [ ] **A new request.** While the goal is still the app's own, send a different request that uses a tool. Good: the goal
  becomes the new request on its first tool call, and the old one moves to the earlier goals in the card.
- [ ] **Edit rolls it back.** Edit the message that started the run. Good: the goal goes back to what it was before that
  run, and the new run sets it again.
- [ ] **The plan nudge.** With a small model (Nemotron 4B), watch a run that makes two or more tool calls without a plan.
  Good: from the third step the card the model sees ends its goal with `Plan: none yet — call task_update with your plan.`
  (Check it in a bench or log, or note whether the model then writes a plan.) The line disappears once a plan exists. Note
  whether the model writes a plan after the nudge.
- [ ] **Near-empty card.** Good: a chat with no `task_update` and no tool steps shows an empty or absent card.

## `/clear-task` and Undo clear

- [ ] **Clear.** Type `/clear-task` and press Return. Good: the card empties and the strip goes away. The command is not
  sent to the model (no new message appears).
- [ ] **Undo clear.** Click `Undo clear` in the panel. Good: the goal, plan and decisions come back as they were.
- [ ] **No undo after a send.** Clear, then send a message, then look for `Undo clear`. Note whether it is still offered.

## `/compact`

- [ ] **Between runs.** After a run that used tools, type `/compact` and press Return. Good: `Compacting…` shows, then a
  divider appears reading `Compacted · N earlier steps kept on the task card · Show summary`.
- [ ] **With a hint.** Type `/compact keep the dates and the URLs`. Good: the divider appears and the summary mentions
  dates and URLs more than a plain `/compact` did.
- [ ] **During a run.** Start the research task, and while it is between steps type `/compact` and press Return. Good:
  it compacts at the next gap between steps and the run carries on.
- [ ] **Nothing to compact.** In a new chat, or one with a couple of short messages, type `/compact`. Good: the line
  `Nothing to compact yet.` shows and nothing is added to the chat.

## `/new`, `/model qwen` and `/model`

- [ ] **`/new`.** Type `/new`. Good: a new empty chat opens, with the same model.
- [ ] **`/model qwen`.** Type `/model qwen`. Good: the best match (Qwen3.6 if it is in the library) is selected and
  loads. Type `/model zzz`. Good: `No model matches “zzz”.`
- [ ] **`/model`.** Type `/model` with no name. Good: the model picker opens.

## Things that look like commands but are not

- [ ] **A path.** Send `/Users/Shared`. Good: it is sent as an ordinary message (it appears as your message, and the
  model answers it). It does not run a command.
- [ ] **`//`.** Send `//compact`. Good: it is sent as a message that reads `/compact`, and nothing is compacted.

## The command list

- [ ] **Open.** Type `/` as the first character. Good: a list opens above the message box with each command and a line
  of help: `compact`, `new`, `model`, `task`, `clear-task`.
- [ ] **Filter.** Type `c`. Good: the list narrows to the commands that match.
- [ ] **Keys.** Press the down and up arrows. Good: the highlight moves. Press Return. Good: the highlighted
  command runs. Press Tab, or click a command that takes a word (`model`). Good: it is picked into the message box and
  the cursor is left after it. Press Esc. Good: the list closes and the draft stays; it stays closed until you change the draft.
- [ ] **Not a command.** Type `/tmp`. Good: no list is left open for it, and sending it sends a message.

## The step limit setting

- [ ] **The row.** Open Settings. Good: next to the permission settings a row reads `Stop a run after [N] tool steps`,
  set to 50 by default, with the menu items `20`, `50`, `100`, `200` and `No limit`.
- [ ] **A low limit.** Choose 20 and run the research task. Good: it stops after 20 tool steps with
  `Stopped after 20 tool steps. Send a message to let it continue.`; sending a message lets it continue, and the card
  keeps the same goal, plan and decisions (a follow-up after a finished answer is what starts a new goal).
- [ ] **Change mid-run.** Start a long run at 20, then choose 100 while it is going. Good: it goes past 20 on its next step.
- [ ] **No limit.** Choose `No limit`. Good: a long run never shows the stopped notice. Use Stop to end it.
- [ ] **It sticks.** Quit and relaunch. Good: the choice is still set.

## Editing an early message in a compacted chat

- [ ] **Edit.** In a chat that compacted at least twice, edit your first message and send it again. Good: the compaction
  dividers after that point go away, the run starts again from your edited message, and compacts again when it needs to.
- [ ] **The card.** Good: the card goes back to how it was at that point, not the end of the old run.
- [ ] **Edit after the last compaction.** Edit a message that came after the last divider. Good: that divider stays.

## The context hint

- [ ] **Show it.** At 8K, run a long research task until it compacts three times within ten steps. Good: once, a line
  reads `This chat keeps filling the context. <Model> has room for a longer one — raise it in model settings.`
- [ ] **Not shown when it cannot help.** Do the same with the context set to the largest the model or the Mac allows.
  Good: no hint.
- [ ] **Once.** Good: the hint is not repeated on later compactions in the same run.

## Reopening a compacted chat

- [ ] **Relaunch.** Quit Bismuth with a compacted chat open (or closed) and open the app again. Open the chat. Good: the
  dividers are in place, `Show summary` still shows the summary, the strip and panel show the same card, and all the old
  steps are still there to scroll through.
- [ ] **Carry on.** Send "What was the first page you read?" Good: the model answers correctly, with a `recall` call if it
  needs the detail.
- [ ] **Older builds.** Not needed to test by hand: the chat file keeps version 1, and a build without compaction keeps
  the new parts unchanged and sends the full history.

## `recall`

- [ ] **A detail from before a compaction.** In a compacted chat ask for an exact detail that was on a page read at the
  start (a number or a name). Good: the model calls `recall` (it is offered only once the chat has a compaction) and the
  answer has the detail. A recalled web page is still labelled as web content.

## Known limits on small models

- A 4B model (Nemotron 4B) can loop after many compactions: it re-reads the same files until the step limit stops it, and
  the run ends with an empty answer.
- It often re-reads files with `read_file` instead of calling `recall`, and may answer a detail straight from the summary.
  The live test accepts the right detail by any of these paths and prints which one happened.
- A follow-up that asks for one detail from an early file (the live test's serial number) is not reliable on a 4B model,
  even after it calls `recall`: it may answer a different field (the code word) or make up a value. This is a known
  small-model limit, not a gate.

## Live tests (optional, for the record)

These drive the real engine and models through the app's own path and are skipped unless `BISMUTH_LIVE=1`. Build the
engine first: `swift build -c release -Xswiftc -enable-testing --product bismuth-engine`. Run only when the Mac is quiet
(`uptime` load below 3), and one test at a time. Nothing reaches the network, and the fixture files are deleted
afterwards.

- Nemotron 4B at 8K reads 12 files of about 5,000 characters, compacts at least twice with the goal and open plan items
  on the card each time, finishes, and then recalls the serial number of file 1:
  `BISMUTH_LIVE=1 swift test -c release -Xswiftc -enable-testing --filter liveResearchRunCompactsAndRecalls`
- The same run, checking that no reply starts by answering the task card:
  `BISMUTH_LIVE=1 swift test -c release -Xswiftc -enable-testing --filter liveCardNotAnswered`
- Qwen3.6 35B (about 22 GB; only on a Mac with the memory free):
  `BISMUTH_LIVE=1 BISMUTH_LIVE_QWEN36=1 swift test -c release -Xswiftc -enable-testing --filter liveQwen36Compaction`
- All three: `--filter LiveCompactionTests`. Each test makes two attempts and prints `LIVE_CMP` lines with the calls, the
  card after each compaction and the final answer. `BISMUTH_LIVE_SKIP=nemotron` leaves the Nemotron tests out.
