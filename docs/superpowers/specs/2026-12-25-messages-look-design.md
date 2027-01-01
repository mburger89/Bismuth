# The Messages look: design

Status: screens approved by the user 2026-12-25; approved by the user on 2026-12-25. Nothing is built.

The screens are in the Sketch document "bismuth ui", rows "9 Messages" (chat, y 7504) and "9 Messages, Settings" (y 8560), on the pages Dark
Mode and Light Mode. **The screens decide how things look; this document decides how they behave.**

## What and why

Bismuth's islands stay. Inside them, chats look like Messages: bubbles, a list of chats grouped by what they are doing, and icons in place of
labels. The user wants less text on screen without losing anything Bismuth can do.

**Goals**
- Every screen matches its drawing, in dark and light.
- Icons with help text wherever possible. Words stay on choices that decide something (Allow once, Deny, Continue, Stop, Save, Cancel), on setting
  names, status and errors.
- Everything possible today stays possible, from the keyboard and with VoiceOver too.
- As light and fast as today.

**Not in this version:** making pictures (the screen "Making a picture" and the Pictures settings page wait for the image tool's own design); any
change to the iPhone app, the terminal client or what is sent to a model.

**Would make it a failure:** a lost feature; a slower long chat; an icon whose meaning can't be found out; a queued message taken for a sent one.

## Approaches

1. **Restyle the existing views in place, one area at a time (proposed).** The models, tests and accessibility identifiers stay, and the app works after
   every step. For a while, old and new areas sit side by side on the branch.
2. **Write a second set of views and switch over at the end.** Clean, but two interfaces to keep working, and every past fix (keystroke cost,
   scrolling, streaming) has to be earned again.
3. **Colours and spacing only.** Cheap, but it leaves out most of what was approved: grouping, bubbles, icons, the ring.

## How it behaves

### Title bar
From the left: search, new chat, the chat's title, the model, the permission level, model settings. The title starts where the chat island starts and
moves with the divider. What is said there today (loading, a load error, serving another app with its Stop, Full access, Sandbox off) stays and is never
hidden by the title: the title shortens first, then the model name.

### Chat list
- Three groups, each shown only when it has chats: **Needs you**, **Working**, **Idle**. Newest first in each. A chat waiting for its turn is in Working.
- Row: title and time; under it one line. Needs you: what it asks. Working: the current step from the task card with "3 of 4", or else what it
  is doing. Idle: the last words of the chat. Time is "10:46" today, "Sun" within a week, then "15 Dec", with the year in another year.
- Pointing at a working row turns its time into a Stop button. VoiceOver and the row's context menu offer Stop as well, since pointing isn't possible for everyone.
- A Claude or Codex chat keeps its cloud. A chat that couldn't be saved shows a red line in place of its second line.
- Search opens a field at the top of the list (icon or ⌘F); Esc or × closes it. Results show the words around the match, with the match in bold.
- The gear for Settings is at the bottom left.

### Chat
- Sent messages: accent bubbles on the right. Replies: grey bubbles on the left, at most 75 % of the chat column, and never under 520 where the column has it. One reply is one bubble (2026-12-31):
  its paragraphs, headings, lists, quotes, rules, tables, code and pictures lie in it, a paragraph's space apart; a tool step between two texts makes two bubbles. Text can be selected as today.
- Thinking is a small pink chip with its duration, and opens into a pink bubble. A tool step is an icon with one or two words, coloured by kind, and opens
  into its details. A failed step is red. Everything a tool block shows today is in the opened step, including "Unsandboxed".
- A time stands above the first message and where at least 15 minutes passed. **Bismuth doesn't store message times or thinking durations today.** It will from
  now on. Older messages show no time, and older thinking shows the chip without a number; nothing is guessed.
- Pointing at a sent message shows Edit beside it; Answer again is under the last reply; Copy is on code.
- An approval is a bubble with the question, the command and the three buttons, with "Waiting for your OK" under it.
- A shortened chat says "Shortened", with an icon for the summary. A paused chat asks in a bubble with Continue and Stop.
- The task card is a bubble where the work is, opened and closed as today (Esc, ×). Closed, it is a chip with "3 of 4". Editing, clearing and Undo stay in the opened card.
- A new chat says which model is ready and that pictures, videos and files can be dropped in.

### Message box
- A plus for files, the field, the ring, and one round button: Send, or Stop while a reply runs. With text in the box during a reply the
  button is Send, which queues; Esc still stops. "Stopping…" is the same button, dimmed.
- The ring shows how full the context is: amber from 70 %, red from 85 %. Pointing at it, clicking it or reaching it by keyboard lists context,
  speed of the last reply, and the loaded model's memory. The status line goes; its model name is already in the title bar.

### Queued messages
- Outlined bubbles with a light tint of the outline (15 %) at the end of the chat, oldest at the top, scrolling with it. To the left of each: Edit, Steer, Remove (a trash can).
- One label under the stack: "Queued, not sent yet", or "3 queued, not sent yet". They go together as one message when the reply ends, as today.
- When no reply runs, Steer becomes Send. A steered message says "Steering…", and one taken on another device "Editing on iPhone", in place of the icons.

### Settings
- The tabs are icons; the open one also shows its name. Arrow keys move between them.
- Settings sit in grouped cards with the switch or control on the right. Explanations are the help text of the setting's whole row, so nothing said
  today is lost. Each such row also gives its explanation to VoiceOver.
- Three facts stay visible, because they change what a person would decide: "Leaves this Mac" at "Use Claude and Codex", missing model folders, and a server without the sandbox.
- "Never reachable" shows its list on request. The command line tool is at the bottom of Permissions.

### Limits for Claude and Codex
As in `2026-12-25-agent-limits-design.md`: the ring shows the limit closest to full, Settings lists all of them, and the chat says which limit was
reached and when it starts again. Codex can be built from its published types. Claude's `/usage` is tried on the user's account only after a yes.

## Colours and type

| | Dark | Light |
|---|---|---|
| Window | `#191a21` | `#d3d6dd` |
| Island, its border | `#282a36`, `#ffffff1f` | `#ffffff`, `#0000001a` |
| Text, quiet text | `#f8f8f2`, `#bfc2d4` | `#16181d`, `#4e545f` |
| Accent, text on it | `#bd93f9`, `#21222c` | `#644ac9`, `#ffffff` |
| Bubble and card | `#343746` | `#e6e8ed` |
| Button in a bubble, elsewhere | `#44475a` | `#ffffff`, `#e3e6ec` |
| Code and fields | `#21222c` | `#ffffff` |
| Rule, track | `#ffffff24`, `#44475a` | `#0000001f`, `#cfd3db` |
| Cyan, pink, yellow | `#8be9fd` `#ff79c6` `#f1fa8c` | `#036a96` `#a3144d` `#846e15` |
| Green, orange, red | `#50fa7b` `#ffb86c` `#ff5555` | `#14710a` `#a34d14` `#b81d28` |

- The app keeps the system font; Helvetica was only for drawing. Text on its background keeps at least 4.5:1, checked by a test for every pair
  in use, and with Glass on too. If a drawn colour fails, it is changed as little as needed and the user is told.
- Glass stays a setting. The drawings show it off.
- Bubble corners 18, with 5 at the corner nearest the sender on the last of a run. Colour never stands alone: each state also has an icon or word.

## Speed

Measured before and after on the same Mac, with the same long chat: scrolling, a streaming reply, a keystroke, start time and memory. No figure may get
worse beyond the spread between runs. Only visible rows are built, a streamed word redraws only the last bubble, and pointing at a row redraws that row
alone. `ComposerKeystrokeCostTests` keeps its limit.

## Left to the builder

- Help text uses MetalUI's own (it appears after one second). Its corners and timing differ slightly from the drawing.
- Anything MetalUI can't do is reported to the MetalUI project, not worked around.
