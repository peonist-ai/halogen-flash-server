# Qwen4-35B-A3B

Since 0.22.0 the same image that serves Qwen3.8-Flash-Next and Qwen3.8-27B also serves **Qwen4-35B-A3B**. The server
picks the engine from the checkpoint file you name, so there is no second image and no mode to set. The other two
models are unchanged.

The model id is `halogen-qwen4-35b-a3b`. It reads images since 0.22.2 (see Images below). Numbers are on
the [Measured](performance.md) page.

## Two checkpoints: 4-bit and 5-bit

| | repository | checkpoint | |
|---|---|---|---|
| 4-bit | [halogen-qwen4-35b-a3b-ht4](https://huggingface.co/peonist-ai/halogen-qwen4-35b-a3b-ht4) | 18.4 GB | the smaller one |
| 5-bit | [halogen-qwen4-35b-a3b-ht5](https://huggingface.co/peonist-ai/halogen-qwen4-35b-a3b-ht5) | 23.4 GB | closer to the original model; halogen 0.24.0 and later |

Each repository is complete on its own. The commands below use the 4-bit one; for the 5-bit one, write `ht5` for `ht4` in
the repository and the checkpoint's name. The lookup table is the same file in both and keeps its `ht4` name. With both
checkpoints in one folder and no `HALOGEN_CHECKPOINT`, the server serves the 4-bit one.

## Getting the files


| file | size | what it is |
|---|---|---|
| `qwen4-35b-a3b-ht4.hgn` | 18.4 GB | the checkpoint, 4 bits a weight (`qwen4-35b-a3b-ht5.hgn`, 23.4 GB, in the 5-bit repository) |
| `qwen4-35b-a3b-ht4-ngram.hgn` | 20.5 GB | the lookup table the model reads at layer 1 |
| `qwen4-35b-a3b-drafter-v2.hgn` | 510 MB | the trained draft head for speculative decoding (0.22.4 and later; 0.22.0 to 0.22.3 use `qwen4-35b-a3b-drafter-v1.hgn`, 56 MB) |
| `qwen4-35b-a3b-dflash2-ht5-mixed.hgn` | 305 MB | the block drafter, trained further by us for this model (0.24.0 and later; optional). `qwen4-35b-a3b-dflash2-mixed.hgn` is the earlier one (0.23.6 and later), used where only it is present. It drafts by default on the 5-bit checkpoint (`HALOGEN_DRAFTER=mtp` uses the draft head instead). On the 4-bit checkpoint the draft head drafts by default since 0.23.13, and `HALOGEN_DRAFTER=block` drafts with this file; 0.23.6 to 0.23.12 used both together. Derived from RadixArk/Qwen4-35B-A3B-Dflash2 (Apache-2.0, its license is in the repo), packed to 4 and 8 bits a weight |
| `qwen4-35b-a3b-vision.hgn` | 893 MB | optional: the vision tower, for images (0.22.2 and later) |
| `tokenizer/` | | the upstream's tokenizer folder, byte for byte |

Either let the container fetch them on first start:

```bash
podman run --rm -p 8731:8731 \
  --device /dev/kfd --device /dev/dri --group-add keep-groups \
  --ipc=host --ulimit memlock=-1:-1 \
  -e HALOGEN_DOWNLOAD=peonist-ai/halogen-qwen4-35b-a3b-ht4 \
  -v ~/halogen-models-qwen4:/models \
  ghcr.io/peonist-ai/halogen-flash-server:0.24.2
```

or download them yourself into a models folder:

```bash
hf download peonist-ai/halogen-qwen4-35b-a3b-ht4 --local-dir ~/halogen-models-qwen4
```

The host setup (driver, groups, Docker instead of Podman) is on the [Host setup](host-setup.md) page.

## Starting it

Name the checkpoint, and mount the tokenizer folder:

```bash
podman run --rm -p 8731:8731 \
  --device /dev/kfd --device /dev/dri --group-add keep-groups \
  --ipc=host --ulimit memlock=-1:-1 \
  -e HALOGEN_CHECKPOINT=/models/qwen4-35b-a3b-ht4.hgn \
  -v ~/halogen-models-qwen4:/models:ro \
  -v ~/halogen-models-qwen4/tokenizer:/tokenizer:ro \
  ghcr.io/peonist-ai/halogen-flash-server:0.24.2
```

The server reads the file itself to choose the engine. The lookup table and the drafter are found beside the
checkpoint, with no setting (which drafter each checkpoint uses is in the table above). On Docker, replace `--group-add keep-groups` with `--group-add video --group-add render`.

## The tokenizer

The weights repository carries a `tokenizer/` folder, which `HALOGEN_DOWNLOAD` fetches with the checkpoint. It is the
upstream's own, and it is not the same as Flash-Next's, so use this one for this model.

If you downloaded the files before 2026-12-06 14:43 UTC, the folder lacks `generation_config.json`, which names the
model's second end-of-turn token: without it a reply that ends on that token runs to `max_tokens`, and the startup log
says `NOTE no generation_config.json`. Fetch it into the same folder and restart:

```bash
hf download peonist-ai/halogen-qwen4-35b-a3b-ht4 tokenizer/generation_config.json --local-dir ~/halogen-models-qwen4
```

## Using it

The API is OpenAI-compatible on port 8731.

- **Chat:** thinking and non-thinking both work. The model's template takes the reasoning effort levels `low`, `high`,
  `xhigh` and `off`. Another name maps to the nearest one (a client's `medium` runs as `high`).
- **Tools:** tool calls work.
- **Images:** put `qwen4-35b-a3b-vision.hgn` beside the checkpoint and add `-e HALOGEN_VISION_TOWER=1`. The request
  shapes, limits and what to expect are on the [Images](images.md) page and are the same as for Flash-Next. Without the
  flag the server loads nothing for images, and a request with an image is refused with an error that names vision.

## Many sessions at once

The concurrency mode is on by default:

- Up to 64 streams draft with the draft head (since 0.23.2; before, only up to 8 did). With 16 streams this is about
  18% more tokens per second than 0.23.1 greedy and 15% sampled
  ([Measured](performance.md#0232-qwen4-35b-a3b-with-many-sessions-at-once)).

The default is 8 slots. `HALOGEN_KV_SLOTS` sets how many requests generate at once. `HALOGEN_KV_POOL_POSITIONS`
sets how much conversation all sessions hold between them, and for agents it is the setting that decides how many can
run. Every live session keeps its prompt plus its `max_tokens` in the pool, between turns too (the chat default budget
is 8,192). A request that does not fit waits; when the pool is still short, the least recently used conversation is
forgotten and its next turn starts cold. So size the pool to your sessions:

`pool >= sessions x (prompt + max_tokens)`

On this model a position costs about 24.7 KiB (about 14.1 KiB with `HALOGEN_KV8=1`). With 64 slots:

| pool | each of 64 sessions holds | KV |
|---|---|---|
| 393,216 | 6,144: short chats only, less than one default answer budget | 9.3 GiB |
| 1,048,576 | 16,384 | 24.7 GiB |
| 2,097,152 | 32,768 | 28.2 GiB with `HALOGEN_KV8=1`; 16-bit does not fit a 128 GB machine |

Agents with long contexts fit fewer at once: a 2,097,152 pool holds about 20 sessions of 100k (prompt plus budget).
Slots past the number of sessions the pool can hold buy nothing, so for agents size both, for example
`-e HALOGEN_KV_SLOTS=32 -e HALOGEN_KV_POOL_POSITIONS=1048576` for 32 sessions of 32k. The server fits the pool to the
machine at startup: when it lowers it, the log says `LOWERING THE POOL TO N`, and every request line ends with
`pool N/<positions>`. The full rules are on the
[Configuration](configuration.md#context-and-memory-one-kv-pool-several-conversations) page.

Prompt lookup works under sampling too and keeps the output distribution exact. Greedy output is unchanged by it.

**Sampling.** Since 0.22.3 a request that sends no `temperature` samples with Qwen's thinking-mode settings
(temperature 1.0, top_p 0.95, top_k 20), as Qwen's model card recommends; greedy decoding can loop in long reasoning.
A request's own values win, and `temperature: 0` is greedy. `-e HALOGEN_TEMPERATURE=0` makes greedy the server default
again. For long agent sessions that still loop in their reasoning, `-e HALOGEN_THINK_PRESENCE_PENALTY=1.5` applies a
presence penalty only inside the thinking block (off by default; like any presence penalty it can add some Chinese text
to replies).

| | tok/s |
|---|---|
| 1 stream, decode | 161 greedy / 134 sampled |
| 8 streams, decode (total) | 238 greedy / 219 sampled |
| 64 streams, decode (total) | 436 greedy / 408 sampled |
| prefill at 32k tokens | 3,300 |

Measured on one Ryzen AI Max+ 395 machine (128 GB) with the 0.22.0 image, the draft head on, the defaults plus
`HALOGEN_KV_SLOTS=64` and `HALOGEN_KV_POOL_POSITIONS=393216`, on the engine's own socket, so no HTTP front end is in
the number. Decode: 3,840-token prompts from coding and agent conversations, every stream a different prompt, mean of
two runs; sampled is temperature 0.6, top-k 20, top-p 0.95. Prefill: one cold 32,768-token prompt. The full table and
its conditions are on the [Measured](performance.md) page.

## Memory

At the defaults (a 262,144-token context and eight slots) the server pins about 17 GiB of weights (about 22 GiB with the 5-bit checkpoint) and sets aside about
25 GiB for the KV pool and its working memory. The lookup table is read from disk through the file cache and is never
resident: plan on up to 20.5 GB of file cache for it, on top. `HALOGEN_CTX` and `HALOGEN_KV_SLOTS` (see
[Configuration](configuration.md)) change the pool.

## License

The weights are derived from [Qwen4-35B-A3B](https://huggingface.co/Qwen/Qwen4-35B-A3B) and are governed by its
license, Apache-2.0. The upstream's `LICENSE` file is in the weights repository. Verify the terms yourself before
commercial use. Every quantized value was produced by us from the original weights. The weights are in halogen's own
`.hgn` format and do not load in transformers, vLLM or llama.cpp.
