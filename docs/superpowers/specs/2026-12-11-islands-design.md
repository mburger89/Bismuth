# Bismuth islands (design)

Approved direction 2026-12-11: the user wants Bismuth to look like Alloy's bento/island style ("Looks good" to the layout below; approach 1, copy and adapt).

## Intent

Bismuth is flat today: a standard title bar, a sidebar and a chat pane split by a 1 pt line, a top bar plus a permission row above the chat, and a flat composer box floating over the transcript. Alloy (`~/Developer/Alloy`, design `docs/superpowers/specs/2026-11-13-alloy-islands-design.md`, sources at `c0b3276`) has rounded, see-through islands separated by gutters, the window's traffic lights inside a title island, glass control bars and pill buttons. The user likes that look and wants it in Bismuth.

## Goals

- The same look as Alloy's islands with Alloy's default values.
- Bismuth's top bar and permission row merge into the title island.
- A Glass on/off switch in Settings, as Alloy has.
- No slower than today where it matters (see Constraints).

## Non-goals

- Alloy's other appearance controls (gutter, corner and opacity sliders, blur picker, background gradient or image, theme files, contrast tooling). Alloy's defaults are fixed constants here.
- A shared package with Alloy, or any change to Alloy or MetalUI.
- New features: only the look and layout change.

## Anti-goals

- Streaming or typing getting visibly slower, or the frame check failing with Glass on.
- Text or cards that are hard to read on the see-through islands.
- Breaking the serve behaviour (closing the window while serving hides it; Dock click reopens).

## Approaches

1. **Copy Alloy's island pieces into Bismuth and adapt them (chosen).** Bismuth already copied Alloy's theme, chat cards and composer this way ("Adapted from Alloy … at <sha>" comments). Independent apps; later Alloy improvements are copied by hand.
2. A shared package for both apps: one copy, but reworks Alloy, adds a cross-project dependency and touches Alloy's public repo, for little gain since the user uses one app or the other.
3. Islands in MetalUI: MetalUI follows SwiftUI, which has no islands; a poor fit.

## The layout

```
╭─────────────────────────────────────────────────────────╮
│ ● ● ●   [Inkling 2 Mini ▾]  Loaded · Ask first ▾   ⚙    │   title island
╰─────────────────────────────────────────────────────────╯
╭───────────╮ ╭───────────────────────────────────────────╮
│ 🔍 Search │ │  Task card                                │
│ Chats   + │ │  …transcript…                             │
│  · Cats   │ │                                           │
│  · …      │ │   ╭─ composer (glass bar) ─────────────╮  │
╰───────────╯ ╰───────────────────────────────────────────╯
```

- **Window:** hidden title bar (`windowStyle: .hiddenTitleBar`), `windowTitleBarMetrics(height: titleBandHeight, controlsLeading: titleControlsLeading)`, and Alloy's `WindowBackdropView` (see-through window: `containerBackground(.thinMaterial, for: .window)` under the tinted window paint). The Settings window gets the same treatment (a small title island with the window's title, its tabs inside one island), as Alloy's does.
- **Title island** (38 pt high, one gutter all round): the traffic-light spacer, then the model picker as a pill, the load and serve status texts ("Loaded", "Loading…", "Waiting for <client>…", "Loaded for <client>", the serve "generating" status and its Stop pill), a flexible space, the permission menu with its red "Full access" and "Sandbox off" badges, and the model settings button. These are today's `TopBar` and permission row, moved; their identifiers and behaviour stay.
- **Lower islands:** `HSplitView { sidebar island | chat island }` with `.splitViewDivider(.hidden, thickness: gutter)` and one gutter of padding on the left, right and bottom. Sidebar widths as today (min 200, ideal 260, max 380); chat min 420.
- **Sidebar island:** the search field, chat list, New Chat and Settings buttons as today, on the island's fill.
- **Chat island:** the task strip and card at the top, the transcript, and the composer floating over the transcript's bottom as a glass control bar (Alloy's `.glassControl`), with the transcript's bottom inset fed back from the composer's measured height as today. The transcript viewport is inset by the corner radius so rows don't draw under the rounded corners.
- **Buttons:** Alloy's `PillButtonStyle` / `buttonBorderShape(.capsule)` for the title island's controls and the composer's Attach, Send and Stop.
- **Fills:** islands own the fill; the panes' own `chatFill` / `sidebarFill` backgrounds go (they would double-paint). Cards that used `sidebarFill` (tool and notice blocks, the task card panel, the slash list) get a surface that still stands out on `islandFill`, checked for contrast (text at WCAG AA 4.5:1 on it in both modes).

## Values (Alloy's defaults, as constants)

A pared-down `AppearanceStyle` replaces `ChatMetrics`: gutter 6, corner radius 10, island opacity 0.70, control opacity 0.60, control blur heavy, pill buttons on, glass from the setting. Title island 38 pt; title band 38 + 2 × gutter; traffic-light controls leading gutter + 14. Tokens added to `Theme.swift` from Alloy: `windowBackground` E4E6EB / 0E1015, `islandFill` FAFAFB / 16181D, `controlFill` E0E3EA / 2C2E3E, `glassRim` black 10 % / white 15 %, and Alloy's derived window and island paints (window tint 0.60 + 0.50 × island opacity, 20 % shade, 5 % island sheen, folded into single fills).

## Glass switch

- Settings gets an **Appearance** tab (beside Permissions, MCP and Serve) with a "Glass" switch, on by default, and the note "Off is lighter on battery and GPU." Off: solid control bars, opaque window and islands. Saved in `settings.json` (decoding older files without the key as on), applied live.
- `BISMUTH_GLASS=0` forces it off (for benchmarks), as `ALLOY_GLASS=0` does.
- macOS "Reduce transparency" forces solid fills.

## Constraints

- Follow Alloy's performance lessons (its design §6): backdrops are `Equatable` leaf components used through `.background`, not wrapper components; fills folded into single layers; no `GlassEffectContainer`; large trees split into their own components.
- Measure against master: the frame check (`bismuth-bench run`, Nemotron 4B, 0 frames over budget while streaming) with Glass on and off, typing latency in the composer, idle CPU, and memory. Report the deltas; Glass on may cost a little, but streaming must stay within budget.
- The serve window behaviour (`orderOut` hide while serving, `onServingStopped` reopen) keeps working with the new window style.
- Each copied file carries "Adapted from Alloy <file> at c0b3276".

## Calls made after the builder check (the planner's own; the user can overrule)

- **Speed gate.** The frame check must pass with Glass on: 0 frames over budget while streaming, on this Mac in a quiet window, master measured in the same session as the baseline. If it fails, first lower the composer bar's blur from heavy to regular; if it still fails, stop and bring the numbers to the user before merging (the choice between default-off Glass and more work is theirs). Typing latency in the composer with Glass off must be within 2 ms (p50) of master; with Glass on it is reported, not gated (the user accepted that for Alloy). Idle CPU and memory are reported, not gated.
- **Settings window.** It is already its own window (`Sources/Bismuth/main.swift` opens it; `SettingsWindow.swift` holds a `TabStrip` over the tab's view). It gets the hidden title bar, a small title island ("Settings") and one island holding the tab strip and the tab's content; the strip takes Alloy's file-bar treatment (`stripBackground(.clear)`, capsule selected tab, `selectedTabFill` of `glassRim`).
- **Serve hide and reopen.** `ServeWindowTests` cover it today; they must stay green with the new window style, and the hands-on list gets one check: serve on, close the window, Dock click reopens it with its islands.
- **Never truncated in the title island:** the serve Stop pill and the red "Full access" and "Sandbox off" badges. At narrow widths the status text truncates first, then the model name.
- **Fixtures.** Screenshot fixtures in `bismuth-bench` and tests that assert on `chatFill` / `sidebarFill` placement are updated to the new look; they are not baselines to keep.
- **Alloy source.** `c0b3276` is the Alloy checkout's current head; copy from it and cite it.

## Left to the builder

The card surface colour for tool, notice and task blocks (within the contrast rule); how the title island lays out at the minimum window width (what truncates first); test structure.
