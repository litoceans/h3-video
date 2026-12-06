#!/usr/bin/env bash
# One-time (idempotent) bootstrap for h3-ncnn-vulkan.
#
#   ./setup.sh
#
# Checks the GPU/Vulkan stack, installs the missing system bits, fetches the
# release binary and the T2VA model set, then verifies everything. Safe to run
# again: existing files are reused and downloads resume.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

RELEASE="${H3_RELEASE:-20261205}"
PKG_DIR="$ROOT/h3-ncnn-vulkan-$RELEASE-linux"
BIN="$PKG_DIR/h3-ncnn-vulkan"
MODELS="$ROOT/models"
HF_REPO="${H3_HF_REPO:-nihui-szyl/h3-ncnn}"
CACHE="$ROOT/.cache"
ZIP="$CACHE/h3-ncnn-vulkan-$RELEASE-linux.zip"
PYLIB="$ROOT/pylib"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m  x\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- system libs
log "checking Vulkan stack"
missing=()

if ! ldconfig -p 2>/dev/null | grep -q 'libvulkan\.so\.1'; then
    missing+=(libvulkan1)
fi
# libGLX_nvidia.so dlopen()s libEGL.so.1 while enumerating devices. Without it
# every NVIDIA ICD fails with vkCreateInstance -9 ("Found no drivers").
if ! ldconfig -p 2>/dev/null | grep -q 'libEGL\.so\.1'; then
    missing+=(libegl1)
fi
if ! command -v vulkaninfo >/dev/null 2>&1; then
    missing+=(vulkan-tools)
fi
if ! command -v curl >/dev/null 2>&1; then
    missing+=(curl)
fi
if ! command -v unzip >/dev/null 2>&1; then
    missing+=(unzip)
fi

if ((${#missing[@]})); then
    log "installing: ${missing[*]}"
    if [[ $(id -u) -ne 0 ]]; then
        die "missing ${missing[*]}; re-run as root (or install them and run this script again)"
    fi
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq >/dev/null 2>&1 || warn "apt-get update failed, trying install anyway"
        apt-get install -y -qq --no-install-recommends "${missing[@]}" ||
            die "apt-get failed for ${missing[*]}"
    else
        die "missing ${missing[*]} and no apt-get; install them manually"
    fi
else
    log "system libraries present"
fi

log "probing Vulkan device"
if command -v vulkaninfo >/dev/null 2>&1; then
    out="$(vulkaninfo --summary 2>/dev/null || true)"
    if ! grep -q 'deviceName' <<<"$out"; then
        die "Vulkan instance could not be created (see 'vulkaninfo --summary'); \
if this is an NVIDIA box make sure /dev/nvidia* is visible to the container"
    fi
    grep -E 'deviceName|driverName|driverInfo' <<<"$out" | sed 's/^/    /' >&2
else
    warn "vulkaninfo not available, skipping device probe"
fi

# ------------------------------------------------------------------- binary
log "checking h3-ncnn-vulkan $RELEASE"
if [[ ! -x "$BIN" ]]; then
    mkdir -p "$CACHE"
    if [[ ! -s "$ZIP" ]]; then
        url="https://github.com/nihui/h3-ncnn-vulkan/releases/download/$RELEASE/h3-ncnn-vulkan-$RELEASE-linux.zip"
        log "downloading release ZIP"
        curl -fL --retry 3 --retry-delay 2 -o "$ZIP.part" "$url"
        mv "$ZIP.part" "$ZIP"
    fi
    unzip -q -o "$ZIP" -d "$ROOT"
    [[ -x "$BIN" ]] || die "release ZIP did not contain $BIN"
else
    log "binary present"
fi

# ------------------------------------------------------------------- hf CLI
log "checking Hugging Face client"
if ! PYTHONPATH="$PYLIB" python3 -c 'import huggingface_hub' >/dev/null 2>&1; then
    if ! python3 -m pip --version >/dev/null 2>&1; then
        [[ $(id -u) -eq 0 ]] || die "huggingface_hub is missing and pip is not available; install python3-pip"
        log "installing python3-pip"
        apt-get update -qq >/dev/null 2>&1 || true
        apt-get install -y -qq --no-install-recommends python3-pip ||
            die "huggingface_hub is missing and pip is not available"
    fi
    log "installing huggingface_hub into ./pylib"
    mkdir -p "$PYLIB"
    python3 -m pip install --quiet --upgrade --target "$PYLIB" huggingface_hub ||
        die "could not install huggingface_hub"
    python3 -m pip install --quiet --upgrade --target "$PYLIB" hf_transfer 2>/dev/null || true
fi
if PYTHONPATH="$PYLIB" python3 -c 'import hf_transfer' >/dev/null 2>&1; then
    export HF_HUB_ENABLE_HF_TRANSFER=1
fi

# ------------------------------------------------------------------- models
log "checking model files (all modes, ~189 GiB on first run)"
mkdir -p "$MODELS"
includes=(
    'h3/LICENSE'
    'h3/NOTICE'
    'h3/processor/*'
    'h3/text_encoder/*'
    'h3/vision/*'
    'h3/vae/decoder.ncnn.*'
    'h3/vae/encoder_spatial.ncnn.*'
    'h3/vae/encoder_temporal.ncnn.*'
    'h3/audio_vae/decoder.ncnn.*'
    'h3/audio_vae/encoder.ncnn.*'
    'h3/transformer/fl2va/transformer-core.ncnn.*'
    'h3/transformer/fl2va/fixed-build/modulations.ncnn.*'
    'h3/transformer/fl2va/fixed-modulations-bf16-steps50-none.bin'
    'h3/transformer/fl2va/fixed-modulations-bf16-steps50-video.bin'
    'h3/transformer/ref2va/*'
)
hargs=()
for inc in "${includes[@]}"; do hargs+=(--include "$inc"); done

HF_HOME="$CACHE/huggingface" PYTHONPATH="$PYLIB" \
    "$PYLIB/bin/hf" download "$HF_REPO" --local-dir "$MODELS" "${hargs[@]}"

# ---------------------------------------------------------------- validation
log "verifying installation"
fail=0
need=(
    "h3/processor/vocab.txt:1"
    "h3/text_encoder/text_encoder.ncnn.bin:40000000000"
    "h3/text_encoder/embedding.bin:1000000000"
    "h3/transformer/fl2va/transformer-core.ncnn.bin:35000000000"
    "h3/transformer/fl2va/fixed-build/modulations.ncnn.bin:20000000000"
    "h3/transformer/fl2va/fixed-modulations-bf16-steps50-none.bin:800000000"
    "h3/vae/decoder.ncnn.bin:8000000000"
    "h3/audio_vae/decoder.ncnn.bin:200000000"
    "h3/vision/vision_encoder.ncnn.bin:1000000000"
    "h3/vae/encoder_spatial.ncnn.bin:200000000"
    "h3/vae/encoder_temporal.ncnn.bin:500000000"
    "h3/audio_vae/encoder.ncnn.bin:300000000"
    "h3/transformer/fl2va/fixed-modulations-bf16-steps50-video.bin:1000000000"
    "h3/transformer/ref2va/transformer-core.ncnn.bin:35000000000"
    "h3/transformer/ref2va/fixed-build/modulations.ncnn.bin:20000000000"
    "h3/transformer/ref2va/fixed-modulations-bf16-steps50-both.bin:1500000000"
)
for entry in "${need[@]}"; do
    file="${entry%%:*}"
    min="${entry##*:}"
    if [[ ! -f "$MODELS/$file" ]]; then
        warn "missing $file"
        fail=1
    elif (($(stat -c %s "$MODELS/$file") < min)); then
        warn "truncated $file"
        fail=1
    fi
done
if [[ -n "$(find "$MODELS" -name '*.incomplete' -print -quit 2>/dev/null)" ]]; then
    warn "incomplete downloads present"
    fail=1
fi
((fail == 0)) || die "model set incomplete; re-run ./setup.sh (downloads resume)"

log "ready: $(du -sh "$MODELS" | cut -f1) of weights"
echo
echo "Start generating with:"
echo "    ./start.sh \"A red ceramic teapot slowly rotates on a pale oak table in daylight.\""
echo "    ./start.sh --doctor        # environment + memory plan"
