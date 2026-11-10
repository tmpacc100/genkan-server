#!/bin/bash
# Try Genkan without a doorbell: a simulated D340W on this Mac that the 「玄関番」 app can pair with over
# your home Wi-Fi. The owner API listens on every interface and is locked behind a fresh pairing password;
# go2rtc and the simulator stay on loopback. The butler uses a scripted mock (no API key, no cost) unless
# BRAIN=claude is set.
#   tools/run-demo.sh                       start, print the pairing password
#   tools/run-demo.sh ring <scenario>       a simulated visitor rings (see sim/scenarios)
#   tools/run-demo.sh stop
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
export VAR=${VAR:-$ROOT/var-demo}
API_PORT=${API_PORT:-7443}
if [ "${1:-}" = stop ]; then tools/run-sim.sh stop; exit 0; fi
if [ "${1:-}" = ring ]; then
  GENKAN_URL=http://127.0.0.1:$API_PORT GENKAN_TOKEN=$(cat "$VAR/token") server/.build/debug/genkanctl ring "${2:?usage: run-demo.sh ring <scenario>}"
  exit 0
fi
[ -x server/.build/debug/genkand ] || (cd server && swift build)
[ -x vendor/bin/go2rtc ] || tools/fetch-go2rtc.sh
rm -rf "$VAR"
mkdir -p "$VAR/secrets"
chmod 700 "$VAR/secrets"
/usr/bin/python3 - "$ROOT/config/genkan.sim.json" "$VAR/genkan.demo.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["apiHost"] = "0.0.0.0"
c["bonjourName"] = "玄関番デモ"
json.dump(c, open(sys.argv[2], "w"), ensure_ascii=False, indent=2)
PY
(umask 077
 /usr/bin/python3 -c 'import secrets; a="abcdefghjkmnpqrstuvwxyz23456789"; print("-".join("".join(secrets.choice(a) for _ in range(4)) for _ in range(4)))' > "$VAR/secrets/pairing"
 openssl rand -hex 16 > "$VAR/token")
CONFIG=$VAR/genkan.demo.json TOKEN=$(cat "$VAR/token") SPEECH=${SPEECH:-oracle} BRAIN=${BRAIN:-mock} API_PORT=$API_PORT \
  tools/run-sim.sh > /dev/null
curl -s -X POST -H "Authorization: Bearer $(cat "$VAR/token")" "http://127.0.0.1:$API_PORT/test/seed" > /dev/null || true
echo "demo server: http://$(ipconfig getifaddr en0 || ipconfig getifaddr en1 || echo '<this Mac>'):$API_PORT  (Bonjour: 玄関番デモ)"
echo "pairing password: $(cat "$VAR/secrets/pairing")"
echo "ring the bell:    tools/run-demo.sh ring courier_yamato_day2"
echo "stop:             tools/run-demo.sh stop"
