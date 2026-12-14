# iPhone companion hands-on checklist

The iPhone app is a remote for Bismuth on your Mac. It talks to the Mac over Tailscale and nowhere else. The Phone switch is
off until you turn it on. Each step says what to do and what "good" looks like. The switch and the pairing are in Settings,
in the tab called "Phone".

The automated end-to-end run already proved the protocol with a real model (pairing, streaming, a photo, a tool approval from
the phone, a dropped connection and reconnect, the model-switch warning, no listener with the switch off). What it cannot do is
the parts that need the real phone, Apple's servers and your eyes. That is this list.

## 1. Install the app on your iPhone

1. The iPhone and the Mac must both be signed in to Tailscale and show as connected.
2. Open `BismuthMobile/Bismuth.xcodeproj` (in the BismuthMobile checkout, for example `~/Developer/BismuthMobile`) in Xcode.
3. The app needs the shared protocol package that lives in the Bismuth repository (`Packages/BismuthWire`). With Bismuth
   checked out next to BismuthMobile (`~/Developer/Bismuth` and `~/Developer/BismuthMobile`), nothing needs setting. Otherwise
   start Xcode from a terminal that knows where it is:
   `BISMUTH_WIRE_PATH=<your Bismuth checkout>/Packages/BismuthWire open <your BismuthMobile checkout>/Bismuth.xcodeproj`
   (use full paths if your shell does not expand `~` there).
4. Pick your iPhone as the run destination, check that the team under "Signing & Capabilities" is yours, and press Run.
   - Good: the app opens on your phone and shows the pairing screen ("Scan the code on your Mac").
5. When the phone asks, allow notifications. Without that, no push can reach it.

## 2. Make the push key (once)

Push notifications go from your Mac straight to Apple. For that you give Bismuth a key from your developer account.

1. On developer.apple.com, open Certificates, Identifiers & Profiles, then Keys, then press the plus button.
2. Name it, tick "Apple Push Notifications service (APNs)", continue and register.
3. Write down the Key ID shown, download the `.p8` file (Apple lets you download it only once), and keep it safe.
4. Your Team ID is shown at the top right of the developer site (under Membership details).
5. In Bismuth, open Settings, the "Phone" tab, "Push notifications". Type the Key ID and the Team ID, then press "Choose key
   file..." and pick the `.p8`.
   - Good: the line under the fields reads "Push ready". The file itself is not kept; the key is in the Keychain.

## 3. Turn the Phone switch on and pair

1. In Settings > Phone, switch on "Let my iPhone use Bismuth".
   - Good: the status line shows "Listening on 100.x.x.x" (your Mac's Tailscale address). If it says Tailscale is not running,
     start Tailscale; the status changes by itself within about 15 seconds.
2. Press "Show pairing code". A QR code appears (with a way to copy the pairing link).
3. On the phone, scan the code with the app's scanner.
   - Good: the phone shows the chat list, and the Mac lists your phone under "Paired phones". The code works once and for
     10 minutes; a new one appears each time you open the pairing view.
4. Press "Done" on the Mac.

## 4. Check each goal

1. **Same chats, live.** Start a chat on the Mac and ask something. Within a second it appears in the phone's list. Start a
   chat on the phone; it appears in the Mac's sidebar.
2. **A reply streams on both.** Open the same chat on the phone and on the Mac, and send from the phone. The text streams on
   both. While it runs, the phone's composer says "Reply running" with Stop, and the Mac window will not take a second message
   for that chat either.
3. **Everything the terminal can do.** On the phone: delete a chat, stop a reply, rerun, edit an earlier message, open the task
   card and edit the goal, flip the thinking switch, type `/` and see the slash commands.
4. **Photos.** Send one from the library and one from the camera. The Mac chat shows both under the message. With a model that
   sees images it describes them; with a text-only model it answers from the text it read in them.
5. **Its own open chat.** Open chat A on the phone while the Mac window shows chat B. Neither moves the other. Press `/new` on
   the phone: the Mac window still shows B.
6. **Replies keep running.** Start a long reply on the Mac, switch to another chat in the window: the first reply carries on
   (its sidebar row shows it running). Do the same by leaving a chat on the phone.
7. **Model pick.** On the phone, with a reply running, pick another model. The phone warns "This stops 1 running reply. Switch
   anyway?" and nothing changes until you confirm. After confirming, the reply shows that it stopped because the model changed.
8. **Reachable from anywhere.** Switch the phone to mobile data (Wi-Fi off, Tailscale on) and open a chat. It works. Turn
   Tailscale off on the phone: the app says it can't reach your Mac.
9. **Only from Tailscale.** From another device that is not on your tailnet, nothing answers on the Mac's port 11536. On the Mac,
   `lsof -nP -iTCP:11536 -sTCP:LISTEN` shows only the 100.x.x.x address, never `*` or `127.0.0.1`.
10. **Offline reading.** Open two chats on the phone, then turn Tailscale off on the phone. The list and those chats are still
    there, read-only, with "Can't reach your Mac" and the last-seen time. Turn Tailscale on; it reconnects by itself, and a
    chat you had open comes back to life (composer enabled, Allow and Deny buttons back) without leaving it.
11. **Phone moves nothing on the Mac.** While you use the phone, the Mac window never changes chat or scrolls.

## 5. Approval from the lock screen

1. On the Mac, set a chat to "Ask first", start a run on the phone that needs a tool ("run `ls` and tell me the files"), then
   lock the phone and put the app away.
2. The lock screen shows "Bismuth needs your OK" with Allow and Deny. It never shows your chat text, the chat title or the tool.
3. Press and hold, tap Allow, and unlock with Face ID.
   - Good: Face ID is asked before it acts, the run on the Mac carries on, and the notification disappears.
4. Repeat and tap Deny: the tool is refused. Repeat with the Mac unreachable (turn Tailscale off on the Mac first): the phone
   shows "Couldn't reach your Mac".
5. Answer an approval on the Mac instead, then open the phone: the old approval notification is gone after it connects.

## 6. A run-finished push while away

1. Start a long reply from the phone, then lock the phone. When it ends: "Run finished". The same for a Stop from the Mac
   ("Run stopped").
2. Start a reply on the Mac and walk away for more than 2 minutes without touching the keyboard or mouse. When it finishes the
   phone gets "Run finished". While you sit at the Mac, replies started on the Mac send nothing.
3. With the phone app open in the foreground, nothing is pushed for what you are looking at.

## 7. The Mac window stays smooth

1. Start a long reply from the phone and watch the Mac window with that chat open: text streams and the window scrolls and
   resizes as smoothly as with no phone connected.
2. Compare with the phone disconnected. If you can see a difference, note when it happens.

## 8. Sidebar Stop button

1. Start two replies (one in the window, one from the phone). The sidebar shows both rows as running.
2. Press the small Stop button on the row that is not open.
   - Good: that reply stops, and the window does not switch to that chat. If the chat also opens, that is a bug: write down
     which row you pressed.
3. Press the row itself: it opens as before.

## 8b. Network switch and cold launch

1. **Lock-screen approval after a Wi-Fi to mobile data switch.** Start a reply on the phone that needs an approval, leave the app
   on its chat, then switch the phone from Wi-Fi to mobile data and lock it. Within about 30 seconds of the switch the Mac drops
   the dead connection, and the "Bismuth needs your OK" push arrives on the lock screen. Approve it with Face ID.
   - Good: the push arrives even though the phone was in the foreground a moment before the switch.
2. **Cold-launch notification tap.** Force-quit the app, trigger an approval (start a reply from the Mac window that asks for
   one), and tap the notification. The app opens on that chat.
   - Good: once "Connecting" is gone the chat is live: the composer is enabled and Allow and Deny work, without going back.
3. **Phone started offline.** Open the app with Tailscale off, open a cached chat, then turn Tailscale on. The chat goes live
   by itself.

## 9. Close the window, quit, sleep

1. With the Phone switch on, close the Bismuth window. Bismuth keeps running (the Dock icon stays); the phone still connects.
2. Quit Bismuth while a reply is running: it stops that reply without asking (a quit confirmation is a known follow-up).
3. Let the Mac sleep. The phone says it can't reach it (Tailscale cannot wake a Mac). Known limit: an approval left unanswered
   for a long time lets the Mac fall asleep, so a late answer finds it gone.

## 10. Unpair

1. On the phone, open Settings and press Unpair. The phone tells the Mac, returns to the scanner and forgets the chats it had
   cached. If the Mac cannot be reached at that moment, the phone still clears itself and the Mac keeps listing it until you
   press Unpair next to it (step 3).
2. On the Mac, the phone is gone from "Paired phones". Pair again to continue; no push arrives twice.
3. Or on the Mac, press Unpair next to the phone: the phone's connection drops at once and it shows the scanner.
4. Switch "Let my iPhone use Bismuth" off: the status reads off, and `lsof -nP -iTCP:11536` shows nothing.
