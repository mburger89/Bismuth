# Adding models by hand: hands-on checklist

Bismuth lists models it finds in LM Studio, Hermes, Ollama and the Hugging Face cache. You can add other places yourself. Each step says what to do and what "good" looks like. Use a small GGUF file kept outside those folders, an MLX model folder, and a folder holding a few GGUF files.

## 1. Add a file

1. Open the model picker and choose Add model… at the bottom.
   - Good: the picker closes and a file dialog opens that shows GGUF files and folders; its button says Add.
2. Choose the GGUF file.
   - Good: the picker opens again with the model in the list.
3. Open Settings › Models.
   - Good: the file is under Added by you, with its path (home as ~) and "1 model".

## 2. Add a folder, and an MLX folder

1. In Settings › Models choose Add… and pick the folder of GGUF files.
   - Good: the status shows the number of models; GGUF files with no chat template are counted as "other files left out".
2. Add an MLX model folder.
   - Good: it shows "1 model" and the model is listed with the MLX tag.
3. Add a folder with no models.
   - Good: a sentence says why, and nothing is added to the picker.
4. Pick several things in one dialog, one of them wrong (a text file).
   - Good: the right ones are added and the problem is shown in a line of its own.

## 3. Unplug and replug

1. Add a folder on an external drive, then eject the drive and open the picker.
   - Good: its models are still listed, shown as offline; Settings › Models says "Not found. The drive may be disconnected, or it was moved."
2. Plug the drive back in and open the picker again.
   - Good: the models are usable again and the status shows the count.

## 4. Remove

1. In Settings › Models choose Remove next to a place.
   - Good: the place and its models go from the lists; the files are still on disk.

## 5. The phone

1. With the phone paired, add a model by hand.
   - Good: the phone lists it too, with no further steps.
