#!/bin/bash
# Install (or update) the Genkan home server on this Mac and keep it running under launchd.
# Builds genkand/genkanctl from this checkout, copies everything to $GENKAN_HOME (default ~/genkan),
# writes the launchd jobs and starts genkand. See README.md for the full walk-through.
#   tools/install.sh                  build, install, (re)start
#   tools/install.sh --no-build       install and restart without rebuilding
#   tools/install.sh --show-pairing   print the pairing password the app asks for
#   tools/install.sh --uninstall      stop and remove the user jobs (prints the sudo step for the daemons)
#   FORCE=1 tools/install.sh          restart genkand even while a visitor is at the door
#   SIGN_ID="Apple Development: ..."  optional: sign the binaries with your own identity (see README)
#
# Layout under $GENKAN_HOME: bin/ (genkand, genkanctl, watchdog), vendor/bin/go2rtc, sidecar/, models/,
# config/, launchd/ (generated plists), var-live/ (database, media, logs, run, secrets).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
G=${GENKAN_HOME:-$HOME/genkan}
S=$G/var-live/secrets
LA=$HOME/Library/LaunchAgents
UIDN=$(id -u)

case "${1:-}" in
  --show-pairing)
    cat "$S/pairing"; exit 0 ;;
  --uninstall)
    for l in id.genkan.genkand id.genkan.watchdog; do
      launchctl bootout "gui/$UIDN/$l" 2>/dev/null || true
      rm -f "$LA/$l.plist"
    done
    echo "user jobs removed. To remove the root daemons too: sudo $G/install-daemons.sh --remove"
    echo "Your data stays in $G/var-live (delete the folder to erase faces, clips and history)."
    exit 0 ;;
esac

[ "$(uname -s)/$(uname -m)" = Darwin/arm64 ] || { echo "Genkan needs a Mac with Apple silicon" >&2; exit 1; }
command -v uv >/dev/null || { echo "uv is missing: brew install uv" >&2; exit 1; }
[ -x /opt/homebrew/bin/ffmpeg ] || { echo "ffmpeg is missing: brew install ffmpeg" >&2; exit 1; }

# Settings: config/genkan.live.json (yours, gitignored), created from the example on first run.
CONF=config/genkan.live.json
if [ ! -f "$CONF" ]; then
  cp config/genkan.live.example.json "$CONF"
  echo "created $CONF from the example"
fi
if [ -n "${DOOR_HOST:-}" ]; then
  /usr/bin/python3 - "$CONF" "$DOOR_HOST" <<'PY'
import json, sys
p, host = sys.argv[1], sys.argv[2]
c = json.load(open(p))
c["doorHost"] = host
json.dump(c, open(p, "w"), ensure_ascii=False, indent=2)
PY
fi
cfg() { /usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], sys.argv[3]))' "$CONF" "$1" "$2"; }
DOOR_HOST=$(cfg doorHost "")
DOOR_USER=$(cfg doorUser admin)
API_PORT=$(cfg apiPort 7443)
# Optional telemetry for the sidecar (genkand reads otlpEndpoint itself); empty = off.
OTLP=$(cfg otlpEndpoint "")
PYRO=$(cfg pyroscopeAddress "")
if [ -z "$DOOR_HOST" ] || [ "$DOOR_HOST" = CHANGE-ME ]; then
  echo "Set the doorbell's IP address first: DOOR_HOST=<ip> tools/install.sh  (or edit doorHost in $CONF)" >&2
  exit 1
fi

if [ "${1:-}" != --no-build ]; then
  (cd server && swift build -c release --product genkand && swift build -c release --product genkanctl)
fi
BIN=$(cd server && swift build -c release --show-bin-path)
[ -x vendor/bin/go2rtc ] || tools/fetch-go2rtc.sh

mkdir -p "$G/bin" "$G/vendor/bin" "$G/launchd" "$S" "$G/var-live/logs" "$G/var-live/run"
chmod 700 "$S" "$G/var-live/logs"
# Never replace a binary that launchd is running in place: copy, then rename.
for b in genkand genkanctl; do cp "$BIN/$b" "$G/bin/.$b.new" && mv -f "$G/bin/.$b.new" "$G/bin/$b"; done
cp vendor/bin/go2rtc "$G/vendor/bin/.go2rtc.new" && mv -f "$G/vendor/bin/.go2rtc.new" "$G/vendor/bin/go2rtc"
if [ -n "${SIGN_ID:-}" ]; then
  for b in genkand genkanctl; do codesign -f -s "$SIGN_ID" --timestamp=none "$G/bin/$b"; done
fi
xattr -dr com.apple.quarantine "$G/bin" "$G/vendor/bin" 2>/dev/null || true
rsync -a --delete models config "$G/"
rsync -a --delete --exclude .venv --exclude .pytest_cache --exclude __pycache__ --exclude .ruff_cache sidecar "$G/"

# The sidecar daemon runs as root; if it ever left root-owned files in the venv, uv (running as you) cannot
# update it. install-daemons.sh hands them back.
if find "$G/sidecar/.venv" -user root -print -quit 2>/dev/null | grep -q .; then
  echo "root-owned files in $G/sidecar/.venv: run 'sudo $G/install-daemons.sh' once, then install again" >&2
  exit 1
fi
(cd "$G/sidecar" && uv sync --frozen --no-dev -q)

# --- secrets (all chmod 600, all under var-live/secrets)
if [ ! -s "$S/door" ]; then
  printf "Password of the doorbell user '%s' (input hidden): " "$DOOR_USER"
  read -rs pw; echo
  [ -n "$pw" ] || { echo "no password given" >&2; exit 1; }
  (umask 077; printf '%s\n' "$pw" > "$S/door")
  unset pw
fi
chmod 600 "$S/door"
if [ ! -s "$S/pairing" ]; then
  # Readable but strong: 4 groups of 4 from an unambiguous alphabet (~80 bits).
  (umask 077; /usr/bin/python3 -c 'import secrets; a="abcdefghjkmnpqrstuvwxyz23456789"; print("-".join("".join(secrets.choice(a) for _ in range(4)) for _ in range(4)))' > "$S/pairing")
  echo "new pairing password: $(cat "$S/pairing")"
fi
KEY=$HOME/.config/anthropic/api_key
if [ ! -s "$KEY" ]; then
  if [ -n "${ANTHROPIC_API_KEY:-}" ]; then k=$ANTHROPIC_API_KEY; else
    printf "Anthropic API key for the AI butler (input hidden; leave empty to run with fixed replies only): "
    read -rs k; echo
  fi
  if [ -n "$k" ]; then
    mkdir -p "$(dirname "$KEY")" && chmod 700 "$(dirname "$KEY")"
    (umask 077; printf '%s\n' "$k" > "$KEY")
  else
    echo "no API key: the butler answers with fixed phrases only (add $KEY later and run this again)"
  fi
  unset k
fi

# --- launchd jobs
# plist <file> <label> <program arguments xml> <extra keys>
plist() {
  cat > "$1" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$2</string>
  <key>ProgramArguments</key><array>$3</array>
  <key>WorkingDirectory</key><string>$G</string>
  <key>EnvironmentVariables</key><dict><key>PATH</key><string>/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>PYTHONPYCACHEPREFIX</key><string>$G/var-live/run/pycache</string></dict>
  <key>RunAtLoad</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>StandardOutPath</key><string>$G/var-live/logs/$2.log</string>
  <key>StandardErrorPath</key><string>$G/var-live/logs/$2.log</string>
$4
</dict>
</plist>
PLIST
}
# <string> elements for ProgramArguments, XML-escaped (the go2rtc command line contains "2>&1").
s() { for a in "$@"; do printf '<string>%s</string>' "$(printf '%s' "$a" | /usr/bin/sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')"; done; }

# The two processes that talk to the doorbell run as root launchd daemons: macOS local-network privacy
# blocks LAN connections from background user processes until someone clicks "Allow" on the Mac's screen;
# root daemons are exempt. Installing or restarting them needs sudo (install-daemons.sh).
DAEMON_KEYS="  <key>KeepAlive</key><true/>"
SIDECAR_ARGS=("$G/sidecar/.venv/bin/bcp-sidecar" --socket "$G/var-live/run/bcp.sock" --host "$DOOR_HOST" --user "$DOOR_USER" --password-file "$S/door")
[ -n "$OTLP" ] && SIDECAR_ARGS+=(--otlp-endpoint "$OTLP")
[ -n "$PYRO" ] && SIDECAR_ARGS+=(--pyroscope "$PYRO")
plist "$G/launchd/id.genkan.sidecar.plist" id.genkan.sidecar "$(s "${SIDECAR_ARGS[@]}")" "$DAEMON_KEYS"
# go2rtc logs the doorbell's FLV URL, password included, on pull errors: mask it before it reaches the log.
REDACT='s/password=[^[:space:]\\"]*/password=***/g'
plist "$G/launchd/id.genkan.go2rtc.plist" id.genkan.go2rtc "$(s /bin/sh -c "\"$G/vendor/bin/go2rtc\" -config \"$G/var-live/run/go2rtc.yaml\" 2>&1 | /usr/bin/sed -l -E '$REDACT'")" "$DAEMON_KEYS"

cat > "$G/install-daemons.sh" <<'SH'
#!/bin/bash
# Run with sudo: installs (or, with --remove, removes) the Genkan launchd daemons that reach the doorbell.
set -euo pipefail
G=$(cd "$(dirname "$0")" && pwd)
[ "$(id -u)" = 0 ] || { echo "run with sudo: sudo $0 $*" >&2; exit 1; }
if [ "${1:-}" = --remove ]; then
  for l in id.genkan.sidecar id.genkan.go2rtc; do
    launchctl bootout "system/$l" 2>/dev/null || true
    rm -f "/Library/LaunchDaemons/$l.plist"
  done
  echo "removed id.genkan.sidecar id.genkan.go2rtc"; exit 0
fi
# Hand back anything the root sidecar wrote into the venv, so installs can update it as the owner.
OWNER=$(stat -f %Su "$G")
find "$G/sidecar" -name __pycache__ -user root -prune -exec rm -rf {} +
chown -R "$OWNER" "$G/sidecar"
for l in id.genkan.sidecar id.genkan.go2rtc; do
  launchctl bootout "system/$l" 2>/dev/null || true
  # bootout returns before the old process has exited; bootstrapping too early fails with an I/O error.
  for _ in $(seq 1 30); do launchctl print "system/$l" >/dev/null 2>&1 || break; sleep 0.5; done
  install -m 644 -o root -g wheel "$G/launchd/$l.plist" "/Library/LaunchDaemons/$l.plist"
  for _ in 1 2 3 4 5; do launchctl bootstrap system "/Library/LaunchDaemons/$l.plist" 2>/dev/null && break; sleep 2; done
  launchctl print "system/$l" >/dev/null 2>&1 || { echo "FAILED to start $l"; exit 1; }
done
# genkand rewrites go2rtc.yaml at start and cannot restart a root go2rtc itself.
launchctl kickstart -k system/id.genkan.go2rtc
echo "installed id.genkan.sidecar id.genkan.go2rtc"
SH
chmod 755 "$G/install-daemons.sh"
DAEMONS_OK=1
for l in id.genkan.sidecar id.genkan.go2rtc; do
  cmp -s "$G/launchd/$l.plist" "/Library/LaunchDaemons/$l.plist" || DAEMONS_OK=0
done

mkdir -p "$LA"
# genkand runs as you (it needs your login session for speech recognition and voices). KeepAlive: restarted
# whatever way it exits.
plist "$LA/id.genkan.genkand.plist" id.genkan.genkand "$(s "$G/bin/genkand" --config "$G/config/genkan.live.json" --root "$G" --var "$G/var-live")" "  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>"
# Watchdog: launchd only notices a genkand that exits, not one that hangs. Every minute the owner API must
# answer (401 without a token is an answer); after 3 silent minutes in a row genkand is restarted.
cat > "$G/bin/genkan-watchdog.sh" <<WD
#!/bin/bash
G="$G"
STATE=\$G/var-live/run/watchdog-misses
[ -e "\$G/var-live/run/deploying" ] && exit 0
code=\$(curl -s -m 10 -o /dev/null -w '%{http_code}' http://127.0.0.1:$API_PORT/v1/status)
if [ "\$code" = 401 ] || [ "\$code" = 200 ]; then rm -f "\$STATE"; exit 0; fi
n=\$(( \$(cat "\$STATE" 2>/dev/null || echo 0) + 1 ))
echo \$n > "\$STATE"
if [ \$n -ge 3 ]; then
  echo "\$(date '+%F %T') genkand not answering for \$n minutes (http \$code): restarting"
  launchctl kickstart -k "gui/\$(id -u)/id.genkan.genkand"
  rm -f "\$STATE"
fi
WD
chmod 755 "$G/bin/genkan-watchdog.sh"
plist "$LA/id.genkan.watchdog.plist" id.genkan.watchdog "$(s "$G/bin/genkan-watchdog.sh")" "  <key>StartInterval</key><integer>60</integer>"
/usr/bin/sed -i '' '/<key>RunAtLoad<\/key>/d' "$LA/id.genkan.watchdog.plist"   # first check a minute after load
launchctl bootout "gui/$UIDN/id.genkan.watchdog" 2>/dev/null || true
launchctl bootstrap "gui/$UIDN" "$LA/id.genkan.watchdog.plist"

touch "$G/var-live/run/deploying"
trap 'rm -f "$G/var-live/run/deploying"' EXIT
# Never cut a visitor off mid-conversation: genkand keeps run/visit-active while a visit is on.
BUSY=$G/var-live/run/visit-active
WAIT_IDLE=${WAIT_IDLE:-300}
if [ "${FORCE:-0}" != 1 ]; then
  waited=0
  while [ -e "$BUSY" ] && pgrep -f "$G/bin/genkand" >/dev/null && [ $waited -lt "$WAIT_IDLE" ]; do
    [ $waited = 0 ] && echo "a visit is on: waiting for it to end before restarting genkand"
    sleep 2; waited=$((waited + 2))
  done
fi
launchctl bootout "gui/$UIDN/id.genkan.genkand" 2>/dev/null || true
for _ in $(seq 1 20); do launchctl print "gui/$UIDN/id.genkan.genkand" >/dev/null 2>&1 || break; sleep 0.5; done
for _ in 1 2 3; do launchctl bootstrap "gui/$UIDN" "$LA/id.genkan.genkand.plist" && break; sleep 2; done
for _ in $(seq 1 60); do
  # Up and locked: status answers 401 without a token.
  [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$API_PORT/v1/status")" = 401 ] && break
  sleep 1
done

echo "--- genkand"; tail -n 5 "$G/var-live/logs/id.genkan.genkand.log" 2>/dev/null || true
if [ $DAEMONS_OK = 0 ]; then
  echo
  echo "ACTION NEEDED: install or update the doorbell daemons (once after each change):"
  echo "  sudo $G/install-daemons.sh"
fi
echo
echo "Pairing password for the app: $(cat "$S/pairing")   (again: tools/install.sh --show-pairing)"
