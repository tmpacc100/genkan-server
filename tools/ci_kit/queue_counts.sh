#!/bin/bash
# Count the runs waiting for / running on each self-hosted gate machine, for route.sh.
# Prints "M1_RUNS=<n> WIN_RUNS=<n> M5_RUNS=<n>" (one run counts once however many of its jobs are on that label).
# Any API error prints nothing, so route.sh falls back to the heartbeats' busy flags.
#
# input env: REPO (owner/name), GH_TOKEN (actions:read), SELF_RUN (github.run_id, excluded)
set -u
: "${REPO:?}"
ids=$( { gh api "repos/$REPO/actions/runs?status=queued&per_page=50" --jq '.workflow_runs[].id' &&
  gh api "repos/$REPO/actions/runs?status=in_progress&per_page=50" --jq '.workflow_runs[].id'; } 2>/dev/null) || exit 0
m1=0 win=0 m5=0
for id in $ids; do
  [ "$id" = "${SELF_RUN:-}" ] && continue
  labels=$(gh api "repos/$REPO/actions/runs/$id/jobs?per_page=100" \
    --jq '[.jobs[] | select(.status != "completed") | .labels[]] | unique | join(" ")' 2>/dev/null) || exit 0
  case " $labels " in *" ci-m1 "*) m1=$((m1 + 1)) ;; esac
  case " $labels " in *" ci-win "*) win=$((win + 1)) ;; esac
  case " $labels " in *" ci-m5 "*) m5=$((m5 + 1)) ;; esac
done
echo "M1_RUNS=$m1 WIN_RUNS=$win M5_RUNS=$m5"
