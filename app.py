#!/usr/bin/env python3
"""Gradio UI for h3-ncnn-vulkan.

Three modes (radio):
  t2va  text -> video + stereo audio
  fl2va first/last keyframes -> video + stereo audio
  ref2va reference image(s)/audio/video -> video + stereo audio
"""
from __future__ import annotations

import glob
import os
import re
import signal
import subprocess
import time
import uuid

import gradio as gr

ROOT = os.path.dirname(os.path.abspath(__file__))
START = os.path.join(ROOT, "start.sh")
OUTDIR = os.path.join(ROOT, "outputs")
os.makedirs(OUTDIR, exist_ok=True)

SIZES = ["384x256", "640x352", "832x480", "1024x1024", "1280x736"]
DEFAULT_PROMPT = "A red ceramic teapot slowly rotates on a pale oak table in daylight."
MODES = [
    ("Text → video + audio (t2v)", "t2va"),
    ("First & last frame → video (fl2va)", "fl2va"),
    ("References: images / audio / video (r2v)", "ref2va"),
]
STATE = {"proc": None}


def _path(value) -> str:
    """Normalise a Gradio file value to a filesystem path."""
    if value is None:
        return ""
    if isinstance(value, (list, tuple)):
        return _path(value[0]) if value else ""
    return getattr(value, "name", value) or ""


def _paths(values) -> list[str]:
    if not values:
        return []
    return [p for p in (_path(v) for v in values) if p]


def _outputs() -> list[tuple[str, str]]:
    files = glob.glob(os.path.join(OUTDIR, "*.webm"))
    files.sort(key=os.path.getmtime, reverse=True)
    return [(os.path.basename(f), f) for f in files]


def _status(line: str, elapsed: float) -> tuple[str, float | None]:
    if "loading text_encoder" in line:
        return "Loading text encoder (48 GB from disk)…", 5.0
    if "loading vision" in line or "vision_encoder" in line:
        return "Encoding reference image…", 8.0
    if line.startswith("conditioning"):
        return "Conditioning done, starting DiT", 30.0
    if "loading transformer" in line:
        return "Loading DiT core (40 GB from disk)…", 32.0
    m = re.match(r"DiT (\d+)/(\d+)", line)
    if m:
        i, n = map(int, m.groups())
        return f"DiT step {i}/{n}  ({elapsed:.0f}s elapsed)", 55.0 + 35.0 * i / n
    if "loading audio_vae" in line:
        return "Decoding audio…", 91.0
    if "loading vae/decoder" in line or line.startswith("video VAE"):
        return "Decoding video…", 94.0
    if line.startswith("VAE and media output"):
        return "Finishing (muxing WebM)…", 99.0
    return "Working…", None


def _command(mode: str, prompt: str, size: str, frames: int, steps: int, seed: int,
             first, last, refs, ref_audio, ref_video, ref_edge: int, out: str) -> list[str]:
    size = size.replace(",", "x").replace(" ", "")
    if "x" not in size:
        raise gr.Error("Resolution must look like 384x256.")
    w, h = size.split("x", 1)

    cmd = [START, "-t", mode]
    if mode == "fl2va":
        first_p = _path(first)
        if not first_p:
            raise gr.Error("FL2VA needs a first keyframe image.")
        cmd += ["-i", first_p]
        last_p = _path(last)
        if last_p:
            cmd += ["--last-image", last_p]
    elif mode == "ref2va":
        imgs = _paths(refs)
        aud = _path(ref_audio)
        vid = _path(ref_video)
        if not imgs and not aud and not vid:
            raise gr.Error("Ref2VA needs at least one reference image, audio file or video.")
        for im in imgs:
            cmd += ["-i", im]
        if aud:
            cmd += ["--reference-audio", aud]
        if vid:
            cmd += ["--reference-video", vid]
        cmd += ["--reference-short-edge", str(int(ref_edge))]

    if not prompt or not prompt.strip():
        raise gr.Error("Please enter a prompt.")
    cmd += [
        "-p", prompt, "-s", f"{w},{h}", "-f", str(int(frames)),
        "-l", str(int(steps)), "-r", str(int(seed)), "-o", out,
    ]
    return cmd


def generate(mode: str, prompt: str, size: str, frames: int, steps: int, seed: int,
             first, last, refs, ref_audio, ref_video, ref_edge: int):
    if STATE["proc"] is not None and STATE["proc"].poll() is None:
        raise gr.Error("A generation is already running — wait or press Cancel.")

    name = time.strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:4]
    out = os.path.join(OUTDIR, f"{name}-{mode}.webm")
    cmd = _command(mode, prompt, size, frames, steps, seed,
                   first, last, refs, ref_audio, ref_video, ref_edge, out)

    log: list[str] = []
    pct = 0.0
    t0 = time.time()
    yield "Starting…", pct, None, "", None, gr.update()

    proc = subprocess.Popen(
        cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, bufsize=1, preexec_fn=os.setsid,
    )
    STATE["proc"] = proc
    try:
        assert proc.stdout is not None
        for raw in proc.stdout:
            line = raw.rstrip("\n")
            if not line:
                continue
            log.append(line)
            text, new_pct = _status(line, time.time() - t0)
            if new_pct is not None:
                pct = max(pct, new_pct)
            if (line.startswith("DiT ") or line.startswith("loading")
                    or line.startswith("conditioning")):
                yield text, pct, None, "\n".join(log[-250:]), None, gr.update()
        rc = proc.wait()
    finally:
        STATE["proc"] = None

    elapsed = time.time() - t0
    log.append(f"exit={rc} elapsed={elapsed:.0f}s")
    if rc != 0 or not os.path.exists(out):
        yield (f"Failed after {elapsed:.0f}s (exit {rc}) — see the log.",
               pct, None, "\n".join(log[-250:]), None, gr.update())
        return

    yield (
        f"Done in {elapsed/60:.1f} min — {os.path.getsize(out)/1024:.0f} KB",
        100.0, out, "\n".join(log[-250:]), out,
        gr.update(choices=_outputs(), value=out),
    )


def cancel():
    proc = STATE.get("proc")
    if proc is None or proc.poll() is not None:
        return "Nothing running."
    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
    except ProcessLookupError:
        pass
    return "Cancelling — the CLI stops at the next checkpoint."


def refresh_history():
    return gr.update(choices=_outputs())


def show_mode(mode: str):
    return (
        gr.update(visible=mode == "t2va"),
        gr.update(visible=mode == "fl2va"),
        gr.update(visible=mode == "ref2va"),
    )


with gr.Blocks(title="MiniMax-H3") as demo:
    gr.Markdown(
        "# MiniMax-H3 — video + stereo audio\n"
        "Pick a mode, then **Generate**. Each 384×256 / 56-frame render takes ~14 min, and about "
        "10 min of that is streaming weights from disk. One job runs at a time; **Cancel** stops it."
    )
    mode = gr.Radio(MODES, value="t2va", label="Generation mode")

    with gr.Group(visible=True) as panel_t2va:
        gr.Markdown("**Text → video + audio.** Describe the shot, motion and sound.")

    with gr.Group(visible=False) as panel_fl2va:
        gr.Markdown("**First & last frame.** The model animates from the first image, optionally "
                    "ending on the last one.")
        with gr.Row():
            first_img = gr.Image(type="filepath", label="First frame (required)", height=220)
            last_img = gr.Image(type="filepath", label="Last frame (optional)", height=220)

    with gr.Group(visible=False) as panel_ref2va:
        gr.Markdown("**Reference → video.** Use `<Picture 1>`, `<Audio 1>`, `<Video 1>` in the "
                    "prompt to point at the references (each type numbered from 1).")
        ref_imgs = gr.Files(label="Reference images (up to 9)", file_count="multiple",
                            file_types=["image"], height=140)
        with gr.Row():
            ref_audio = gr.File(label="Reference audio (wav / webm / mkv)", file_count="single")
            ref_video = gr.File(label="Reference video (webm / mkv)", file_count="single")
        ref_edge = gr.Slider(256, 2048, value=512, step=128,
                             label="Reference image short edge (higher = closer, more VRAM)")

    with gr.Row():
        with gr.Column(scale=3):
            prompt = gr.Textbox(label="Prompt", value=DEFAULT_PROMPT, lines=4)
            with gr.Accordion("Settings", open=False):
                size = gr.Dropdown(SIZES, value="384x256",
                                   label="Resolution (multiples of 32)", allow_custom_value=True)
                frames = gr.Slider(22, 345, value=56, step=1, label="Frames @ 24 fps")
                steps = gr.Dropdown([50], value=50, label="Scheduler steps",
                                    info="50 is the only pre-baked schedule in this install.")
                seed = gr.Number(value=42, precision=0, label="Seed")
            with gr.Row():
                run_btn = gr.Button("Generate", variant="primary", scale=3)
                cancel_btn = gr.Button("Cancel", scale=1)
            status = gr.Markdown("Idle.")
            bar = gr.Slider(0, 100, value=0, label="Progress %", interactive=False)
            log_box = gr.Textbox(label="Log", lines=10, max_lines=14, autoscroll=True)
        with gr.Column(scale=2):
            video = gr.Video(label="Output (with audio)", autoplay=False)
            download = gr.File(label="Download")
            history = gr.Dropdown(_outputs(), label="Previous renders", filterable=False)
            refresh = gr.Button("Refresh list")

    mode.change(show_mode, mode, [panel_t2va, panel_fl2va, panel_ref2va])
    run_btn.click(
        generate,
        [mode, prompt, size, frames, steps, seed,
         first_img, last_img, ref_imgs, ref_audio, ref_video, ref_edge],
        [status, bar, video, log_box, download, history],
        api_name="generate",
    )
    cancel_btn.click(cancel, None, status, queue=False)
    refresh.click(refresh_history, None, history)
    history.change(lambda p: p, history, video)

if __name__ == "__main__":
    user = os.environ.get("H3_UI_USER", "h3")
    password = os.environ.get("H3_UI_PASS", "")
    auth = (user, password) if password else None
    port = int(os.environ.get("H3_UI_PORT", "7860"))
    demo.queue(default_concurrency_limit=1, max_size=16)
    demo.launch(
        server_name="0.0.0.0",
        server_port=port,
        auth=auth,
        allowed_paths=[OUTDIR],
        show_error=True,
    )
