# MiniMax-H3 (ncnn/Vulkan) — turnkey deployment

[MiniMax-H3](https://huggingface.co/MiniMaxAI/MiniMax-H3) text-to-video **with stereo audio**,
running as a portable Vulkan binary ([nihui/h3-ncnn-vulkan](https://github.com/nihui/h3-ncnn-vulkan)).
No CUDA, PyTorch, Python or FFmpeg needed for inference.

## Quick start

```shell
git clone https://github.com/litoceans/h3-video.git
cd h3-video
./setup.sh                                   # once: deps, binary, 189 GiB of weights
./ui.sh                                      # browser UI + public tunnel URL
# or, CLI only:
./start.sh "A red ceramic teapot slowly rotates on a pale oak table in daylight."
```

`setup.sh` is idempotent — run it again any time; it reuses what is already there.
`start.sh` accepts the full flag set (`./start.sh -h`), a bare first argument as the prompt, and
`--doctor` for a health + memory report.

```shell
./start.sh "..." -s 640,352 -f 124 -o teapot.webm   # explicit size/frames
./start.sh -t fl2va -i first.png -i last.png -p "..." -o keyframes.webm
./start.sh --doctor
```

`run.sh` is kept as a symlink to `start.sh` for older commands.

## What `setup.sh` does (in order, all idempotent)

1. **Vulkan stack** — installs `libvulkan1`, `libegl1`, `vulkan-tools`, `curl`, `unzip` via apt if missing.
   `libegl1` matters: `libGLX_nvidia.so` loads `libEGL.so.1` while enumerating devices; without it
   every NVIDIA ICD fails with `vkCreateInstance failed -9` / "Found no drivers".
2. **Device probe** — runs `vulkaninfo --summary` and aborts with a clear message if no GPU appears.
3. **Release binary** — downloads the `20261205` Linux ZIP into `.cache/`, unpacks it in place.
   Override with `H3_RELEASE=... ./setup.sh`.
4. **HF client** — installs `huggingface_hub` into `pylib/` only if it is not importable.
5. **Weights** — `hf download` of all three workflow sets (~189 GiB) with resume; existing files are skipped.
6. **Validation** — checks every required file exists and is not truncated, then prints the next command.

## Web UI + public tunnel

```shell
./ui.sh
```

Starts the Gradio UI on `127.0.0.1:7860`, opens a Cloudflare quick tunnel, and prints both URLs:

```
    local : http://127.0.0.1:7860   (user: h3  pass: ...)
  PUBLIC: https://<random>.trycloudflare.com
```

A **radio** at the top selects the mode and reveals only its inputs:

* **Text → video + audio (t2v)** — prompt only.
* **First & last frame → video (fl2va)** — first frame (required), last frame (optional).
* **References: images / audio / video (r2v)** — up to 9 images, one audio file, one video file, and a
  reference short-edge control.

Below that are the prompt, resolution/frames/seed settings, a live progress bar, the streaming CLI
log, a video player with the generated audio, a download button and a history list of previous
renders in `outputs/`. Only one job runs at a time (GPU), and **Cancel** stops the running CLI.

* **No login by default** — the unguessable tunnel hostname is the only secret. Anyone with the URL
  can start jobs, so treat the link like a password.
* `H3_UI_AUTH=1 ./ui.sh` — require a login; a random password is generated once into `.ui-auth`
  (`chmod 600`). `H3_UI_PASS=... ./ui.sh` uses your own password, `H3_UI_USER` changes the user.
* `H3_UI_NO_TUNNEL=1 ./ui.sh` — local UI only.
* `H3_UI_PORT=8000 ./ui.sh` — different port.
* Quick-tunnel URLs are ephemeral: restarting `ui.sh` yields a new URL. `ui.sh` retries the
  Cloudflare quick-tunnel request three times (it can hit HTTP 429 rate limits) and falls back to
  `localhost.run` over SSH. Logs: `.logs/ui.log`, `.logs/tunnel.log`.

The UI shells out to `start.sh`, so it inherits the same memory budgeting, retry and logging.
Verified end to end through the public tunnel at 64×64 / 22 frames, one run per mode:
text→video 9.7 min, first+last frame 9.0 min, reference image + audio 9.0 min — each came back to the
player, download button and history list.

## What `start.sh` adds

* **Prompt sugar**: `./start.sh "text" ...` becomes `-p "text"`.
* **VRAM budget**: `GPU total − 4 GiB`, rounded to 512 MiB (41 472 MiB on this A40). The binary's
  automatic budget (45 407 MiB) leaves under 1 GiB for the text-encoder workspace, and admission fails
  with `available/required VRAM 596/616 MiB`. The extra 4 GiB fixes that permanently.
* **RAM budget**: derived from the cgroup limit (`memory.max − 2 GiB`) so containers behave.
  This host is capped at 47 683 MiB while the model set is 189 GiB, so weights stream from disk.
* **Retry**: if a stage still reports `exceeds available memory`, it retries up to twice with the
  VRAM budget reduced by 2 GiB.
* **Logging**: full output is tee'd to `.logs/last.log`, with live line-buffered progress.
* **`--doctor`**: prints binary, model size, free paging space, GPU, Vulkan device, budgets, then runs
  `--estimate-memory` for a 384×256 / 56-frame job.

## This machine

| Item | Value |
| --- | --- |
| GPU | NVIDIA A40, 46 068 MiB, driver 595.112.07, Vulkan 1.4.329 |
| Binary | `h3-ncnn-vulkan` 20261205 (in `h3-ncnn-vulkan-20261205-linux/`) |
| Weights | t2va + fl2va + ref2va sets, 189 GiB in `models/h3/` |
| Container | 47.7 GiB cgroup RAM, 96 vCPU, 380 GiB free disk |

First render — `teapot.webm`, 384×256, 56 frames @ 24 fps:

| Phase | Time |
| --- | --- |
| Text-encoder conditioning (48 GB weights streamed from disk) | 350 s |
| 49 DiT forwards (~2.8 s/step) | 137 s |
| Video VAE decode + mux | 55 s |
| **Total** | **13m 45s** |

Output: VP9 4:2:0 video + Opus 48 kHz stereo, 2.33 s, 118 KB.

Smoke test — `smoke.webm`, 64×64, 22 frames, run entirely through `start.sh` (659 s total):

| Phase | Time |
| --- | --- |
| Text-encoder conditioning | 359 s |
| DiT load | 248 s |
| 49 DiT forwards (~0.5 s/step at this size) | 28 s |
| VAE decode + mux | 23 s |

The ~10 minutes of conditioning + DiT loading is a fixed cost of streaming 89 GB of weights
from disk under the 47.7 GiB RAM cap; canvas size only affects the DiT steps and VAE.

## Generation modes

The UI exposes the three modes as radio buttons; `start.sh` takes the same values with `-t`:

| Mode | Inputs | Command |
| --- | --- | --- |
| `t2va` | prompt | `./start.sh -t t2va -p "..."` |
| `fl2va` | first frame, optional last frame, prompt | `./start.sh -t fl2va -i first.png --last-image last.png -p "..."` |
| `ref2va` | up to 9 images, 3 videos, 3 audio files, prompt with `<Picture 1>`/`<Video 1>`/`<Audio 1>` | `./start.sh -t ref2va -i ref.png --reference-audio tone.wav -p "..."` |

FL2VA and Ref2VA share the text encoder and video/audio VAEs with T2VA, and add:

| Set | Files | Size |
| --- | --- | --- |
| FL2VA | `h3/vision/*`, `h3/vae/encoder_spatial.ncnn.*`, `h3/transformer/fl2va/fixed-modulations-bf16-steps50-video.bin` | ~2.9 GB |
| Ref2VA | `h3/transformer/ref2va/*` (core, producer, banks), `h3/audio_vae/encoder.ncnn.*`, `h3/vae/encoder_temporal.ncnn.*` | ~70 GB |

All of these are installed by the current `setup.sh`. For Ref2VA, keep the prompt labels consistent with
the order of the references (images, videos and audio are numbered independently from 1), and use
`--reference-short-edge` to trade detail for memory.

## Troubleshooting

| Symptom | Cause / fix |
| --- | --- |
| `vkCreateInstance failed -9`, `Found no drivers` | Missing `libEGL.so.1` → `./setup.sh` (or `apt-get install libegl1`) |
| `Text encoder workspace exceeds available memory` | VRAM budget too high → `start.sh` auto-reserves 4 GiB and retries |
| Exit 137 / killed | Host RAM limit; lower `--ram-budget`, or give the container more memory |
| Very slow first render | 189 GiB of weights do not fit the 47.7 GiB RAM cap, so each stage streams from disk |
| `cannot open models/h3/processor/vocab.txt` | Weights missing or wrong `-m`; use `./start.sh` |

## Files

```
setup.sh                        idempotent installer (deps + binary + weights + validation)
start.sh                        launcher (auto budgets, logging, retry, --doctor)
ui.sh                           Gradio UI + Cloudflare quick tunnel
app.py                          the UI itself (prompt, progress, log, player, history)
run.sh -> start.sh              compatibility alias
outputs/                        renders created from the UI
.ui-url                         last public tunnel URL (.ui-auth only if auth enabled)
.ui-lib/                        gradio (isolated from pylib)
models/h3/                      weights for all three modes (189 GiB)
refs/                           sample keyframes + audio used for mode tests
pylib/                          huggingface_hub + hf CLI (downloads only)
h3-ncnn-vulkan-20261205-linux/  release binary + licenses
teapot.webm                     first full render
smoke.webm                      end-to-end smoke test
frames/contact.png              frames 0 / 28 / 55 of teapot.webm
.logs/last.log                  output of the most recent run
.cache/                         release ZIP, HF download cache
```

## Licensing

The MiniMax H3 Community License (`models/h3/LICENSE`, `NOTICE`) applies to the weights. Its
"Applicable Territory" excludes the EU, UK, South Korea and the USA — check it before using
generated material there.
