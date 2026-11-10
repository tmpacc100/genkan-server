#!/bin/bash
# Download the pinned go2rtc binary (v1.9.15, darwin/arm64) and verify it (research C11).
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p vendor/bin
tmp=$(mktemp -d)
curl -fsSL --retry 3 -o "$tmp/go2rtc.zip" https://github.com/AlexxIT/go2rtc/releases/download/v1.9.15/go2rtc_mac_arm64.zip
unzip -o -q "$tmp/go2rtc.zip" -d "$tmp"
echo "d69780b0ed222866f2a9a8160537bae9936887ff467626ccba00b8840c609266  $tmp/go2rtc" | shasum -a 256 -c -
install -m 0755 "$tmp/go2rtc" vendor/bin/go2rtc
xattr -d com.apple.quarantine vendor/bin/go2rtc 2>/dev/null || true
vendor/bin/go2rtc -version
