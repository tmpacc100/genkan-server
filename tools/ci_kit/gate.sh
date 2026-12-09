#!/bin/bash
# Default quality gate for a Flutter project (ci-kit). A project that has its own tools/ci.sh runs that
# instead; otherwise: pub get, analyze (zero warnings), test (all cores, random order), debug builds.
#
#   tools/ci_kit/gate.sh mac      # analyze + test + apk + iOS simulator (when ios/ exists)
#   tools/ci_kit/gate.sh win      # analyze + test + apk
#   tools/ci_kit/gate.sh github   # analyze + test + apk
#
# env: CI_GATE_BUILDS=0 skips the native builds (tests only).
set -u
cd "$(dirname "$0")/../.." || exit 2
where=${1:-mac}
# A local run waits in the machine-wide CI queue like a runner job (ci-kit machine/queue_local.sh).
# shellcheck disable=SC1091
[ -f "$HOME/ci-kit/bin/queue_local.sh" ] && . "$HOME/ci-kit/bin/queue_local.sh"
if [ -x tools/ci.sh ]; then echo "gate: project tools/ci.sh"; exec tools/ci.sh; fi

NCPU=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo "${NUMBER_OF_PROCESSORS:-4}")
SEED=${SEED:-$((RANDOM * 32768 + RANDOM))}
results=() status=0
step() { # name, command...
  local name=$1 t0 rc; shift
  echo "::group::$name"; t0=$(date +%s)
  "$@"; rc=$?
  echo "::endgroup::"
  results+=("$(printf '%-24s %s %4ss' "$name" "$([ $rc = 0 ] && echo ok || echo FAIL)" $(($(date +%s) - t0)))")
  [ $rc = 0 ] || status=1
}
step "pub get" flutter pub get
# Errors and warnings fail; infos (style hints) are reported but do not (enrolled projects carry old ones).
step "analyze" flutter analyze --no-fatal-infos
if [ -d test ] && find test -name '*_test.dart' | grep -q .; then
  echo "gate: test order seed $SEED (reproduce: flutter test --test-randomize-ordering-seed=$SEED)"
  step "test" flutter test --reporter=failures-only --concurrency="$NCPU" --test-randomize-ordering-seed="$SEED"
fi
if [ "${CI_GATE_BUILDS:-1}" != 0 ]; then
  [ -d android ] && step "apk (debug)" flutter build apk --debug
  [ "$where" = mac ] && [ -d ios ] && step "ios simulator (debug)" flutter build ios --simulator --debug
fi
echo "gate ($where):"; printf '  %s\n' "${results[@]}"
exit $status
