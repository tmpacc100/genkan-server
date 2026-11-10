#!/bin/bash
# Privacy firewall (design §6.6 layer 2): the brain and the reducer may not import media frameworks, so
# nothing visual or audible can reach the Claude request builders.
set -euo pipefail
cd "$(dirname "$0")/.."
bad=$(grep -rnE "^import (Vision|CoreML|AVFoundation|AVFAudio|MediaIntelligence|Speech|CoreImage|ImageIO|VideoToolbox|GenkanMedia|GenkanSpeech|GenkanPerception)" \
      server/Sources/GenkanBrain server/Sources/GenkanCore || true)
if [ -n "$bad" ]; then echo "privacy firewall violated:"; echo "$bad"; exit 1; fi
if grep -rn "URLSession" server/Sources/GenkanBrain | grep -v "URLSessionClaudeTransport\|URLSession(configuration" | grep -q "URLSession.shared"; then
  echo "GenkanBrain must use its own gated transport, not URLSession.shared"; exit 1
fi
echo "imports ok"
