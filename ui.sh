#!/usr/bin/env bash
# Start the Gradio UI and expose it through a public Cloudflare quick tunnel.
#
#   ./ui.sh
#
# Prints the public https://<random>.trycloudflare.com URL and the login.
# Ctrl-C stops both the UI and the tunnel.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

PORT="${H3_UI_PORT:-7860}"
UILIB="$ROOT/.ui-lib"
AUTHFILE="$ROOT/.ui-auth"
CFD="$ROOT/.cache/cloudflared"
LOGDIR="$ROOT/.logs"
PIDFILE="$ROOT/.logs/ui.pid"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m  x\033[0m %s\n' "$*" >&2; exit 1; }

[[ -f "$ROOT/models/h3/processor/vocab.txt" ]] || die "models missing — run ./setup.sh first"
mkdir -p "$LOGDIR" "$ROOT/.cache"

# ------------------------------------------------------------------ gradio
if ! PYTHONPATH="$UILIB" python3 -c 'import gradio' >/dev/null 2>&1; then
    log "installing gradio into .ui-lib (first run only)"
    python3 -m pip install --quiet --upgrade --target "$UILIB" gradio ||
        die "could not install gradio"
fi

# ------------------------------------------------------------------- auth
# No password by default: the quick-tunnel hostname is the secret.
#   H3_UI_PASS=secret  -> require that password (user: h3 or H3_UI_USER)
#   H3_UI_AUTH=1       -> generate a random password once and keep it in .ui-auth
UI_USER="${H3_UI_USER:-h3}"
UI_PASS="${H3_UI_PASS:-}"
if [[ -z "$UI_PASS" && "${H3_UI_AUTH:-0}" == "1" ]]; then
    if [[ -f "$AUTHFILE" ]]; then
        UI_USER="$(cut -d: -f1 "$AUTHFILE")"
        UI_PASS="$(cut -d: -f2- "$AUTHFILE")"
    else
        UI_PASS="$(python3 -c 'import secrets; print(secrets.token_urlsafe(9))')"
        printf '%s:%s\n' "$UI_USER" "$UI_PASS" >"$AUTHFILE"
        chmod 600 "$AUTHFILE"
    fi
fi
[[ "${H3_UI_NO_AUTH:-0}" == "1" ]] && UI_PASS=""

# --------------------------------------------------------------- tunnel bin
TUNNEL=1
[[ "${H3_UI_NO_TUNNEL:-0}" == "1" ]] && TUNNEL=0
if ((TUNNEL)) && [[ ! -x "$CFD" ]]; then
    log "downloading cloudflared"
    curl -fL --retry 3 -o "$CFD.part" \
        https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 ||
        die "could not download cloudflared"
    chmod +x "$CFD.part" && mv "$CFD.part" "$CFD"
fi

# -------------------------------------------------------------------- app
if ss -ltn 2>/dev/null | grep -q ":$PORT "; then
    die "port $PORT is already in use; set H3_UI_PORT to something else"
fi

cleanup() {
    trap - EXIT INT TERM
    [[ -n "${APP_PID:-}" ]] && kill "$APP_PID" 2>/dev/null || true
    [[ -n "${TUN_PID:-}" ]] && kill "$TUN_PID" 2>/dev/null || true
    rm -f "$PIDFILE"
}
trap cleanup EXIT INT TERM

log "starting Gradio on 127.0.0.1:$PORT"
H3_UI_PORT="$PORT" H3_UI_USER="$UI_USER" H3_UI_PASS="$UI_PASS" \
    PYTHONPATH="$UILIB" python3 "$ROOT/app.py" >"$LOGDIR/ui.log" 2>&1 &
APP_PID=$!
echo "$APP_PID" >"$PIDFILE"

ready=0
for _ in $(seq 1 90); do
    if ! kill -0 "$APP_PID" 2>/dev/null; then
        tail -20 "$LOGDIR/ui.log" >&2
        die "the UI exited during startup"
    fi
    if curl -sf -o /dev/null "http://127.0.0.1:$PORT/"; then ready=1; break; fi
    sleep 1
done
((ready)) || { tail -20 "$LOGDIR/ui.log" >&2; die "UI did not become ready"; }

if [[ -n "$UI_PASS" ]]; then
    echo "    local : http://127.0.0.1:$PORT   (user: $UI_USER  pass: $UI_PASS)"
else
    echo "    local : http://127.0.0.1:$PORT   (no auth)"
fi

# ----------------------------------------------------------------- tunnel
if ((TUNNEL)); then
    log "opening public tunnel"
    URL=""
    for attempt in 1 2 3; do
        : >"$LOGDIR/tunnel.log"
        "$CFD" tunnel --no-autoupdate --url "http://127.0.0.1:$PORT" >"$LOGDIR/tunnel.log" 2>&1 &
        TUN_PID=$!
        for _ in $(seq 1 45); do
            URL="$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' "$LOGDIR/tunnel.log" 2>/dev/null | head -n1 || true)"
            [[ -n "$URL" ]] && break
            kill -0 "$TUN_PID" 2>/dev/null || break
            sleep 1
        done
        [[ -n "$URL" ]] && break
        kill "$TUN_PID" 2>/dev/null || true
        wait "$TUN_PID" 2>/dev/null || true
        TUN_PID=""
        if grep -q '429' "$LOGDIR/tunnel.log" 2>/dev/null; then
            warn "Cloudflare rate-limited quick tunnels (attempt $attempt/3)"
        else
            warn "tunnel attempt $attempt/3 failed"
        fi
        sleep 10
    done

    # Fallback: localhost.run over SSH.
    if [[ -z "$URL" ]] && command -v ssh >/dev/null 2>&1; then
        log "falling back to localhost.run"
        : >"$LOGDIR/tunnel.log"
        ssh -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 \
            -o ExitOnForwardFailure=yes -R 80:localhost:"$PORT" nokey@localhost.run \
            >>"$LOGDIR/tunnel.log" 2>&1 &
        TUN_PID=$!
        for _ in $(seq 1 45); do
            URL="$(grep -Eo 'https://[a-z0-9.-]+\.lhr\.life' "$LOGDIR/tunnel.log" 2>/dev/null | head -n1 || true)"
            [[ -n "$URL" ]] && break
            kill -0 "$TUN_PID" 2>/dev/null || break
            sleep 1
        done
    fi

    if [[ -n "$URL" ]]; then
        printf '%s\n' "$URL" >"$ROOT/.ui-url"
        echo
        echo "  PUBLIC: $URL"
        echo
    else
        warn "no public URL; see $LOGDIR/tunnel.log (UI still reachable locally)"
    fi
fi

log "UI is running — Ctrl-C to stop"
wait "$APP_PID"
