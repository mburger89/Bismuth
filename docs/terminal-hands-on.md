# Terminal client hands-on checklist

Follow and continue a Bismuth chat from your phone (Moshi over SSH or mosh). Each line says what to do and what "good" looks like.

## What the Mac needs

- [ ] **Awake and powered.** The Mac is awake, plugged in, and the lid is open (or closed with power and an external display, in clamshell mode). Bismuth holds the Mac awake while a model runs or a tool waits for approval (for up to 2 hours); it cannot wake a sleeping Mac.
- [ ] **Reachable.** Remote Login is on (System Settings, General, Sharing), and you can `ssh` or `mosh` to the Mac from Moshi.
- [ ] **Same user.** Log in as the user who runs Bismuth. The command only talks to that user's app, over a private socket on the Mac. Nothing listens on the network.

## Install

- [ ] **Install from Settings.** On the Mac, open Bismuth, Settings, the Command-line tool row, and click the button labelled ``Install `bismuth` ``. Good: the row reads "Installed. Type bismuth in any terminal."
- [ ] **The PATH line.** The hint shows only after you have installed. If the row then shows one, add that line to the shell profile on the Mac and open a new session. The line reads: `export PATH="$HOME/.local/bin:$PATH"  # add to ~/.zprofile`. Good: `bismuth models` works in a fresh SSH session.

## From Moshi

When `bismuth` starts the app, it runs with no window and no Dock icon. Opening Bismuth on the Mac (Dock, Finder) shows its window; closing that window quits the app, as usual. Where a step below says "the Mac window", that applies when the window is open.

- [ ] **Start the app from the phone.** With Bismuth quit on the Mac, run `bismuth chats` over ssh or mosh. The app is started through macOS (`open -g`, in the Mac's own login session, with the `BISMUTH_*` variables passed on), with no window or Dock icon, and you do not have to touch the Mac. Good: `Starting Bismuth…`, then the list within 15 seconds. This is the one step not checked over a real ssh login while the fix was written (key-based `ssh localhost` was refused on the build Mac), so try it first. If the app does not come up, note the message and tell the maintainer.

- [ ] **Attach.** Run `bismuth`. Good: you see the current chat (the last 20 blocks); if the app was not running, `Starting Bismuth…` shows and the chat appears within 15 seconds. A reply already running keeps streaming here.
- [ ] **Chats.** Run `bismuth chats`. Good: a numbered list with the current chat marked `*`.
- [ ] **Window later.** With the app started from the phone, open Bismuth on the Mac from the Dock or Finder. Good: its window appears on the chat the terminal has open, and the Dock icon shows. `bismuth quit` with no window open ends the app.
- [ ] **Open.** Run `bismuth open 2` (or a title prefix). Good: the Mac window shows the same chat. If the current chat is running (generating, running a step, waiting for approval, compacting), you are asked `Chat <n> is still running; switching stops it. Switch? [y/N]`, and the run stops only when you answer `y`. `bismuth new [message]` asks the same. Without a terminal to answer (a script, a pipe) they refuse with `Chat <n> is still running; switching stops it. Run it again with --yes to switch anyway.` and exit 1; `--yes` goes ahead, for example `bismuth open --yes 2`. Opening the chat that is already open never asks.
- [ ] **Delete.** In a chat, `/delete` (this chat) or `/delete 2` (chat 2 of `/chats`). Good: it shows `Delete chat <n>, "<title>"? This can't be undone. [y/N]` and deletes only on `y`. From the shell, `bismuth delete 2` asks the same with a terminal, refuses without one, and takes `--yes`.
- [ ] **Task card.** `/goal <text>`, `/plan <step>; <step>; <step>` (one step per semicolon), `/now <text>` and `/next <text>` edit the card as you, like the panel; `/task` shows it. `/clear-task` empties it and `/undo-clear` brings it back (`Nothing to undo.` when there is nothing).
- [ ] **Model.** `/model` prints the numbered models with their fit badges; `/model 2` switches to number 2 of that list (a model that cannot be chosen says why). `/model <name>` still works. Good: the load line follows, and the Mac window shows the new model.
- [ ] **Approve.** When a tool waits, the line reads `▸ <tool>  <arguments>   needs approval  [a]pprove once  [A]lways  [d]eny`. Type `a` and press Return (`A` for always, `d` to deny). A bare `a`, `A` or `d` answers only while an approval is waiting; at any other time it is sent as a message. Good: the run carries on, and the Mac window shows the step as allowed. The same line answered in the window first prints `Already answered.`.
- [ ] **Send.** Type a message and press Return while no reply is running. Good: the reply streams here and in the window. While a reply runs, sending is refused with `A reply is still running — /stop first.`
- [ ] **Compact.** Run `/compact`. Good: `── Compacted 1 step ──` or `── Compacted N steps ──` appears. `/task` prints the task card.
- [ ] **Help.** `/help` lists every command, the app's and the terminal's.
- [ ] **Stop and leave.** Ctrl-C stops a running reply; with nothing running it leaves. `/exit` leaves too. Good: the chat keeps its state and Bismuth keeps running on the Mac. `bismuth quit` quits the app.
- [ ] **Sleep check.** While a reply runs, `pmset -g assertions` on the Mac lists `Bismuth is running a model`; after it ends the line is gone.
