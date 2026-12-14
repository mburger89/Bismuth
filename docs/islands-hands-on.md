# Islands hands-on checklist

Bismuth now has Alloy's island look: a hidden title bar with a title island, rounded islands for the sidebar and the chat, a glass composer, and Settings in islands. Tests cannot see the real window, so this list is the check. Each step says what to do and what "good" looks like.

## 1. First look

1. Open Bismuth. Open a chat with a few messages.
   - Good: no system title bar; the traffic lights sit inside the title island's left gutter and do not touch any control; the sidebar and chat are separate rounded islands with a small gap between them.
2. Look at it in light mode, then dark mode (System Settings, Appearance).
   - Good: text is readable on every fill; no double fills (a darker box inside a same-colored box); no cut-off text.
3. Move the window over a bright desktop picture, then a dark one, in both light and dark mode.
   - Good: the glass shows the desktop through it but text stays readable on both.

## 2. Title island

1. Pick a model and let it load.
   - Good: the model name, load state and status show in the title island. When space runs out, the status text shortens first, then the model name.
2. Turn serve on (Settings, Serve) and give the permission menu a level that shows a badge ("Full access" or "Sandbox off").
   - Good: the serve Stop pill, the red "Full access" badge and "Sandbox off" are never cut off or hidden.

## 3. Window sizes

1. Drag the window to its smallest size.
   - Good: nothing overlaps; the composer, the title island and the sidebar all stay usable.
2. Enter full screen (green button or Ctrl-Cmd-F), then leave it.
   - Good: the traffic lights vanish in full screen but the title island keeps Alloy's 82 pt reserve, so an empty gap of about 92 pt stays left of the model picker (intended); on exit the lights come back without overlapping a control.
3. Drag the window by an empty part of the title island, then double-click the same spot.
   - Good: the window moves with the drag and double-click zooms it (with the title bar hidden, the island is the only drag handle).
4. Open Settings and drag it to its minimum width (420 pt).
   - Good: all four tabs (Permissions, MCP servers, Serve, Appearance) are still visible and readable.

## 4. Close and reopen with serve on

Tests cannot simulate hide and show, so do this by hand.

1. Turn serve on in Settings.
2. Close the window (red button or Cmd-W). The app keeps running.
3. Click Bismuth's Dock icon.
   - Good: the window reappears with the islands intact (same look, glass still working, traffic lights placed correctly, title island complete), and serve is still on.

## 5. Glass

1. Settings, Appearance: switch Glass off.
   - Good: every island and the composer become solid fills at once; nothing flickers or keeps a see-through patch.
2. Switch Glass on again.
   - Good: the glass look returns without a relaunch.
3. With Glass off, quit Bismuth and relaunch it.
   - Good: the first frame is already solid; no flash of glass before it settles.
4. Optional: launch with `BISMUTH_GLASS=0` in the environment.
   - Good: Glass starts off.

## 6. Reduce Transparency

1. System Settings, Accessibility, Display: turn on Reduce Transparency.
   - Good: Bismuth shows solid fills even with Glass on; text stays readable.
2. Turn it off again.

## 7. Settings

1. Open Settings.
   - Good: tabs sit in an island; the Appearance tab holds the Glass switch with the note "Off is lighter on battery and GPU."; the selected tab's text is readable on its fill (check light and dark).
2. Visit every tab (Permissions, MCP servers, Serve and Appearance).
   - Good: no cut-off text, no unreadable text, no double fills.

## 8. While streaming

1. Send a long prompt and watch the reply stream with Glass on.
   - Good: scrolling and typing in the composer stay smooth; no visible stutter behind the glass composer.
