# Third-party notices

This document lists bundled fonts, dependencies, and model attribution for gob.lin.

## Bundled brand fonts

- Workbench — Copyright 2021 The Workbench Project Authors; SIL Open Font License 1.1. [Source and licence](https://github.com/google/fonts/tree/main/ofl/workbench). See `Workbench-OFL.txt`.
- VT323 — Copyright 2011 The VT323 Project Authors; SIL Open Font License 1.1. [Source and licence](https://github.com/google/fonts/tree/main/ofl/vt323). See `VT323-OFL.txt`.
- Press Start 2P — Copyright 2012 The Press Start 2P Project Authors, with Reserved Font Name "Press Start 2P"; SIL Open Font License 1.1. [Source and licence](https://github.com/google/fonts/tree/main/ofl/pressstart2p). Bundled unmodified for the Insights word cloud. See `PressStart2P-OFL.txt`.

The original goblin sprites come from the owner's gob.lin brand kit. Only visual assets and fonts are reused from that kit.

## Speech runtime

- FluidAudio by FluidInference — exact version 0.17.7, Apache License 2.0. [Pinned source and licence](https://github.com/FluidInference/FluidAudio/tree/v0.17.7). Goblin uses its local Core ML ASR runtime; the optional NeMo binary/text-processing trait is disabled. The complete upstream licence and bundled third-party notices (including fastcluster) are retained in `FluidAudio-Notices/`, copied into the app bundle. Upstream source is unmodified.
- NVIDIA Parakeet TDT v3 — Creative Commons Attribution 4.0. [Model card and attribution](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3). Models must be downloaded at runtime, never committed. Goblin uses the [FluidInference Core ML conversion](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml), with the int8 encoder, from NVIDIA's original model. We do not modify those downloaded components. Model weights are acquired separately and stay outside Git. The original and conversion model cards and complete [CC BY 4.0 licence](https://creativecommons.org/licenses/by/4.0/) are retained in the bundled `FluidAudio-Notices` assets.


- WhisperKit (Argmax OSS Swift) — exact version 1.1.1, MIT. Only the WhisperKit library product is linked. Upstream code is unmodified. The complete MIT license and upstream third-party notices, including the Apache 2.0 notice for incorporated Hugging Face swift-transformers code, are retained in the bundled Speech-Notices assets. [Pinned SDK source](https://github.com/argmaxinc/argmax-oss-swift/tree/v1.1.1).
- OpenAI Whisper Tiny, Base, Small, Medium, their English-only variants, Large v3 Turbo and Large v3 — use the [Argmax Core ML conversions](https://huggingface.co/argmaxinc/whisperkit-coreml) under MIT and separately acquired [OpenAI tokenizers](https://huggingface.co/openai/whisper-large-v3) whose repository metadata identifies Apache 2.0. The complete MIT and Apache 2.0 texts and original/conversion model cards are retained in Speech-Notices. Models and tokenizers are downloaded at immutable revisions and are unmodified; no weights are committed or bundled.


- Parakeet Redux and Ultra by moondream — CC BY 4.0, derivatives of NVIDIA Parakeet v3. [Redux original](https://huggingface.co/moondream/parakeet-redux), [Ultra original](https://huggingface.co/moondream/parakeet-ultra). Uses unmodified [Redux](https://huggingface.co/FluidInference/parakeet-redux-coreml) and [Ultra](https://huggingface.co/FluidInference/parakeet-ultra-coreml) Core ML conversions by FluidInference. Original/conversion cards are retained in Speech-Notices; the full CC BY 4.0 text is in FluidAudio-Notices.
- Phonon-2 by Fermion Research — CC BY 4.0, an English retraining of NVIDIA Parakeet v3. [Original model](https://huggingface.co/FermionResearch/Phonon-2), [Core ML conversion](https://huggingface.co/FluidInference/phonon-2-coreml). The fixed `Encoder_sparse-g8.mlmodelc` bundle is placed locally at the SDK's `Encoder.mlmodelc` filename; its bytes are unmodified. The upstream LICENSE, NOTICE with training attribution, and both cards are retained in Speech-Notices.
- NVIDIA Parakeet TDT-CTC 110M — CC BY 4.0. The selectable English transducer uses [FluidInference's TDT Core ML conversion](https://huggingface.co/FluidInference/parakeet-tdt-ctc-110m-coreml). The transducer conversion card is in Speech-Notices; original NVIDIA attribution and the full CC BY 4.0 text are in FluidAudio-Notices. Downloaded weights are unmodified.
- SenseVoice Small by FunAudioLLM / Alibaba — [FunASR Model Open Source License Agreement 1.1](https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE). Uses FluidInference's [INT8 Core ML conversion](https://huggingface.co/FluidInference/sensevoice-small-coreml) of [SenseVoiceSmall](https://huggingface.co/FunAudioLLM/SenseVoiceSmall), unmodified. The complete model license and original/conversion cards are retained in Speech-Notices.
- NVIDIA Nemotron 3.5 ASR Streaming 0.6B — [OpenMDW-1.1](https://openmdw.ai/license/1-1/). Uses FluidInference's [multilingual Core ML conversion](https://huggingface.co/FluidInference/Nemotron-3.5-ASR-Streaming-Multilingual-0.6b-CoreML) of [NVIDIA's original model](https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b), unmodified. The complete OpenMDW-1.1 text and original/conversion cards are retained in Speech-Notices.
- NVIDIA Nemotron 3 Diarization — [OpenMDW-1.1](https://openmdw.ai/license/1-1/). Meetings separates a call's voices with FluidInference's [Core ML conversion](https://huggingface.co/FluidInference/nemotron-3-diarization-coreml) of [NVIDIA's original model](https://huggingface.co/nvidia/Nemotron-3-Diarization), unmodified, downloaded at an immutable revision the first time a meeting is processed. The complete OpenMDW-1.1 text and original/conversion cards are retained in Speech-Notices.
- LocalVQE by Richard Palethorpe (localai-org) — Apache License 2.0, a derivative of DeepVQE. [Upstream source](https://github.com/localai-org/LocalVQE), [original weights](https://huggingface.co/LocalAI-io/LocalVQE). After a call ends, Meetings takes the call's own sound out of the microphone track with the v1.3 256 ms file of FluidInference's [Core ML conversion](https://huggingface.co/FluidInference/localvqe-coreml), unmodified, run by FluidAudio 0.17.7 and downloaded at an immutable revision the first time a call is processed. The conversion's licence (with its copyright line) and both cards are retained in Speech-Notices.

## Recordings transcribers

Two separate programs inside the app transcribe recordings with Cohere Transcribe when someone chooses one of its models. `scripts/build-transcriber.sh` builds both. `goblin-transcriber` is for the larger model, from our `Helpers/Transcriber` and these pinned dependencies:

- Vein's speech engine by Aiden Kim — commit `a6f04d70388ec2e7551e43423f87e11fca3e6cf2`, MIT. [Pinned source](https://github.com/AidenGeunGeun/Vein/tree/a6f04d70388ec2e7551e43423f87e11fca3e6cf2). Only its engine and Metal kernels are built, unmodified; its app, fonts and updater are not. The part that finds each word in the sound is rewritten from Hugging Face Transformers (Cohere, Hugging Face; Apache License 2.0).
- Blood's standard library — version 0.0.26, Copyright (c) 2026 Anomaly, MIT. [Source](https://github.com/anomalyco/blood/tree/v0.0.26). It is compiled into the program, with Żmij (MIT), a step of Dragonbox (Apache License 2.0 with LLVM Exceptions), constants from FDLIBM and tables from Unicode (Unicode License V3). The compiler is used while building only and isn't distributed.
- Cohere Transcribe 2.0 by Cohere — Apache License 2.0. [Original model](https://huggingface.co/CohereLabs/cohere-transcribe-2.0). Uses the [quantized conversion for this engine](https://huggingface.co/AidenGG/vein) with its changed weights and Core ML encoder, downloaded at an immutable revision when someone chooses the model; we don't modify it, and no weights are committed or bundled. Its check clip is cut from Google's [FLEURS](https://huggingface.co/datasets/google/fleurs), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

`goblin-transcriber-nano` is for the Nano model, from our `Helpers/TranscriberNano` and these:

- cohere-metal by Bradley Farquharson — commit `7751b76f18fb2db27aea3417a72740ee1e74e704`, MIT. [Pinned source](https://github.com/BradleyFarquharson/cohere-metal/tree/7751b76f18fb2db27aea3417a72740ee1e74e704). Its library and Metal kernels are built unmodified. The part that finds each word in the sound is ported from Hugging Face Transformers (Cohere, Hugging Face; Apache License 2.0) and from torchaudio (BSD 2-Clause).
- Vein's speech engine by Aiden Kim, MIT, at commit [`d1266a626fa3879c56c73dcfeb9b379786b5c2b6`](https://github.com/AidenGeunGeun/Vein/tree/d1266a626fa3879c56c73dcfeb9b379786b5c2b6). `Helpers/TranscriberNano/Sources/goblin-transcriber-nano/Sound.swift` tells sound from silence with its rules and levels, adapted from `engine/audio/split.blood`.
- Cohere Transcribe 2.0 Nano by Cohere — Apache License 2.0. [Original model](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano). Uses a [conversion for this engine](https://huggingface.co/GivAlz/cohere-transcribe-2.0-nano-cohere-metal) with 16-bit weights, downloaded at an immutable revision when someone chooses the model; we don't modify it, and no weights are committed or bundled. Its check clip comes from the original model's page and is cut from Google's [FLEURS](https://huggingface.co/datasets/google/fleurs), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

The engines' licences, Vein's complete notices, torchaudio's licence, the model cards and the Apache 2.0 text are retained in the bundled Speech-Notices assets.

## Updates

The GitHub Releases updater uses Foundation, Security and macOS system utilities.
No third-party updater framework or model weights are bundled.
