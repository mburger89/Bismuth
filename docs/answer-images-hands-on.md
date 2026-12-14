# Pictures in answers hands-on checklist

The pictures are wired to MetalUI's Markdown image hook, so this is testable in the real app. Only a paragraph that is
exactly one image (`![alt](url)` on its own line) becomes a card or picture; an image inside a sentence, in a heading or in
a table cell stays alt text, and so does any image in thinking, tool output, a user message or a compaction summary. Each line says what to do
and what "good" looks like. Note anything that is not good in `docs/answer-images-followups.md`.

Use a model that can follow "show me a picture" with a Markdown image, or paste a Markdown image into a test reply.

- [ ] **Settings switch.** Settings > Permissions. Good: "Load pictures in answers automatically" sits under the network
  switch, off by default, with the note "The model picks these addresses, so a web page it read could use one to send out
  what's in the chat."
- [ ] **Click to load.** Ask "show me an image of a cat". Good: a card with the alt text (or "Picture"), the host and a
  "Load image" button; nothing is fetched until you click. After the click the picture replaces the card, fitted to the
  column width, at most 480 pt tall.
- [ ] **Streaming keeps it.** Load a picture while a long answer is still streaming below it. Good: the picture stays and
  does not flicker or reload.
- [ ] **Relaunch.** Quit and reopen the chat. Good: a loaded picture shows again with no click and no network use.
- [ ] **Delete the chat.** Good: `~/Library/Application Support/Bismuth/Attachments/<chat id>/` is gone, with the
  `answer-*` files.
- [ ] **Right-click a picture.** Good: Copy Image (paste into Preview), Save Image... (writes the file), Open in Browser
  (opens the web address; absent for local and inline pictures).
- [ ] **Failures.** A link that is a web page, a 404, and a huge file each give a card with one plain sentence and "Try
  again" where trying again can help. Good: "That isn't a picture.", "The picture didn't load.", "The picture is larger
  than 20 MB."
- [ ] **Local network refused.** `![x](http://192.168.1.1/a.png)` and `![x](http://localhost:8080/a.png)`. Good: "This
  address is on your local network." and no request leaves the Mac.
- [ ] **Local pictures.** `![x](/Users/<you>/Pictures/some.png)` inside a readable folder shows at once. One in `~/.ssh`
  or outside the readable folders says "This picture is outside the folders Bismuth may read."
- [ ] **Automatic loading.** Turn the switch on. Good: web pictures load as the answer shows them. Turn the network switch
  off. Good: they go back to cards, and a click still loads one.
- [ ] **Prompt unchanged.** Good: the model's prompt gains no new text (NoContentSteeringTests stays green).
- [ ] **Look.** Good: the card matches the islands (card fill, block chrome like the tool blocks) in light and dark and in
  both appearance styles.
- [ ] **Only answers.** Paste `![x](https://example.com/a.png)` in your own message, and have a model think it aloud. Good: both
  stay as text.
