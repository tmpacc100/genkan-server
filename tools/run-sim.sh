#!/bin/bash
# Start the simulated Genkan stack in the background: genkand (which supervises go2rtc) and d340sim.
#   SPEECH=dictation|oracle  BRAIN=claude|mock|off  VAR=<runtime dir>  API_PORT=7443  tools/run-sim.sh [stop]
#   CONFIG=<genkand config>  TOKEN=<owner token> (required when the config listens beyond loopback; see run-demo.sh)
# Needs a debug build first: (cd server && swift build)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
VAR=${VAR:-$ROOT/var}
SPEECH=${SPEECH:-dictation}
BRAIN=${BRAIN:-claude}
API_PORT=${API_PORT:-7443}
CONFIG=${CONFIG:-$ROOT/config/genkan.sim.json}
TOKEN=${TOKEN:-}
G_API=${G_API:-11984}
G_RTSP=${G_RTSP:-18554}
SIM_PORT=${SIM_PORT:-18081}
BIN=$ROOT/server/.build/debug
PIDS=$VAR/run/pids

stop() {
  if [ -f "$PIDS" ]; then
    while read -r pid; do kill "$pid" 2>/dev/null || true; done < "$PIDS"
    sleep 1
    # Graceful shutdown waits for open event streams; do not wait forever.
    while read -r pid; do kill -9 "$pid" 2>/dev/null || true; done < "$PIDS"
    rm -f "$PIDS"
  fi
  pkill -9 -f "genkand --config .* --var $VAR " 2>/dev/null || true
  pkill -9 -f "d340sim --root .* --bcp $VAR/" 2>/dev/null || true
  pkill -f "$VAR/run/go2rtc.yaml" 2>/dev/null || true
  pkill -f "door_ext -vn" 2>/dev/null || true
  pkill -f "d340sim-audio" 2>/dev/null || true
  # Anything still listening on our ports belongs to an older stack (possibly another VAR).
  for port in "$API_PORT" "$SIM_PORT" "$G_API" "$G_RTSP"; do
    lsof -ti "tcp:$port" -sTCP:LISTEN 2>/dev/null | xargs kill -9 2>/dev/null || true
  done
}
if [ "${1:-}" = stop ]; then stop; exit 0; fi
# stop() frees the ports below by force: never run next to an installed (launchd) genkand.
if launchctl print "gui/$(id -u)/id.genkan.genkand" >/dev/null 2>&1; then
  echo "the installed genkand is running (id.genkan.genkand): stop it first with tools/install.sh --uninstall" >&2
  exit 1
fi
stop
mkdir -p "$VAR/run" "$VAR/logs" "$VAR/secrets"
"$BIN/genkand" --config "$CONFIG" ${TOKEN:+--token "$TOKEN"} --root "$ROOT" --var "$VAR" --port "$API_PORT" \
  --speech "$SPEECH" --brain "$BRAIN" --bcp "$VAR/run/bcp.sock" --go2rtc-api "$G_API" --go2rtc-rtsp "$G_RTSP" \
  --sim-control "http://127.0.0.1:$SIM_PORT" > "$VAR/logs/genkand.log" 2>&1 &
echo $! > "$PIDS"
for _ in $(seq 1 100); do [ -s "$VAR/secrets/go2rtc" ] && break; sleep 0.1; done
PW=$(cat "$VAR/secrets/go2rtc")
ORACLE=""; [ "$SPEECH" = oracle ] && ORACLE="--oracle"
"$BIN/d340sim" --root "$ROOT" --bcp "$VAR/run/bcp.sock" --rtsp "rtsp://genkan:$PW@127.0.0.1:$G_RTSP/door_ext" \
  --control "$SIM_PORT" --work "$VAR/run" $ORACLE > "$VAR/logs/d340sim.log" 2>&1 &
echo $! >> "$PIDS"
# The open loopback API ignores the header; a token-protected one needs it.
AUTH="Authorization: Bearer ${TOKEN:-none}"
for _ in $(seq 1 150); do curl -sf -H "$AUTH" "http://127.0.0.1:$API_PORT/v1/status" >/dev/null 2>&1 && break; sleep 0.2; done
curl -s -H "$AUTH" "http://127.0.0.1:$API_PORT/v1/status"; echo
