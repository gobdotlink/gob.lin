# What Vein is built from

Vein is under the [MIT licence](LICENSE). This is the work of others that it carries.

In the app and in the repository:

| What | Where | Whose |
|---|---|---|
| Pretendard | `app/Fonts`, in the app `Fonts` | Copyright (c) 2021, Kil Hyung-jin, with Reserved Font Name Pretendard. [SIL Open Font License 1.1][font] |
| How words are laid over the sound, from [Transformers](https://github.com/huggingface/transformers) | `engine/align`, rewritten and changed | Cohere, Hugging Face. [Apache 2.0][apache], in the app `Resources/LICENSE-Apache-2.0.txt` |
| [Blood](https://github.com/anomalyco/blood)'s standard library | compiled into the programs | Copyright (c) 2026 Anomaly. MIT |
| Żmij, which writes numbers | part of that library | Copyright (c) 2025 Victor Zverovich. MIT |
| Dragonbox, for one step of that | part of that library | Copyright 2020-2025 Junekey Jeon. Apache License 2.0 with LLVM Exceptions |
| FDLIBM, constants for logarithms | part of that library | Copyright (C) 1993 by Sun Microsystems, Inc. [Its notice](#fdlibm) |
| Tables of Unicode | part of that library | Copyright © 1991-2026 Unicode, Inc. Unicode License V3 |

In the released app only:

| What | Where | Whose |
|---|---|---|
| [Sparkle](https://sparkle-project.org) 2.11.1, which puts a newer Vein in place, without its other languages | `Frameworks` | Copyright (c) 2006-2013 Andy Matuschak and others. MIT; that and the licences of what it carries are in the app's `Resources/Sparkle-LICENSE` |

In the repository only:

| What | Where | Whose |
|---|---|---|
| Reading of the weights, from [cohere-metal](https://github.com/BradleyFarquharson/cohere-metal) | `tools/convert`, `bench/patches/cohere-metal-*` | Copyright (c) 2026 Bradley Farquharson. MIT |
| The lines around a changed number of threads | `bench/patches/*-six-threads.patch` | [CrispASR](https://github.com/CrispStrobe/CrispASR): Copyright (c) 2023-2026 The ggml authors. [cohere-asr.c](https://github.com/antirez/cohere-asr.c): Copyright (c) 2026 Salvatore Sanfilippo. [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp): Copyright (c) 2026 The transcribe.cpp authors. MIT |
| How a benchmark loads it, from [cohere-transcribe-mlx](https://github.com/illusion77/cohere-transcribe-mlx) | `bench/drivers/mlx_engines.py` | Copyright (c) 2026 illusion77. MIT |
| Rules for comparing words, from [HiKE](https://github.com/ThetaOne-AI/HiKE) | `tools/eval/metrics.py`, rewritten and changed | ThetaOne AI. [Apache License 2.0][apache] |

[font]: https://github.com/AidenGeunGeun/Vein/blob/main/app/Fonts/LICENSE.txt
[apache]: https://github.com/AidenGeunGeun/Vein/blob/main/tools/LICENSE-Apache-2.0.txt

The app downloads its model, which is not in this repository. It is made from
[Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) by Cohere, under the Apache License 2.0, with changed weights.
Its check clip is cut from [FLEURS](https://huggingface.co/datasets/google/fleurs) by Google, under
[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). [Its page](https://github.com/AidenGeunGeun/Vein/blob/main/tools/pack/model-page.md) says how both were made.

Ideas came from cohere-metal, for some kernels, and from [ane-dictate](https://github.com/avion23/ane-dictate), for two measured rules of
the Neural Engine.

## MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## FDLIBM

Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.

Developed at SunPro, a Sun Microsystems, Inc. business.
Permission to use, copy, modify, and distribute this software
is freely granted, provided that this notice is preserved.

## Unicode License V3

NOTICE TO USER: Carefully read the following legal agreement. BY
DOWNLOADING, INSTALLING, COPYING OR OTHERWISE USING DATA FILES, AND/OR
SOFTWARE, YOU UNEQUIVOCALLY ACCEPT, AND AGREE TO BE BOUND BY, ALL OF THE
TERMS AND CONDITIONS OF THIS AGREEMENT. IF YOU DO NOT AGREE, DO NOT
DOWNLOAD, INSTALL, COPY, DISTRIBUTE OR USE THE DATA FILES OR SOFTWARE.

Permission is hereby granted, free of charge, to any person obtaining a
copy of data files and any associated documentation (the "Data Files") or
software and any associated documentation (the "Software") to deal in the
Data Files or Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, and/or sell
copies of the Data Files or Software, and to permit persons to whom the
Data Files or Software are furnished to do so, provided that either (a)
this copyright and permission notice appear with all copies of the Data
Files or Software, or (b) this copyright and permission notice appear in
associated Documentation.

THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY
KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF
THIRD PARTY RIGHTS.

IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE
BE LIABLE FOR ANY CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES,
OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS,
WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION,
ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THE DATA
FILES OR SOFTWARE.

Except as contained in this notice, the name of a copyright holder shall
not be used in advertising or otherwise to promote the sale, use or other
dealings in these Data Files or Software without prior written
authorization of the copyright holder.
