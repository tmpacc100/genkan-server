#!/bin/bash
# Quality gate. ci-kit runs it on every push (M1, then GitHub-hosted, then M5); it also runs locally.
#   1. OSV-Scanner: no known vulnerability in the SwiftPM and sidecar lockfiles (exceptions: osv-scanner.toml)
#   2. gitleaks: no secret anywhere in the git history (reviewed false positives: .gitleaksignore)
#   3. the test suites (Swift server + shared package, Python sidecar)
set -euo pipefail
cd "$(dirname "$0")/.."
CACHE=${CI_TOOLS_CACHE:-$HOME/.cache/ci-tools}
OSV_SCANNER_VERSION=2.7.1   # google/osv-scanner
GITLEAKS_VERSION=8.30.1     # gitleaks/gitleaks
os=$(uname -s | tr '[:upper:]' '[:lower:]'); arch=$(uname -m); [ "$arch" = x86_64 ] && arch=amd64

# fetch <name> <version> <url> <sums url> <asset> [path of the binary inside a .tar.gz]: pinned, checksum-verified
fetch() {
  local name=$1 url=$3 sums=$4 asset=$5 inner=${6:-} dir="$CACHE/$1-$2"
  if [ ! -x "$dir/$name" ]; then
    local tmp; tmp=$(mktemp -d)
    curl -fsSL -o "$tmp/$asset" "$url" && curl -fsSL -o "$tmp/sums" "$sums"
    local want got
    want=$(awk -v a="$asset" '$2==a || $2=="*"a {print $1}' "$tmp/sums")
    got=$(shasum -a 256 "$tmp/$asset" 2>/dev/null || sha256sum "$tmp/$asset"); got=${got%% *}
    [ -n "$want" ] && [ "$want" = "$got" ] || { echo "checksum mismatch: $asset" >&2; exit 1; }
    if [ -n "$inner" ]; then (cd "$tmp" && tar xzf "$asset"); else inner=$asset; fi
    mkdir -p "$dir" && install -m 755 "$tmp/$inner" "$dir/$name" && rm -rf "$tmp"
  fi
  echo "$dir/$name"
}

v=$OSV_SCANNER_VERSION
osv=$(fetch osv-scanner "$v" \
  "https://github.com/google/osv-scanner/releases/download/v$v/osv-scanner_${os}_$arch" \
  "https://github.com/google/osv-scanner/releases/download/v$v/osv-scanner_SHA256SUMS" \
  "osv-scanner_${os}_$arch")
echo "== osv-scanner (server, Packages, sidecar)"
"$osv" scan source -r --config osv-scanner.toml server Packages sidecar

v=$GITLEAKS_VERSION; ga=$arch; [ "$ga" = amd64 ] && ga=x64   # gitleaks names it x64
gitleaks=$(fetch gitleaks "$v" \
  "https://github.com/gitleaks/gitleaks/releases/download/v$v/gitleaks_${v}_${os}_$ga.tar.gz" \
  "https://github.com/gitleaks/gitleaks/releases/download/v$v/gitleaks_${v}_checksums.txt" \
  "gitleaks_${v}_${os}_$ga.tar.gz" gitleaks)
echo "== gitleaks (every commit)"
[ "$(git rev-parse --is-shallow-repository)" = true ] && git fetch -q --unshallow
"$gitleaks" git --no-banner --redact --log-level warn .

if [ "$os" = darwin ]; then
  # Build with Xcode 27 like the workstation that builds the shipped binary: the M1's default Xcode (26.6) still
  # serves other projects' CI, and its older SDK fails Swift 6 strict concurrency in GenkanSpeech.
  if [ -z "${DEVELOPER_DIR:-}" ]; then
    for x in "$HOME"/Applications/Xcode-27*.app /Applications/Xcode-27*.app; do
      [ -d "$x" ] && export DEVELOPER_DIR="$x/Contents/Developer"
    done
  fi
  echo "== toolchain: $(swift --version 2>&1 | head -1)"
  echo "== swift test (server)"; (cd server && swift test -q)
  echo "== swift test (GenkanShared)"; (cd Packages/GenkanShared && swift test -q)
else  # GitHub-hosted fallback is Linux; the packages are macOS 26 only (like ci-kit skips iOS builds there)
  echo "== swift test: skipped on $os (macOS-only packages; the M1/M5 run them)"
fi
echo "== pytest (sidecar)"; (cd sidecar && uv sync --frozen -q && uv run --frozen pytest -q -p no:cacheprovider)
echo "ci: all checks passed"
