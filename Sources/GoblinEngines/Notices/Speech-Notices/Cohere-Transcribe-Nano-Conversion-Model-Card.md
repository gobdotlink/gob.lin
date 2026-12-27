---
license: apache-2.0
base_model: CohereLabs/cohere-transcribe-2.0-nano
base_model_relation: quantized
pipeline_tag: automatic-speech-recognition
language: [ar, de, el, en, es, fr, it, ja, ko, nl, pl, pt, vi, zh]
tags: [cohere-metal, metal, apple-silicon, speech-recognition, word-timestamps]
---
# Cohere Transcribe 2.0 Nano for cohere-metal

[Cohere Transcribe 2.0 Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) by Cohere, converted for [cohere-metal](https://github.com/BradleyFarquharson/cohere-metal), a speech recognition engine for Apple Silicon Macs. It only works with that engine.

Unofficial conversion, not affiliated with Cohere.

## Use

```bash
hf download GivAlz/cohere-transcribe-2.0-nano-cohere-metal --local-dir ~/.cache/cohere-metal/nano
COHERE_METAL_DIR=~/.cache/cohere-metal/nano .build/release/cohere-metal transcribe recording.m4a
```

## Conversion

The model was converted using [`tools/export.py`](https://github.com/BradleyFarquharson/cohere-metal/blob/main/tools/export.py) from the cohere-metal repo, with its default settings (16-bit weights).

To check the download, run `shasum -a 256 -c SHA256SUMS` in its folder.

Accuracy, languages and limitations: see the [original model](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano).

## License

Apache 2.0, like the original.

---

<sub>Versions used: cohere-metal [`6a63cfa`](https://github.com/BradleyFarquharson/cohere-metal/tree/6a63cfa0d53b4153ec0430e861e3fc058f007e48), original model [`d99838e`](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano/tree/d99838e261282b5198596c33d7a106ca66230ff0).</sub>
