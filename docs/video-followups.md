# Video in chats follow-ups

What is not done yet for video in chats, one line each. Add issues from the hands-on pass (`docs/video-hands-on.md`) at the
end of the relevant section, with the model and steps.

## 1. Not supported yet

- [ ] Sound. Only frames are looked at; speech, music and noises are lost. A transcript would need a speech model.
- [ ] WebM and MKV files. Bismuth reads what macOS can open (mp4, m4v, mov, qt, 3gp, avi, mpg, mpeg); the others are refused.
- [ ] Videos sent from the phone app, and videos through the local server API. A chat with a video opens on the phone as a
  chat with a picture.

## 2. Engines and models

- [ ] MLX: when a picture comes after a video in one request, each moment goes as its first frame only (the library takes
  all pictures before all videos, so the two kinds would swap places). The price is the same, the detail is less. A real fix
  needs the library to take media in the order of the prompt.
- [ ] MLX has no prompt cache, so a video is read again on every reply.
- [ ] Only Qwen vision models merge the two frames of a moment. Other vision models get the first frame as a picture; that
  path is unit-tested but has not been run on a real model.
- [ ] Qwen2-VL and Qwen2.5-VL on MLX get each moment as its first frame, as a picture; this was checked with the library's
  own code, not with a model.
- [ ] Gemma 4 folders on MLX run as text-only models (the library's one-pass picture reading can run the helper out of
  memory), so a video sent to one is a text line. GGUF Gemma 4 with video is untried.
- [ ] Several videos in one message share half of the context (each gets the smaller of a quarter of it and an equal share
  of what the message's pictures leave).
- [ ] The cost estimate of a frame can be up to 14 tokens too high when a side lands exactly half way between two tokens
  (the library rounds half to even, the estimate rounds half up). The real count replaces it after a send.
- [ ] On GGUF the cache count after a follow-up is in positions, not tokens, so it is lower than the prompt token count.

## 3. Looking closer (`watch_video`)

- [ ] The tool is offered with every model that can see, even in a chat with no video (about 100 to 160 tokens in each
  request). Offering it only once a video exists would save those tokens but changes the start of the prompt once, so
  the engine's cache is lost for that chat once.
- [ ] Times past an hour. The tool's `start` and `end` are strings described as "in seconds (2:17 is 137)", which made "around
  2:17" work on both engines (10 of 10 right on Qwen3.5 9B GGUF, 10 of 10 on Qwen3.5 4B MLX; it was 0 of 5 and 1 of 5 with the
  old "in seconds" number fields). On an 80 minute clip with the time given as 1:07:17, the same wording was right in 3 of 5
  (GGUF) and 4 of 5 (MLX) chats: models mis-add hours into seconds (6437 for 4037), and "That part is outside the video."
  does not say how long the video is. Wordings that ask for `m:ss` did better there (4 of 5 right) but worse for "137
  seconds in". The tool accepts numbers, numeric strings, `m:ss` (minutes may pass 59) and `h:mm:ss`.
- [ ] After `watch_video` ran, a follow-up on GGUF (Qwen3.5 9B) re-reads the whole prompt: 0 of about 8,700 tokens came from the
  cache and the first token took 22 to 23 s, longer than the first answer (10 to 12 s). The engine keeps one checkpoint for a
  hybrid model, taken just before the task card of the last request; the follow-up's prompt differs from it earlier (the older
  turns are rendered once more, now that they are no longer the newest), so nothing can be reused. Pictures read with
  `read_file` may do the same.
- [ ] A model that repeats the same call is paused by the loop guard ("The model is repeating itself").
- [ ] A call from a model that cannot see (from old history) still runs and stores frames; they are shown as
  "[Earlier video frames, not shown.]".
- [ ] Frames of a call that a retry or an edit removed are deleted with it. Frames of a call the model repeated within one
  answer stay on disk until the chat is deleted.

## 4. Speed and storage

- [ ] Adding a video through the terminal waits for the whole intake (about 1 to 2 seconds) before it answers.
- [ ] Frames are small pictures kept in the chat's attachment folder; there is no limit on how many videos a chat can hold
  apart from the 8 per message.

## 5. Test flake watch

Load-sensitive, not linked to video. Re-run once on a failure; any other failure is real.

- [ ] `HiddenBrowserTests.neverQuietTimesOut` and `HiddenBrowserTests.timersAndAnimationFramesRunWhileHidden` (fail on master too).
