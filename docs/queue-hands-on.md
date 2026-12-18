# Queued messages hands-on checklist

Each line says what to do and what "good" looks like. Use a model that calls tools (for steering into a running
step) and a long question (so the reply runs for a while). Mac window, iPhone and `bismuth` attach all act on the same
queue for a chat.

## Mac window

1. Ask a long question. While it answers, type a second message and press Return. Good: the box empties, the message
   shows in a row above the box, the reply keeps going.
2. Queue two more. Good: three rows, oldest on top, each with Steer, Edit (pencil) and Delete (×).
3. Let the reply finish. Good: the queue sends itself as one message (the texts joined by a blank line), and a new
   reply starts. The rows are gone.
4. Queue one, click Steer. Good: the row reads "Steering…"; at the next step the message appears in the transcript with
   "Sent while working" under it, and the reply carries on with it. No "Stopped." line.
5. Steer while a tool asks for approval. Good: the approval is declined, the message goes in, the reply goes on.
6. Steer while a tool is running. Good: the tool finishes first; the message goes in after it.
7. Delete a queued row. Good: gone everywhere, never sent.
8. Click Edit on a row. Good: its text (and pictures) come back into the box; the row is gone.
9. Queue one, then press Stop. Good: the reply stops ("Stopped."), and the queue sends itself.
10. Queue one with pictures attached. Good: the row shows "🖼 N"; it sends with its pictures.
11. Run `/compact` on a long chat. Good: a "Compacting" row with a filling bar sits right above the box, then goes.

## iPhone (connected to the Mac)

12. While a reply runs on the Mac, send from the phone. Good: it shows as queued on both the phone and the Mac.
13. Steer, Delete and Edit from the phone. Good: the Mac shows the same change right away. While the phone edits a
    message, the Mac row reads "Editing on iPhone".
14. Edit on the phone, then turn on flight mode before sending. Good: after reconnecting, the message is back in the
    Mac's queue (not lost).
15. During `/compact` on the Mac, the phone shows the same "Compacting" bar.

## Terminal (`bismuth` attached to the chat)

16. While a reply runs, type a message. Good: "Queued." and a queue line like `1 text · 2 text (2 images)`.
17. `/steer`, `/drop`, `/pull` (optionally with a number). Good: the Mac and phone see each change; `/pull` prints
    "Pulled back. Your message was:" and the text.
18. Bad numbers: `/steer 9` → "There is no queued message 9."; with nothing queued → "Nothing is queued."

## Several devices at once

19. Steer the same message from the Mac and the phone at about the same time. Good: it goes in once.
20. Delete a message on the phone while the Mac is pulling it back. Good: whichever came first wins; the message is
    never sent twice and never silently lost.
