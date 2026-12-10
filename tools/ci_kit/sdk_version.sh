#!/bin/bash
# Print "v=<flutter version>" for $GITHUB_OUTPUT: pubspec.yaml `environment: flutter: x.y.z` when pinned, else
# the version every ci-kit machine already has in its tool cache.
cd "$(dirname "$0")/../.." || exit 2
v=$(sed -nE "s/^  flutter: *['\"]?([0-9]+\.[0-9]+\.[0-9]+)['\"]?\s*$/\1/p" pubspec.yaml 2>/dev/null | head -1)
echo "v=${v:-3.47.7}"
