---
license: apache-2.0
base_model: CohereLabs/cohere-transcribe-2.0-nano
tags:
  - automatic-speech-recognition
  - cohere-transcribe
  - metal
  - apple-silicon
---

# Cohere Transcribe 2.0 Nano (Metal 4 q8/q4)

Pre-exported `q8` encoder + `q4` decoder Metal 4 bundle (with 10 ms CTC + word-boundary alignment heads) of [`CohereLabs/cohere-transcribe-2.0-nano`](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) for native Swift Metal inference on Apple Silicon (macOS 26+).

Format compatible with [BradleyFarquharson/cohere-metal](https://github.com/BradleyFarquharson/cohere-metal) (`weights.bin`, `index.json`, `vocab.json`, `alignment.json`).
