# Video in chats hands-on checklist

A walkthrough of the real app with real models, covering how a video gets into a message, how it shows in the chat, what the
model is given and the `watch_video` tool. Each line says what to do and what "good" looks like. Note anything that is not
good in `docs/video-followups.md`, with the model and steps.

Launch: `scripts/bundle-macos.sh` (only if `build/Bismuth.app` is missing or stale), then `open build/Bismuth.app`.
Use a Qwen vision model (for example Qwen3.5 9B as GGUF with its projector, or Qwen3.5 4B as MLX) unless a line says
otherwise. Keep these ready: a clip of a few seconds with clearly different scenes (colour cards are enough), a clip from an
iPhone in HDR, a clip filmed upright (portrait), a screen recording, a video of about 4 minutes, and a second short video.
Data lives in the app's support folder under `Attachments/<chat id>/`; a video's frames are kept there as small pictures, and
the video file itself is never copied.

## Getting a video into the composer

- [ ] **Drop a video.** Drag an mp4 from a Finder window onto the composer. Good: a chip with a play mark, the file's name
  and its length appears while the frames are pulled, then a thumbnail of the first frame. You can keep typing the whole time.
- [ ] **Paste a video.** Copy a video file in Finder (Cmd+C) and paste into the message box with Cmd+V. Good: the same chip
  and thumbnail as for a drop. Pasting a few words still pastes words.
- [ ] **Pick a video.** Click `Attach` and choose a video in the file dialog, then choose a video and a picture together.
  Good: both are attached, and the video shows a play mark.
- [ ] **Cancel while it loads.** Attach the 4 minute video and click the remove button on its chip at once. Good: the chip
  goes away, nothing is left attached, no error line shows, and sending a message afterwards works.
- [ ] **A file that is not a video.** Rename a text file to `x.mp4` and attach it. Good: a short refusal line, nothing attached.
- [ ] **Eight at most.** Pictures and videos count together. Attach 8, then a ninth. Good: the ninth is refused with a short
  line, and the 8 stay.

## What the model sees

- [ ] **A clip with different scenes.** Attach the colour-card clip and ask "What happens in this video? Name each scene in
  order and say when it starts." Good: the scenes come in the right order and the times are close to the real ones. The
  video's thumbnail is badged `seen` after the send.
- [ ] **A phone clip in HDR.** Attach the HDR clip. Good: the thumbnail and the strip of frames have normal colours, not grey
  or washed out, and the model describes the colours you see.
- [ ] **A portrait clip.** Attach a clip filmed upright. Good: the thumbnail and every frame stand upright, and the model does
  not call people or text sideways.
- [ ] **A screen recording.** Attach a screen recording with text on screen and ask what was clicked. Good: the answer follows
  the real order of events; small text may be too small to read (that is what the next section is for).
- [ ] **A long video.** Attach the 4 minute video and ask for a summary. Good: the frames are spread over the whole video,
  and the answer covers the start, the middle and the end. The send does not freeze the window.
- [ ] **Several videos in one message.** Attach two or three short videos and ask how they differ. Good: each video has its
  own strip, and the answer keeps them apart.
- [ ] **Look at the frames.** A video's strip is one row of frames, each with its time under it, that scrolls sideways (drag
  or use a sideways wheel or trackpad swipe); a strip that doesn't fit shows part of the next frame. Scrolling up and down over
  it still scrolls the chat. Click a frame. Good: a large view opens with that frame, the video's
  name and the time in its title, and `Previous`, `Next` and `Close` buttons. Press the right and left arrow keys. Good: it
  moves to the next and the previous frame, also at the first and the last frame (it stays put, nothing breaks). `Close`
  closes it.
- [ ] **Resize the window.** Drag the window narrower and wider while a chat with a video is open. Good: the strip
  gets as wide as the message allows, the frames stay sharp, and nothing flickers or jumps.
- [ ] **A model that cannot see.** Switch to a model that cannot see images and ask about the video. Good: the model is told
  that there is a video it can't see (its name and length), and the thumbnail is badged `text only`.

## Looking closer

- [ ] **A detail between the frames.** Attach the 4 minute video, which has a number on screen for two seconds somewhere in the
  middle that none of the sent frames show. Ask "Around <the time> a number is shown for a couple of seconds. What is the
  number?" Good: the model calls `watch_video` with the video's name and a short range, no question is asked, a step shows
  the frames it looked at, and the answer is the number.
- [ ] **A video that is only in a folder.** Put a video in the chat's work folder (not attached) and ask "Look at clip.mp4 in the
  work folder: what is in it?" at the Trusted level. Good: the model finds and watches it. At Ask first, a question is shown
  first.
- [ ] **Move the original file.** Attach a video, send it, then move the file to another folder in Finder and ask the model to
  look closer at one part. Good: the chat still shows and sends its frames, and the step says the original file of the
  video is gone. The model then says so instead of guessing.
- [ ] **A second look at the same part.** Ask for the same part again. Good: it runs again only when the earlier frames are no
  longer in the chat; otherwise the model is told it already looked.
- [ ] **Hide a step.** Click `Hide` under a `watch_video` step's frames. Good: the line `Frames hidden · Show` replaces them,
  and `Show` brings them back.

## Long chats and old chats

- [ ] **A follow-up.** After the model answered about a video, ask "And what colour was it at the very start?" Good: the
  answer comes faster than the first one on a GGUF model (it reuses what it already read).
- [ ] **Many messages later.** Keep chatting until the video no longer fits the context. Good: the video goes to the model as a
  short line (`[Earlier video "<name>", <length>, not shown.]`), the replies keep working and the video still shows in the chat.
- [ ] **Reopen the chat.** Quit and reopen Bismuth and open the chat. Good: the video and its strip show as before, with no
  pause while opening.
- [ ] **The phone.** Open the same chat on the phone app. Good: it opens, with the video as a picture (the first frame). Sending a
  video from the phone is not possible yet.
