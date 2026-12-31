# Loom programs


halogen-flash-server can serve a compiled Loom program: a text model, or since 0.25.0 one that makes audio, transcribes
speech, makes images, or makes 3D models. The server's own front end (the API, streaming, tool calling, reasoning controls,
structured output, images) sits in front of Loom's runtime, which runs the program on the GPU. The program brings its own
weights, context length, drafting and prefix cache. Programs are made and published by their own authors; none is in the image.

## What runs

Any Loom text, speech, recognition, image or mesh package built for the Loom version in the image (0.3.0; text packages with
package ABI 1 or 2). Embedding packages are not served. One package runs at a time, and it answers its own kind's routes only
(see [Audio, image and 3D packages](#audio-image-and-3d-packages)).

We checked these packages against Loom's own server: Qwen 2.5 1.5B, Qwen3 4B, Gemma 3 1B, Gemma 4 E4B, gpt-oss 20B, LFM3
1.7B, HyperCLOVA X SEED 1.5B, Llama 3.2 3B, and a Qwen4-35B-A3B package with drafting. Each gave the same replies,
streamed or not, tool calls included, at about the same speed.

Flash-Next, Qwen3.8-27B and Qwen4-35B-A3B checkpoints (`.hgn` files) still run on halogen's own engines, unchanged.

## Serving a package folder

Mount the package folder and name it as the checkpoint. The folder holds `model.json` and the files it names.

```
podman run --rm --device /dev/kfd --device /dev/dri --group-add keep-groups \
  --security-opt seccomp=unconfined -p 8731:8731 \
  -v /path/to/package:/models/package:ro \
  -e HALOGEN_CHECKPOINT=/models/package \
  ghcr.io/peonist-ai/halogen-flash-server:0.27.1
```

The same flags as the Quickstart; the API is on port 8731. The folder can be mounted read-only. No tokenizer mount is
needed: the package's own `tokenizer.json` is used when `/tokenizer` holds none.

When `HALOGEN_CHECKPOINT` is a directory that holds a `model.json`, the start script runs the Loom engine and
prints `serving the Loom program ... (flash_serve-loom)`. Nothing is downloaded, converted or measured. Every other
checkpoint takes the usual paths. The served model id is the package's own `model.id`. Set `HALOGEN_MODEL_ID` to
answer as something else. A package with no usable id and no `HALOGEN_MODEL_ID` stops the start with a message.

`HALOGEN_KV_SLOTS`, when set, is the most requests the program serves at once. The program starts with that many rows,
and requests past it wait in the queue under the queue timeout. Unset, the package's preset sets the rows, and requests past
them wait. A package that cannot take halogen's sampler overlay (or `HALOGEN_LOOM_SAMPLER=0`) adds rows as requests arrive
instead; the startup log's `sessions` says which. `HALOGEN_CTX` sets the context
length; unset, the package's preset sets it (the image's own default for its native engines, 262,144, is not passed to a
Loom program). `HALOGEN_LOOM_PRESET` names one of the package's presets; unset takes the card's default. The Loom program is compiled when the server starts, so the first start takes
longer than a halogen checkpoint's: 5 to 10 seconds for the packages above, about 25 seconds for Qwen4-35B-A3B.

`HALOGEN_LOOM_MODE` picks how the conversation is handled. Unset is right for most packages. `native` sends it
through the package's own chat path (the package renders the prompt, thinks and calls tools). `token` keeps halogen's
own template and tokenizer. Unset means `native` for a package that carries its own chat description, or whose
tokenizer has no chat template, and `token` otherwise. The startup log says which was picked and why.
The request defaults (`HALOGEN_REASONING_EFFORT`, `HALOGEN_ENABLE_THINKING`, `HALOGEN_TEMPERATURE`, `HALOGEN_TOP_P`,
`HALOGEN_TOP_K`, `HALOGEN_MIN_P`, the penalties and `HALOGEN_MAX_TOKENS_DEFAULT`) fill in what a request leaves out, in
`native` mode too. One the package cannot take, such as a reasoning level it does not have, is left out, and the startup
log names it. `/health` lists the ones in use under `server_defaults`. A thinking budget
(`HALOGEN_MAX_THINKING_TOKENS`) applies where the package takes one (see below).

`native` needs at least two slots: with `HALOGEN_KV_SLOTS=1`, or a preset with one row, every chat request is refused with a
400.

## What works on a Loom program

- Chat completions, Responses and Messages, streaming and non-streaming, stop strings, `max_tokens`, usage, and
  cancellation.
- Reasoning and the program's own effort levels. `/v1/models` lists them with the package's limits.
- Tool calling in the package's own call format. Strict tools (the call held to the tool's schema) work on every
  package with tool calls except the pythonic format, which is refused by name.
- Since 0.27.1 a tool call the model wrote wrongly ends the request with an error that says to retry (502, or an error event
  once a stream is open), instead of coming back as the answer.
- A required or named tool call (`tool_choice`), on packages that can take a sampler overlay and use a call format we know;
  the others are refused by name. One tool call at a time (`parallel_tool_calls: false`) works on every package with tool calls.
- `response_format` with a JSON schema, on packages that can take a sampler overlay (most generated ones). With `tools` in the
  same request, the reply is a tool call or the JSON, on most call formats.
- A thinking budget (`max_thinking_tokens`), on packages that can take the overlay and end their reasoning with one token.
- `presence_penalty`, `frequency_penalty`, `logit_bias`, `min_p` and JSON schema output through halogen's sampler overlay,
  which the engine builds at load for every generated package whose sampler matches (on by default; a request with
  none of these controls gets the package's own reply; `HALOGEN_LOOM_SAMPLER=0` serves the package as shipped and refuses
  them by name). All eight generated packages above take it.
- Images, as base64 data URLs, on programs with a vision component. Adding an image to a conversation keeps the cached part
  before it.
- Requests that arrive together and share the start of their prompt read the shared part once. Agents that share
  instructions or tools keep reusing them, also when the cache is full.
- `/v1/messages/count_tokens`, `/metrics` and `/slots`. A long prompt's stream opens before the first token, with keepalive
  comments, and a client that disconnects stops the work.
- Keeping a reply and continuing from it with `X-Halogen-Keep` and `X-Halogen-From`. A history that was edited is served
  as a plain request.

## LoRA adapters

Since 0.27.0 a text program can serve LoRA adapters beside its own model. Ask for one with `<model>:<adapter>` as the model name.
`/v1/models` lists them, and a name that is not there is a 404. Each adapter, and the model without one, keeps its own prefix
cache. Requests for different adapters can run at the same time.

There are two ways to add them:

- Put ordinary PEFT LoRA folders (`adapter_config.json` and `adapter_model.safetensors`) at `adapters/<name>/` beside `model.json`.
  Nothing is converted or merged. This works on generated packages with halogen's sampler overlay on (the default).
- A package can carry its own, named in `model.json` under its chat service as `x-adapters`. The package's program applies them.

Folders we checked: Qwen3 4B, Gemma 4 E4B, Qwen2.5 1.5B, Llama 3.2 3B and HyperCLOVA X SEED 1.5B. Gemma 3 1B, gpt-oss 20B and LFM3
1.7B do not take them yet.

- Up to 8 adapters, each of rank up to 128, on the language model's attention and MLP layers.
- DoRA, `modules_to_save`, trained biases, and rank or alpha patterns are not supported.
- A name uses letters, digits, `.`, `_` and `-`, up to 64 characters.
- A folder that cannot be used is skipped; the startup log and `/health` say why, and the model is still served.
- Folders are read at start: restart the server after adding one.

On Qwen3 4B, a request that uses an adapter decodes about 8% slower and reads its prompt 8 to 10% slower. With adapters loaded, requests that
use none are within 2% of their usual speed.

## Keeping the cache across restarts

Set `HALOGEN_CACHE_DIR` to a mounted folder and a Loom program's prefix cache is also saved there, so a conversation
picks up where it was after a restart instead of being read again. It is off by default. `HALOGEN_CACHE_DISK_GIB` bounds it
(default 64; the oldest saves go first). Saves are large, about 170 KB a token on Qwen3 4B, and restoring one briefly
holds up other requests.

A request with an image is not served from the folder, only from memory. A prompt must be longer than the preset's
`prefill_capacity` to be saved, in memory or on disk. Each image version, package and preset keeps its own folder, so an
update starts empty and leaves the old folder behind. `HALOGEN_CACHE_PRUNE_OLD=1` removes old ones at startup. Use it only
if no other server shares the folder. `/cache` and `/metrics` report what the folder holds and how often it was used.

## Audio, image and 3D packages

Start one the same way: mount its folder and name it in `HALOGEN_CHECKPOINT`. The start script reads the kind from
`model.json`. The text routes answer 400 and name the right route. `/v1/models` and `/health` say what is loaded.

| Package kind | Route | Reply |
|---|---|---|
| `speech` (voices, music, sound effects) | `POST /v1/audio/speech` | WAV, or PCM |
| `recognition` | `POST /v1/audio/transcriptions` | text, JSON, SRT or VTT |
| `image` | `POST /v1/images/generations`, `POST /v1/images/edits` | PNG as base64 |
| `mesh` | `POST /v1/3d/generations` | a `.glb` file |

All of these work beside NPU models (3D since 0.27.1). An image or transcription request that names an NPU model goes to that
model; one that names the package, or no model, goes to the package.

**Speech.** `input` is required; `voice`, `instructions`, `seed` (0 to 2^64 - 1; drawn when absent) and `speed` (0.25 to 4) are
optional, and it is up to the package which of them it uses. Any other field is passed to the package, so a music program can take
`lyrics` and a sound effect program its length in `seconds`; the package's page lists them. The reply is 16-bit audio at the package's
own rate and channels. `response_format` is `wav` (the default) or `pcm`; `"stream": true` with `pcm` sends the audio as it is
made. MP3 and the other compressed formats are refused. Closing the connection stops the render.

```
curl http://127.0.0.1:8731/v1/audio/speech -H 'Content-Type: application/json' \
  -d '{"input": "heavy rain on a tin roof", "seconds": 5}' -o rain.wav
```

A package that takes voice recordings lists `voice_upload: true` in `/v1/models`. `POST /v1/audio/voices` (a form with `id` and
`file`, up to 64 MiB) registers one, `voice` then names it, and `POST /v1/audio/voices/remove` with `{"id": ...}` drops it.

**Recognition.** A form upload with `file` (up to 64 MiB), and optionally `language`, `prompt`, `temperature`, `response_format`
(`json`, `text`, `verbose_json`, `srt`, `vtt`) and `stream`.

**Images.** `prompt`, and optionally the size, `steps` (at most 256) and `seed`. Edits need a package that takes pictures.

**3D.** `image` (a PNG, as a form upload or base64), and optionally `resolution`, `steps`, `seed`, `target_faces` and `texture_size`. `"raw": true`
returns the dense mesh, which can be several hundred MB: start the container with `--shm-size=4g` for it.

Since 0.26.0 a package that supports it takes 1 to 8 pictures of the same object: repeat `images` in the form, or send a list of
base64 pictures. More than one picture needs to say where each was taken from, in one of two ways:

- `camera_rig`: `orbit4`, `orbit6` or `orbit8`, for that many pictures taken at eye level, evenly spaced around the object, the front
  first. For `orbit4` the order is front, right, back, left, where right is the side on the right in the front picture.
- `cameras`: one entry a picture, each with a `transform_matrix` (4 x 4, camera to world, Z up) and its horizontal field of view in degrees, `fov_deg`.

```
curl http://127.0.0.1:8731/v1/3d/generations -F images=@front.png -F images=@right.png -F images=@back.png -F images=@left.png \
  -F camera_rig=orbit4 -o object.glb
```

`fov_deg` on the request applies to every picture that has none of its own, and `mesh_scale` scales the object. The reply's
`X-Loom-Mesh-Views` header says how many pictures were used. A package that takes one picture refuses more than one.

Images and 3D models are made one at a time; further requests wait. A render that never ends is seen: past
`HALOGEN_IMAGE_RENDER_LIMIT_S` (600 seconds) or `HALOGEN_MESH_RENDER_LIMIT_S` (3600), plus 10 seconds for each step the request
asked for, `/health` reports the engine as unresponsive and the container stops. Raise the limit for very long renders; 0 turns
it off.

## What is refused, by name

A field the package would drop silently is refused with a 400 that names the field. Examples.

- `tools` on a package whose chat format has no tool calls (Gemma 3, HyperCLOVA X, Qwen2.5-VL). Loom's own server
  drops the tools and answers in text, which can invent a result, so we refuse. `tool_choice: "none"` with
  `tools` serves a plain reply.
- A reasoning effort that is not a known level, or `none` on a package that always thinks. A known level the package lacks is
  served at its nearest one.
- `developer` messages on packages whose chat format does not take them.
- Penalties and `logit_bias` on a package that cannot take the sampler overlay, and `min_p` on one that neither takes the
  overlay nor declares `min_p` itself.
- `logprobs` and `top_logprobs`: the image starts the Loom engine without the program's logits export, which slows
  every request while it is on.
- Images that are not base64 data URLs.

## Known limits

- A Loom program is as exact and as fast as its author made it. Replies are not guaranteed identical when a request
  runs beside others, which is also true of Loom's own server.
- Drafting, scheduling, the prefix cache and the context length are the package's. The halogen draft heads, the
  prompt-lookup view and the snapshot cache do not apply.
- The prefix cache lives in memory unless `HALOGEN_CACHE_DIR` is set (see above).
- `/health` on a Loom program: `kv_cache` reads `loom`, `kv_pool_positions` is the program's own pool, and `version.match` is
  false (the engine is Loom's runtime, versioned on its own).
- halogen's toolkit (`halogen verify`, `quant`, `profile`, the HGN formats) does not apply to a Loom program. Its LoRA adapters
  work differently from those of halogen's own models: see [LoRA adapters](#lora-adapters).
- When a client drops in the middle of a reply, the reply is stopped, not paused for the client's retry
  (`HALOGEN_RETRY_GRACE_S` has no effect on a Loom program). Keeping a finished reply with `X-Halogen-Keep` is separate and
  works.
- The image carries a fixed Loom runtime. A package built for a newer Loom may not open until the image is updated.
