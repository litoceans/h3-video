#!/usr/bin/env bash
# Daily driver for h3-ncnn-vulkan.
#
#   ./start.sh "A red ceramic teapot slowly rotates on a pale oak table in daylight."
#   ./start.sh -p "..." -s 640,352 -f 124 -o teapot.webm
#   ./start.sh --doctor
#
# Adds machine-appropriate memory budgets (unless you pass your own), keeps a log
# in .logs/last.log, and retries once with a smaller VRAM budget if the text
# encoder cannot fit its workspace.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$(compgen -G "$ROOT/h3-ncnn-vulkan-*-linux/h3-ncnn-vulkan" 2>/dev/null | head -n1 || true)"
MODELS="$ROOT/models/h3"
LOGDIR="$ROOT/.logs"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m  x\033[0m %s\n' "$*" >&2; exit 1; }

[[ -x "$BIN" ]] || die "h3-ncnn-vulkan is not installed yet — run ./setup.sh first"
[[ -f "$MODELS/processor/vocab.txt" ]] || die "model files are missing — run ./setup.sh first"

export H3_WEIGHT_TMPDIR="${H3_WEIGHT_TMPDIR:-$ROOT/.h3-paging}"
mkdir -p "$H3_WEIGHT_TMPDIR"

args=("$@")
doctor=0
if ((${#args[@]})) && [[ ${args[0]} == --doctor ]]; then
    doctor=1
    args=("${args[@]:1}")
fi
# Convenience: a leading bare word is the prompt.
if ((${#args[@]})) && [[ ${args[0]} != -* ]]; then
    args=(-p "${args[0]}" "${args[@]:1}")
fi

# The binary only prints its help when -h is the sole argument; forward it as-is.
if ((!doctor)); then
    for a in "${args[@]}"; do
        [[ $a == -h || $a == --help ]] && exec "$BIN" -h
    done
fi
nargs=${#args[@]}

has_flag() {
    local want=$1 a
    for a in "${args[@]}"; do [[ $a == "$want" ]] && return 0; done
    return 1
}
flag_value() {
    local want=$1 i
    for ((i = 0; i < ${#args[@]} - 1; i++)); do
        [[ ${args[i]} == "$want" ]] && { echo "${args[i + 1]}"; return 0; }
    done
    return 1
}

gpu=$(flag_value -g || echo 0)
gpu=${gpu:-0}

gpu_name=""
gpu_total=""
if command -v nvidia-smi >/dev/null 2>&1; then
    gpu_name=$(nvidia-smi --query-gpu=name --format=csv,noheader -i "$gpu" 2>/dev/null | head -n1 || true)
    gpu_total=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits -i "$gpu" 2>/dev/null | head -n1 | tr -dc '0-9' || true)
fi

# Leave 4 GiB free on the GPU: the planner's automatic budget otherwise leaves
# less than the text encoder's workspace on 46 GiB cards and admission fails.
if ! has_flag --vram-budget && [[ -n "$gpu_total" ]] && ((gpu_total > 8192)); then
    args+=(--vram-budget $(((gpu_total - 4096) / 512 * 512)))
fi

# Respect the container's memory cap when there is one (cgroup v2 or v1).
ram_limit_mib=""
ram_budget_mib=""
if ! has_flag --ram-budget; then
    limit=""
    if [[ -r /sys/fs/cgroup/memory.max ]]; then
        limit=$(cat /sys/fs/cgroup/memory.max)
    elif [[ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]]; then
        limit=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)
    fi
    if [[ $limit =~ ^[0-9]+$ ]] && ((limit < 1099511627776)); then
        ram_limit_mib=$((limit / 1048576))
        ram_budget_mib=$((ram_limit_mib - 2048))
        ((ram_budget_mib > 1024)) && args+=(--ram-budget "$ram_budget_mib")
    fi
fi

doctor_run() {
    echo "h3-ncnn-vulkan deployment"
    echo "  binary      : $BIN"
    echo "  models      : $MODELS ($(du -sh "$MODELS" 2>/dev/null | cut -f1))"
    echo "  paging dir  : $H3_WEIGHT_TMPDIR ($(df -h "$H3_WEIGHT_TMPDIR" | awk 'NR==2{print $4}') free)"
    echo "  GPU         : ${gpu_name:-unknown} (${gpu_total:-?} MiB)"
    echo "  Vulkan      : $(vulkaninfo --summary 2>/dev/null | awk -F'= ' '/deviceName/{print $2; exit}')"
    echo "  RAM budget  : $(flag_value --ram-budget || echo "${ram_budget_mib:-auto}") MiB${ram_limit_mib:+, cgroup limit ${ram_limit_mib} MiB}"
    echo "  VRAM budget : $(flag_value --vram-budget || echo 'auto') MiB"
    echo
    local eargs=("${args[@]}")
    local has_p=0 has_s=0 has_f=0 a
    for a in "${eargs[@]}"; do
        [[ $a == -p ]] && has_p=1
        [[ $a == -s ]] && has_s=1
        [[ $a == -f ]] && has_f=1
    done
    ((has_p)) || eargs+=(-p "A red ceramic teapot slowly rotates on a pale oak table in daylight.")
    ((has_s)) || eargs+=(-s 384,256)
    ((has_f)) || eargs+=(-f 56)
    eargs+=(--estimate-memory -o /tmp/h3-doctor.webm)
    "$BIN" -m "$MODELS" "${eargs[@]}"
}

if ((doctor)); then
    doctor_run
    exit 0
fi

if ((nargs == 0)); then
    "$BIN" -h >&2
    die "no prompt given; e.g. ./start.sh \"A red ceramic teapot rotates on a table.\""
fi

mkdir -p "$LOGDIR"
LOG="$LOGDIR/last.log"

if [[ -n "$gpu_name" ]]; then
    log "$gpu_name, $(flag_value --vram-budget || echo auto) MiB VRAM budget, \
$(flag_value --ram-budget || echo auto) MiB RAM budget"
fi

attempt=0
while :; do
    set +e
    if command -v stdbuf >/dev/null 2>&1; then
        stdbuf -oL -eL "$BIN" -m "$MODELS" "${args[@]}" 2>&1 | tee "$LOG"
    else
        "$BIN" -m "$MODELS" "${args[@]}" 2>&1 | tee "$LOG"
    fi
    rc=${PIPESTATUS[0]}
    set -e

    ((rc == 0)) && exit 0

    budget=$(flag_value --vram-budget || echo "")
    if ((attempt < 2)) && [[ -n "$budget" ]] && ((budget > 8192)) &&
        grep -q 'exceeds available memory' "$LOG"; then
        attempt=$((attempt + 1))
        new=$(((budget - 2048) / 512 * 512))
        warn "admission failed at ${budget} MiB VRAM; retrying with ${new} MiB"
        for ((i = 0; i < ${#args[@]} - 1; i++)); do
            [[ ${args[i]} == --vram-budget ]] && args[i + 1]=$new
        done
        continue
    fi

    die "generation failed (exit $rc); log: $LOG"
done
