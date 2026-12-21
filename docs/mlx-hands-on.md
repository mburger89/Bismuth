# MLX engine hands-on checklist

Bismuth can run MLX models (Apple's own format, from the Hugging Face cache or LM Studio) next to GGUF models. A second helper, `bismuth-engine-mlx`, runs them; only one helper is alive at a time. Each step says what to do and what "good" looks like. Use a small MLX model such as `mlx-community/Qwen3.5-4B-MLX-4bit` and a small GGUF model.

## 1. MLX models appear

1. Open the model picker.
   - Good: the MLX model is listed with an "MLX" tag, from the Hugging Face cache and from LM Studio's models folder. GGUF models have no tag.
   - Good: a GGUF file in the Hugging Face cache is not listed (that is on purpose, see the follow-ups).
2. Check the fit badge next to the MLX model.
   - Good: it shows fits or does not fit for your memory, like a GGUF model.

## 2. Chat streams

1. Pick the MLX model and send "Tell me a short story about a fox."
   - Good: the model loads (a second or two for a 4B model), then words stream in smoothly and the reply finishes with the speed shown.

## 3. Stop

1. Send a request for a very long story, then press Stop while it streams.
   - Good: it stops within a moment and the text so far stays. You can send the next message.
2. Press Stop during the first second of a long prompt (a big pasted text).
   - Known: the stop lands after the prompt has been read, not before (see the follow-ups).

## 4. Thinking, on and off

1. In the model settings, turn thinking on and ask "What is 17 times 23?"
   - Good: a thinking card appears and fills, then the answer follows.
2. Turn thinking off and ask again.
   - Good: no thinking card, a direct answer.

## 5. A tool call and the permission prompt

1. Start a chat in a folder with a `notes.txt`, with permissions on "Ask first". Ask "Read notes.txt and summarise it."
   - Good: a permission prompt for `read_file` appears. Allow it; the tool block runs and the answer uses the file's text.
2. Deny it on a second try.
   - Good: the model is told it was refused and answers without the file.

## 6. Switching GGUF and MLX

1. Open Activity Monitor and search for `bismuth-engine`.
2. Load the MLX model, then a GGUF model, then the MLX model again.
   - Good: only one helper is listed at a time (`bismuth-engine-mlx` for MLX, `bismuth-engine` for GGUF). The old one is gone before the new one's model loads. Memory drops after each swap.

## 7. Context length

1. Open the MLX model's settings.
   - Good: "Context length" is there, and there is no KV cache setting (MLX has none).
2. Set 16K and load.
   - Good: the model loads; a chat still works.

## 8. The local server

1. Settings, "Serve", switch serving on. Run `curl http://127.0.0.1:11535/v1/models`.
   - Good: the MLX model is listed by its short name.
2. Run `curl http://127.0.0.1:11535/v1/chat/completions -H "Content-Type: application/json" -d '{"model":"<short name>","messages":[{"role":"user","content":"Say hi."}],"max_tokens":64}'`.
   - Good: a JSON reply with text in `choices[0].message.content`.

## 9. An unplugged drive

1. Quit Bismuth. Unplug the drive that holds the Hugging Face cache (or the LM Studio folder). Start Bismuth.
   - Good: the MLX model is still listed, greyed out and marked offline, and cannot be loaded. Plug the drive back in and it comes back.

## 10. The built app runs MLX

1. Run `scripts/bundle-macos.sh`, then `open build/Bismuth.app`.
   - Good: the script ends without an error; `build/Bismuth.app/Contents/Helpers/bismuth-engine-mlx` and `build/Bismuth.app/Contents/Resources/mlx-swift_Cmlx.bundle` exist.
2. In the built app, load the MLX model and chat.
   - Good: it streams exactly as in step 2 (no "metallib" error).
3. Delete `build/Bismuth.app` afterwards.

## 11. Pictures

Use `mlx-community/Qwen3.5-4B-MLX-4bit`. Pictures cost about 1,030 tokens each and are read again on every reply, so expect a slower first token than a text chat.

1. Attach a screenshot or photo of a colour or an object and ask what it shows.
   - Good: the answer describes the picture.
2. Ask the model to read a picture file in the chat's folder with `read_file`.
   - Good: the step shows the picture and the answer describes it.
3. Attach a portrait photo from your phone.
   - Good: the model sees it upright (ask which way up it is).
4. Switch the chat to a model that cannot see (a text-only MLX or GGUF model) and send another message.
   - Good: the model gets the text read from the picture; no error.
