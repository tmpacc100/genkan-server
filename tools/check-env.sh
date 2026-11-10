#!/bin/bash
# Preflight for the server Mac: hardware, OS, toolchain, helper programs and voices.
set -uo pipefail
cd "$(dirname "$0")/.."
fail=0
# pipefail off inside checks: `grep -q` closing the pipe early made the producer die of SIGPIPE.
need() { if ! (set +o pipefail; eval "$2") >/dev/null 2>&1; then echo "missing: $1"; fail=1; else echo "ok:      $1"; fi; }
want() { if ! (set +o pipefail; eval "$2") >/dev/null 2>&1; then echo "warning: $1"; else echo "ok:      $1"; fi; }
need "Mac with Apple silicon" "[ \"\$(uname -m)\" = arm64 ]"
need "macOS 26 or later" "[ \"\$(sw_vers -productVersion | cut -d. -f1)\" -ge 26 ]"
need "Swift 6.2 or later (Xcode or Command Line Tools)" "swift --version 2>&1 | grep -qE 'Swift version (6\\.([2-9]|[1-9][0-9])|[7-9])'"
need "ffmpeg (brew install ffmpeg)" "test -x /opt/homebrew/bin/ffmpeg"
need "uv (brew install uv)" "command -v uv"
need "go2rtc v1.9.15 (tools/fetch-go2rtc.sh)" "test \"\$(shasum -a 256 vendor/bin/go2rtc | cut -d' ' -f1)\" = d69780b0ed222866f2a9a8160537bae9936887ff467626ccba00b8840c609266"
need "SQLite FTS5 trigram" "sqlite3 :memory: \"create virtual table t using fts5(x, tokenize='trigram')\""
want "Japanese voice Kyoko (Enhanced) (System Settings > Accessibility > Spoken Content)" "say -v '?' | grep -q 'Kyoko (Enhanced)'"
want "Anthropic API key in ~/.config/anthropic/api_key (without it: fixed replies only)" "test -s \"\$HOME/.config/anthropic/api_key\" || test -n \"\${ANTHROPIC_API_KEY:-}\""
avail=$(df -g / | awk 'NR==2 {print $4}')
[ "${avail:-0}" -ge 8 ] || { echo "missing: 8 GB free disk (have ${avail} GB)"; fail=1; }
[ $fail -eq 0 ] && echo "environment ok"
exit $fail
