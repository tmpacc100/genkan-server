#!/bin/bash
# The route job's decision as a line in this machine's queue log (~/ci-kit/events.jsonl, read with `devq log`):
# where a run was sent and what route.sh said about it, next to what the queue itself logs (when each ticket
# arrived, waited, started, finished). The route job runs on a light runner of the M1 or the M5, so the line is
# in that machine's log.
# Usage: route_event.sh <went> [route.log] [key=value ...]   (REPO, SELF_RUN, SHA from the job's env)
# Never fails and prints nothing: a route step runs under `bash -e -o pipefail`, and a machine without the
# queue (GitHub-hosted, an older ~/ci-kit) has nothing to write to.
s="$HOME/ci-kit/bin/sched.py"
[ -x "$s" ] || exit 0
why=
[ -n "${2:-}" ] && [ -f "$2" ] && why=$(tr '\n' ';' <"$2" 2>/dev/null | cut -c1-600)
"$s" event route "repo=${REPO:-}" "run=${SELF_RUN:-}" "sha=${SHA:-}" "went=${1:-}" "why=$why" "${@:3}" >/dev/null 2>&1
exit 0
