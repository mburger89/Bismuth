# Pictures in answers follow-ups

Source: the pictures-in-answers branch (`feat/answer-images`). Add issues from `docs/answer-images-hands-on.md` here.

- [ ] A picture inside a sentence, two pictures in one paragraph, and one in a heading or table cell still draw their alt text
  (MetalUI's hook covers a paragraph that is exactly one image). The compaction summary's Markdown has no provider either.
- [ ] DNS rebinding: `NetworkTarget.isLocal` looks a host's addresses up before connecting (2 s limit; a lookup that fails or
  times out reads as "not local"), but the connection looks the name up again, so a server that answers differently the
  second time slips through. The browser's R21 check has the same gap. Fixing it means pinning the connection to the
  checked address.
- [ ] The fetcher reads the body with `URLSession.AsyncBytes`, about 20 MB/s in a debug build; a chunked data-task delegate
  would be faster for large pictures.
- [ ] No test opens the context menu itself (not tried); Copy Image, Save Image... and Open in
  Browser are tested through their helpers only.
