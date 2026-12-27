---
license: apache-2.0
base_model: CohereLabs/cohere-transcribe-2.0
base_model_relation: quantized
pipeline_tag: automatic-speech-recognition
language: [ar, de, el, en, es, fr, it, ja, ko, nl, pl, pt, vi, zh]
---

# Cohere Transcribe 2 for Vein

Model files for [Vein](https://github.com/AidenGeunGeun/Vein), a transcriber for Apple Silicon Macs. Vein downloads this automatically.
**No other program reads it:** the weights sit in the exact layout Vein's GPU kernels expect. For anything else, use
[Cohere's original](https://huggingface.co/CohereLabs/cohere-transcribe-2.0).

## What was changed

Made from revision `e7a14c47621a0b2f905fe22e42f601ac0e218201` of Cohere's original under the Apache License 2.0. Nothing was trained.

- Most encoder matrices use 8-bit weights with one scale per row. Most decoder matrices use 4-bit weights with a scale and offset per 32
  weights. The rest stays in fp16 or fp32.
- Of the two heads that find each word in the sound, the one with steps of 80 ms is included as Cohere stores it, with its labels in a form
  of ours. The one that refines its times to 10 ms is left out.
- For the Neural Engine, the first 45 of the encoder's 48 layers are included a second time as Core ML models with 8-bit weights. Half of
  their matrices also take 8-bit inputs, except in the form for M1 to M3.

| Error rate (%) | Original (fp32) | Vein, GPU alone | Vein, Neural Engine and GPU |
|---|---|---|---|
| English, FLEURS test, 647 clips, words | 4.39 | 4.48 | 4.46 |
| Korean, FLEURS test, 382 clips, letters | 4.00 | 3.98 | 4.00 |
| Korean with English, HiKE, 1,121 clips, both mixed | 13.95 | 13.84 | 13.92 |
| Korean lectures, 177 parts of up to 35 s, letters | 20.19 | 20.11 | 20.18 |

The lecture captions are tidied, so their row compares the columns rather than true model error. The last column ran 45 layers
of every clip on the Neural Engine; Vein leaves clips under 15 s to the GPU.

## Files

| Files | Size | Contents |
|---|---|---|
| `model/weights.bin`, `index.json`, `vocab.json` | 2.2 GB | everything the GPU needs |
| `model/alignment.bin`, `alignment.json` | 39 MB | when each word is said |
| `model/clip.flac`, `clip.json` | 6 MB | nine minutes of Korean and English with reference text, used by Vein to check its output and tune |
| `encoder/model0` to `model4` | 1.8 GB | nine layers each for the Neural Engine of an M4, M5 or A18 Pro |
| `encoder-fp16/model0` to `model4` | 1.8 GB | the same for M1 to M3 |

Vein downloads one of the two encoders, and `model4` only for chips with a small GPU.

The clip joins sentences from Google's [FLEURS](https://huggingface.co/datasets/google/fleurs) development sets
([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)).

## Making it yourself

You need a [checkout of Vein](https://github.com/AidenGeunGeun/Vein/blob/main/CONTRIBUTING.md#building) with `blood` on your PATH,
[uv](https://docs.astral.sh/uv/), 5 GB of free memory and 13 GB of disk. After `make`:

```sh
export PYTHONPATH=tools
original=$(uv run --project tools hf download CohereLabs/cohere-transcribe-2.0 \
  --revision e7a14c47621a0b2f905fe22e42f601ac0e218201 --quiet)
uv run --project tools python -m convert.quantize ../quantized
blood build vein_pack.main -o build/vein-pack && build/vein-pack ../quantized ../model
uv run --project tools python -m convert.alignment ../model
uv run --project tools python -m eval.speech ../speech fleurs-ko-dev fleurs-en-dev
uv run --project tools python -m convert.clip ../speech ../model
uv run --project tools/coreml tools/coreml/convert.py $original ../encoder    # and --fp16-inputs for ../encoder-fp16
```

Run it with `build/vein transcribe FILE --model ../model`, and add `--layers 36 --neural ../encoder` for the Neural Engine.
