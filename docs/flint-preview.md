# Flint preview

halogen runs Flint, RecursiveSI's 40B mixture-of-experts model (about 2.5B active parameters), as a preview on Strix Halo. It is a separate image tag; `:latest` is unchanged and still serves Qwen3.8 Flash-Next. The preview serves Flint 1.1 by default.

## Quickstart

```bash
podman run --rm -p 8731:8731 \
  --device /dev/kfd --device /dev/dri --group-add keep-groups \
  --ipc=host --ulimit memlock=-1:-1 \
  -e HALOGEN_SERVE_MODEL=flint \
  -v ~/halogen-models:/models \
  ghcr.io/peonist-ai/halogen-flash-server:0.21.0-flint-preview
```

On first start the image downloads the weights (RecursiveSI/flint-v1.1-int4, about 25 GB, Apache-2.0) into `~/halogen-models/flint-v1.1-int4` and checks every file against the revision we tested. To fetch them yourself instead:

```bash
huggingface-cli download RecursiveSI/flint-v1.1-int4 \
  --revision 9f9dcd02462e03e17d9a6c6ecee4885fde852697 \
  --local-dir ~/halogen-models/flint-v1.1-int4
```

To serve the first Flint instead (RecursiveSI/flint-int4), add `-e HALOGEN_FLINT_CHECKPOINT=/models/flint-int4`; the image downloads and checks those weights the same way.

The API is the same OpenAI-compatible endpoint as halogen's other models (`/v1/chat/completions`, `/v1/responses`, `/v1/messages`, tools, structured output, streaming).

## Speed

Measured on Strix Halo (Ryzen AI Max+ 395, 128 GB), Flint 1.1 int4 weights, one request at a time unless stated:

| | tokens/s |
|---|---|
| decode, 2k context | ~104 |
| decode, 32k context | ~73 |
| two requests at once, total | ~165 |
| four requests at once, total | ~225 |
| prefill, 2k / 32k prompt | ~3,800 / ~2,700 |
| follow-up turn at 32k context (cached) | ~0.25 s to the first token |

Flint 1.1's int4 weights store twice as many scales as the first Flint's, so its decode is about 5% slower (the first Flint: ~110 at 2k, ~76 at 32k); prefill is the same.

## What is in it

- int4 weights (RecursiveSI's own quantization, loaded exactly as published).
- Four concurrent requests decoded together, each with output identical to running it alone.
- A prompt cache that keeps the conversation in place, so follow-up turns prefill only the new tokens.
- Tool calls and structured output with grammar-constrained decoding.

## Opt-in

- `HALOGEN_FLINT_SPEC=1`: speculative decoding from prompt lookup (greedy requests only; output is identical to decoding without it).
- `HALOGEN_FLINT_KV8=1`: an 8-bit KV cache, faster at long context (about +15% decode at 64k, +20% at 128k).

## Known limits

- Prefill slows past roughly 80-90k tokens of context (about 900 tokens/s at 256k), because Flint attends the whole context in some layers.
- Speculative decoding does not yet apply to sampled requests.
- Flint 1.1 is post-trained for chat and coding agents: use it through the chat endpoints. Plain text continuation (`/v1/completions` on raw text) is weaker than the first Flint's.
- This is a preview: Flint is not part of the regular release, and its numbers may move.

Flint and its weights are RecursiveSI's work, used under the Apache-2.0 license.
