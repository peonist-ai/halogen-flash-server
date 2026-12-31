# Quantize your own fine-tune

Since 0.22.1, `halogen quant` turns a BF16 fine-tune of Qwen4-35B-A3B or Qwen3.8-Flash-Next into a halogen checkpoint,
calibrated on your own text. One command does everything: it calibrates, encodes, checks the new file, serves it once
and writes its quality card. Qwen3.8-27B is not supported yet.

## Run `halogen`

`halogen` runs inside the image: nothing is installed on your computer, and a new image brings a new `halogen`. Every
step runs in that one container. Make an alias once (podman; on Docker, use `--group-add video` in place of
`--group-add keep-groups`):

```bash
alias halogen='podman run --rm -it --device /dev/kfd --device /dev/dri --group-add keep-groups \
  --security-opt seccomp=unconfined --security-opt label=disable --ipc=host --ulimit memlock=-1:-1 \
  -v ~/halogen-models:/models -v ~/finetunes:/finetunes:ro \
  ghcr.io/peonist-ai/halogen-flash-server:0.27.1 halogen'
```

- Your models folder goes at `/models`. A relative path (`--text train.jsonl`, a file to check) is read from there.
- Mount the folder your fine-tunes are in (here `~/finetunes` at `/finetunes`). If its files are links to another
  folder (a Hugging Face cache snapshot is), mount that folder too; `halogen` names it if it is missing.

If you would rather have `halogen` on your computer, copy it out of the image. It then starts the image for each
step itself (podman if installed, else docker), and paths are your own:

```bash
podman run --rm ghcr.io/peonist-ai/halogen-flash-server:0.27.1 front-door > halogen && chmod +x halogen
```

## What you need

- In your models folder, the published file of the same model, its lookup table and its `tokenizer/` folder:
  - Qwen4-35B-A3B: `qwen4-35b-a3b-ht4.hgn`, `qwen4-35b-a3b-ht4-ngram.hgn`, `tokenizer/`
    ([peonist-ai/halogen-qwen4-35b-a3b-ht4](https://huggingface.co/peonist-ai/halogen-qwen4-35b-a3b-ht4))
  - Qwen3.8-Flash-Next: `qwen38-flash-next-ht43.hgn`, `qwen38-flash-next-ngram.hgn`, `tokenizer/`
- Your fine-tune: a local folder of BF16 safetensors with its `config.json`, or a Hugging Face repo id
  (`org/name`, optionally `@revision`).
- Some of your own text. This is required: without it, `halogen quant` stops and asks for it.

## Quantize

```bash
halogen quant /finetunes/my-finetune --text train.jsonl
```

With the copied-out `halogen`, give your own paths and `--models ~/halogen-models` the first time (it is remembered).

`--text` takes `.jsonl` files whose lines hold `"messages"` (rendered with the model's own chat template) or `"text"`,
or any other file as plain text. Repeat it for more files. `--records DIR` uses your server's request records instead.
Text from the same kind of work the model will do gives the best file. 262,144 tokens is what the published files
were calibrated on. Less still works, with a warning.

`halogen quant` prints what it will do, how long it will take and how much disk it needs, then asks once. `--yes`
skips the question. `--name NAME` names the output.

What it writes:

| model | output | time on a Ryzen AI Max+ 395 |
|---|---|---|
| Qwen4-35B-A3B | `NAME.hgn` and `NAME-ngram.hgn`, a standalone checkpoint | a few minutes to calibrate, about 1.5 hours to encode |
| Qwen3.8-Flash-Next | `NAME.delta.hgn`, only the tensors your fine-tune changed, used beside the published file (`--full` for a standalone file) | minutes for a typical fine-tune, plus reading the source once |

Calibrated on the same amount of text as the published Qwen4-35B-A3B file, the result matches the published file's
quality on held-out text.

## The 5-bit format

Since 0.27.1, `--format ht5` makes a Qwen4-35B-A3B file in 5 bits, the format of
[peonist-ai/halogen-qwen4-35b-a3b-ht5](https://huggingface.co/peonist-ai/halogen-qwen4-35b-a3b-ht5):

```bash
halogen quant /finetunes/my-finetune --text train.jsonl --format ht5
```

- It stays closer to your fine-tune than the 4-bit file, takes about 23 GB instead of 18, and about 3 hours to encode.
- You still need the published 4-bit file in your models folder: the calibration runs on it, and one calibration serves both formats.
- The published 5-bit file had a further training step that `halogen quant` does not do, so it is a little closer to its original
  than a file you make.

## Serve it

Serve it as any other checkpoint: set `HALOGEN_CHECKPOINT=NAME.hgn` (Qwen4-35B-A3B) or `NAME.delta.hgn`
(Qwen3.8-Flash-Next) where you start the server. With the copied-out `halogen`: `halogen serve --checkpoint NAME.hgn`.

## Several fine-tunes, one text

`halogen calibrate` keeps a calibration by name, so several fine-tunes of the same model can share it:

```bash
halogen calibrate --text train.jsonl --name mytext
halogen quant /finetunes/finetune-a --calibration mytext
halogen quant /finetunes/finetune-b --calibration mytext
```

`--checkpoint` picks the model to calibrate (`qwen4-35b-a3b-ht4.hgn`, the default, or `qwen38-flash-next-ht43.hgn`).
The same text on the same published file is only calibrated once either way.

## When it stops

| message | what to do |
|---|---|
| `no calibration text` | give `--text FILE` or `--records DIR` |
| `Qwen3.8-27B is not supported by halogen quant in this release` | not yet available |
| `unsupported model (model_type ...)` | `halogen quant` makes Qwen4-35B-A3B and Qwen3.8-Flash-Next files only |
| `holds no tokenizer/ folder` | put the published repository's `tokenizer/` folder in your models folder |
| `... is not in this container: mount it` / `mount its folder too` | add the `-v` it names to the alias |
| `the encode stopped ... run the same command again to resume` | run it again: finished work is kept |
