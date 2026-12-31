<p align="center">
  <img src="docs/halogen.jpg" alt="halogen-flash" width="760">
</p>

# halogen-flash-server

**halogen™ is the fastest way to run Qwen3.8-Flash-Next on AMD Strix Halo,
and it is built for agents: deep into a long session, each turn starts
answering in about 1.2 seconds.**

Every kernel is written for this one GPU and this one model family. No
general-purpose runtime, no portability layer, no fallback path. That is why it
can do things a general engine cannot, and why it runs on exactly one piece of
silicon.

| 0.20.7, the default configuration | halogen-flash |
|---|---|
| decode | **100 tok/s** writing code · **70** prose |
| prefill: 8,192 / 32,768 / 131,072-token prompt | **1,983 / 1,876 / 1,796 tok/s** |
| an agent turn, 30,000 to 96,000 tokens of context | **2.1 s** (first token in **1.2 s**) |
| the first turn of a 34,000-token agent prompt, cold | **19 s** |
| decode: editing code / an agent's tool call / six other languages | **121 / 88 / 67 tok/s** |

**What each row is.** The agent turns are three sessions of a coding agent
fixing a bug in a Python repository: each turn sends the whole conversation
back with the model's last tool call and a tool result of 800 to 3,000
tokens appended, and the time runs from the request to the last byte of the
answer, on the client's clock (the median over the three sessions, about 85
tokens of answer each). Decode is measured on the kind of text each row names.
Prefill is the image's own `sweep`, on a
synthetic prompt; real text through the chat template runs slower, which is
why the cold first turn takes 19 s for 34,000 tokens.

All of it is the published 0.20.7 image at its defaults (the v2 checkpoint,
the prompt cache on, greedy, thinking off) on an AMD Ryzen AI Max+ 395 with
128 GB, at about 85 W of sustained package power. [Measured](docs/performance.md#measured) has
every number for both checkpoints. The prefill rows, and a decode mean over
ten prompt shapes, reproduce with one command from the image
([how](docs/performance.md#served-throughput-end-to-end-over-http)); the agent turns and the
decode by kind of text are measured from the client side, over the same
OpenAI-compatible API you use. Prefill barely decays with depth: 131,072
tokens run at 96% of the 32,768 rate.

**Precision: 4.16 bpw** across the trunk, the experts and the draft head of
the default checkpoint (v2), or 5.25 bpw across all 179.55B parameters with
the FP8 n-gram lookup table counted in. Both are measured from the files
rather than quoted from a format name. [`docs/QUANT.md`](docs/QUANT.md) gives
the breakdown by tensor family, so it can be checked with arithmetic rather
than taken on trust.

At temperature 0, output is byte-identical to serial greedy decode.
Speculation here is a pure speed optimization, verified on every release, not
a quality trade. Since 0.6.0 there are two draft sources, the model's own
draft head and the request's own text (prompt lookup), and the guarantee
covers both. Since 0.22.0 prompt lookup also drafts under sampling, and the output
distribution stays exactly the one you get without it.

**Qwen3.8-27B** runs in the same image: put `qwen38-27b-ht4.hgn` (12.8 GiB) in your models folder and name it with
`HALOGEN_CHECKPOINT`. Decode 37.9 tok/s on one request with drafting (15.1 without), prefill 578 / 605 / 530 tok/s at 2,048 /
8,192 / 32,768 tokens, measured on the published image at its defaults on three machines, the mean (see
[Measured](docs/performance.md#0210-qwen38-27b-new-and-flash-next-unchanged)). Images and LoRA adapters work on it too;
[the Qwen3.8-27B page](docs/qwen3.8-27b.md) has the files and the setup.

**Qwen4-35B-A3B** runs in the same image, and reads images since 0.22.2: put
`qwen4-35b-a3b-ht4.hgn` (18.4 GB), its lookup table and its draft head from `peonist-ai/halogen-qwen4-35b-a3b-ht4` in your
models folder and name the checkpoint with `HALOGEN_CHECKPOINT`. It is built for many sessions at once: 436 tok/s in total
at 64 streams and 161 tok/s on one stream (greedy), prefill about 3,400 / 3,300 tok/s at 8,192 / 32,768 tokens, measured
on the published image with `HALOGEN_KV_SLOTS=64` for the 64 streams (see
[Measured](docs/performance.md#0220-qwen4-35b-a3b-new-flash-next-qwen38-27b)).
A 5-bit checkpoint (23.4 GB), closer to the original model, is in `peonist-ai/halogen-qwen4-35b-a3b-ht5` since 0.24.0.
[The Qwen4-35B-A3B page](docs/qwen4-35b-a3b.md) has the files and the setup.

0.27.1: the Loom 3D route works beside NPU models, a broken tool call on a Loom program is an error instead of an answer, and `halogen quant` makes the 5-bit Qwen4-35B-A3B format ([CHANGELOG](CHANGELOG.md)). Since 0.27.0: LoRA adapters on Loom programs, picked per request, and more room for reasoning in short Loom replies ([CHANGELOG](CHANGELOG.md)). Since 0.26.0: Loom programs can make a 3D model from several pictures and keep room for the answer in short replies, a change aimed at engine exits on Linux 7.3.9 and later, and the server reconnects to its engine by itself ([CHANGELOG](CHANGELOG.md)). Since 0.25.0: Loom programs that make music, sound effects, speech, images and 3D models, or transcribe speech, now open; simultaneous image requests no longer freeze one ([CHANGELOG](CHANGELOG.md)). Since 0.24.2: Loom programs use the server's request defaults, keep the cache when an image is added, and take required tool calls and thinking budgets; faster first token on short Qwen4-35B-A3B prompts ([CHANGELOG](CHANGELOG.md)). Since 0.24.0: a 5-bit Qwen4-35B-A3B checkpoint, closer to the original model, and a newly trained block drafter ([CHANGELOG](CHANGELOG.md)). Since 0.23.13: faster Qwen4-35B-A3B prefill and decode ([CHANGELOG](CHANGELOG.md)). Since 0.23.12: on Loom programs, requests that share a prompt read it once, and streaming, disconnects and metrics are fixed ([CHANGELOG](CHANGELOG.md)). Since 0.23.11: for Loom programs, an optional prompt cache on disk that survives restarts, and several fixes ([CHANGELOG](CHANGELOG.md)). Since 0.23.10: faster Qwen4-35B-A3B long prompts, Qwen4-35B-A3B's draft acceptance figure no longer reads above 100%, and Loom programs honor the slot count and no longer stop under extra load ([CHANGELOG](CHANGELOG.md)). Since 0.23.9: faster Qwen4-35B-A3B drafting on prose and long prompts, and a fix for an engine exit on short replies with thinking on ([CHANGELOG](CHANGELOG.md)). Since 0.23.8: faster Qwen4-35B-A3B prefill on long prompts ([CHANGELOG](CHANGELOG.md)). Since 0.23.7: fixes a Qwen4-35B-A3B crash with sampled tool-calling sessions under load, and Loom programs can return token logprobs (opt-in) ([CHANGELOG](CHANGELOG.md)). Since 0.23.6: Qwen4-35B-A3B drafts faster with a block drafter, alone and with several sessions at once; greedy replies are unchanged ([CHANGELOG](CHANGELOG.md)). Since 0.23.5: four reported problems are fixed (JSON schema replies on Qwen4-35B-A3B with many sessions at once, the disk prompt cache on Qwen4-35B-A3B, the model field, string-or-list tool arguments) ([CHANGELOG](CHANGELOG.md)). Since 0.23.4: Qwen4-35B-A3B serves many sessions at once faster and with less waiting, with the same greedy replies ([CHANGELOG](CHANGELOG.md)). Since 0.23.3: six reported problems are fixed (tool search on Qwen4-35B-A3B, reasoning on `/v1/responses`, opt-in CORS, cache and pool metrics, opt-in schema keywords, an opt-in table warm-up), Qwen4-35B-A3B serves eight sessions at once by default as 0.23.0 announced, and reads prompts faster with the same output (about 9 to 10% at 32,000 tokens; [Measured](docs/performance.md#0233-qwen4-35b-a3b-prompt-processing), [CHANGELOG](CHANGELOG.md)). Since 0.23.2: Qwen4-35B-A3B drafts for up to 64 sessions at once (about 18% more tokens per second at 16 sessions, greedy) and decodes faster with the same replies; set `HALOGEN_KV_SLOTS` (for example to 16 or 32) to serve that many sessions ([Measured](docs/performance.md#0232-qwen4-35b-a3b-with-many-sessions-at-once)). Since 0.23.1: `/metrics` and `/slots` count prompt processing while it runs, for every request ([CHANGELOG](CHANGELOG.md)). Since 0.23.0: Loom programs run inside the server ([Loom programs](docs/loom.md)); Qwen4-35B-A3B prefills long prompts faster and serves eight sessions at once by default; five reported problems are fixed ([CHANGELOG](CHANGELOG.md)). Since 0.22.4: Qwen4-35B-A3B drafts with a new, faster draft head (`qwen4-35b-a3b-drafter-v2.hgn`; decode about 4% faster
at 1 session, [CHANGELOG](CHANGELOG.md)). Since 0.22.3 Qwen4-35B-A3B samples with Qwen's own settings when a client
sends none. Since 0.22.2 Qwen4-35B-A3B reads images: put `qwen4-35b-a3b-vision.hgn` beside the
checkpoint and add `-e HALOGEN_VISION_TOWER=1` ([Images](docs/images.md)). Since 0.22.1 `halogen quant` turns
your own fine-tune of Qwen4-35B-A3B or Flash-Next into a halogen checkpoint calibrated on your text
([Quantize your own fine-tune](docs/quantize.md)).

Since 0.7.0 the engine also opens a **llama.cpp GGUF** of this model directly:
point it at the file you already have (unsloth's `UD-IQ4_XS`, say) and it
runs on these kernels, with the same speculation and the same identity
guarantee, and no conversion step. See [Bring your own
GGUF](docs/gguf.md#bring-your-own-gguf) for which files, and for the numbers.

There is a [Discord](https://discord.gg/bcm6QknaV6) for questions, for
numbers from your own box, and for comparing setups. Bugs and regressions go
to [issues](https://github.com/peonist-ai/halogen-flash-server/issues), where
the changelog can credit them. See [Community](#community).

---

## Documentation

The full documentation is the [`docs/`](docs/) tree, one page per task. It is
also hosted with search at
[peonist-ai.github.io/halogen-flash-server](https://peonist-ai.github.io/halogen-flash-server/).
For an AI agent: [`llms.txt`](llms.txt) maps every page in one fetch, and
[`AGENTS.md`](AGENTS.md) is the short playbook for deploying, driving or
debugging the server.

| | |
|---|---|
| **[Quickstart](docs/getting-started.md)** | first run on a Strix Halo box, weights included |
| **[Give it a machine of its own](docs/host-setup.md)** | what the server holds; [recipes if you must share it](docs/host-setup.md#if-you-must-share-it) |
| **[API reference](docs/api.md)** | every endpoint, conventions, status codes |
| Clients | [Codex (Responses API)](docs/codex.md) · [Claude Code (Messages API)](docs/claude-code.md) · [agent harnesses](docs/agent-harness.md) · [sessions: keep, fork, join](docs/sessions.md) |
| Requests | [sampling](docs/sampling.md) · [images](docs/images.md) · [token budgets](docs/token-budgets.md) · [as a classifier](docs/classifier.md) · [agent guard (preview)](docs/agent-guard.md) |
| **[Configuration](docs/configuration.md)** | [cache modes](docs/configuration.md#choosing-a-cache-mode), [the KV pool](docs/configuration.md#context-and-memory-one-kv-pool-several-conversations), [disk cache](docs/configuration.md#prompt-cache-on-disk-resume-a-conversation-after-a-restart), [1M context](docs/configuration.md#1m-context-opt-in-and-a-different-configuration), [attention budget](docs/configuration.md#attention-budget-opt-in-and-a-different-configuration), [API key](docs/configuration.md#api-key-require-one-on-the-api-port-opt-in), [request records](docs/configuration.md#request-records-a-log-of-what-your-clients-send-opt-in) |
| Checkpoints | [precision](docs/precision.md) · [bring your own GGUF](docs/gguf.md) · [measuring a checkpoint](docs/checkpoint-tools.md) · [QUANT.md](docs/QUANT.md) |
| Numbers | **[measured](docs/performance.md)** · [quality: what is measured, and what is not](docs/quality.md) |
| NPU | [small models on the NPU](docs/npu-small-models.md) · [host details](docs/NPU.md) |
| **[Troubleshooting](docs/troubleshooting.md)** | will not start, hangs at pool reservation, crawls on long prompts, Fedora/SELinux, [the host settings measured on](docs/troubleshooting.md#the-host-settings-these-numbers-were-measured-on) |
| Reference | [every flag](docs/FLAGS.md) · [classify endpoint](docs/CLASSIFY.md) · [what this release is not](docs/limits.md) |

## Quickstart

```bash
mkdir -p ~/halogen-models
podman run --rm -p 8731:8731 \
  --device /dev/kfd --device /dev/dri --group-add keep-groups \
  --ipc=host --ulimit memlock=-1:-1 \
  -e HALOGEN_DOWNLOAD=peonist-ai/halogen-qwen3.8-flash-next \
  -v ~/halogen-models:/models \
  ghcr.io/peonist-ai/halogen-flash-server:0.27.1
```

The weights come from
[peonist-ai/halogen-qwen3.8-flash-next](https://huggingface.co/peonist-ai/halogen-qwen3.8-flash-next)
on Hugging Face; each NPU model's repository is listed on the
[NPU page](docs/NPU.md#where-the-files-are).

One condition first: **set the BIOS carve-out (UMA frame buffer) to its
minimum**, not Auto: this engine wants host RAM, not dedicated VRAM. The
[Quickstart](docs/getting-started.md) covers that, Docker, the compose
file, and upgrading from an older checkpoint.

### Flint preview

A separate image serves RecursiveSI's Flint (40B mixture-of-experts, about
2.5B active, Apache-2.0) as a preview; `:latest` above is unchanged. On first
start it downloads Flint 1.1's int4 weights (about 25 GB) into
`~/halogen-models` and checks them against the tested revision:

```bash
podman run --rm -p 8731:8731 \
  --device /dev/kfd --device /dev/dri --group-add keep-groups \
  --ipc=host --ulimit memlock=-1:-1 \
  -e HALOGEN_SERVE_MODEL=flint \
  -v ~/halogen-models:/models \
  ghcr.io/peonist-ai/halogen-flash-server:0.21.0-flint-preview
```

The preview image is built from 0.21.0 and does not carry later fixes. To
serve the first Flint instead, add `-e HALOGEN_FLINT_CHECKPOINT=/models/flint-int4`.

It is a preview: prefill slows past roughly 80-90k tokens of context, and
speculative decoding is opt-in (`HALOGEN_FLINT_SPEC=1`) and greedy-only.
Speeds, options and limits: [Flint preview](docs/flint-preview.md).

### Inkling-2-Mini preview

A separate image tag serves Thinking Machines Lab's Inkling-2-Mini (Apache-2.0,
with the model's Acceptable Use Policy) as a preview, with image input and the
model's full 1,048,576-token context; `:latest` above is unchanged. Download
the converted weights (about 19 GB), then start it:

```bash
hf download peonist-ai/halogen-inkling-2-mini --local-dir ~/halogen-models

podman run --rm -p 8731:8731 \
  --device /dev/kfd --device /dev/dri --group-add keep-groups \
  --security-opt seccomp=unconfined --ipc=host --ulimit memlock=-1:-1 \
  -v ~/halogen-models:/models:ro \
  ghcr.io/peonist-ai/halogen-flash-server:0.20.7-inkling-preview
```

It is a preview: no generative benchmark was run on it, it serves
`/v1/chat/completions` and `/v1/models` only, and stop strings, logprobs and
the penalties are refused for now.
Speeds, options and limits: [Inkling-2-Mini preview](docs/inkling-preview.md).

---

## Community

- **[Discord](https://discord.gg/bcm6QknaV6)** for questions, setup help,
  numbers from your own machine, and comparisons with other runtimes. If you
  have run a benchmark against this server, post the command and the curve.
  A result from a box we do not own is worth more to us than one from ours.
- **[Issues](https://github.com/peonist-ai/halogen-flash-server/issues)** for
  bugs and regressions. [CONTRIBUTING.md](CONTRIBUTING.md) says what to
  include. The changelog credits the report that drove each fix.
- **Security issues** go to the maintainers directly, not to Discord or a
  public issue.

---

## License

The engine is distributed under the terms in [LICENSE.md](LICENSE.md).
Third-party components and their licenses are listed in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md). Model weights are licensed
separately by their original authors.

"halogen" and "Peonist" are trademarks of Peonist, LLC (U.S. application
pending). [TRADEMARKS.md](TRADEMARKS.md) says how the names may be used;
referring to the project, running it, and publishing numbers about it need
no permission.
