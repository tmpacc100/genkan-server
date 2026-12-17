#!/bin/bash
# Decide where the quality gate runs: prints "m1", "github" or "m5" (used by the `route` job).
#
# input env:
#   STATUS      vars.M1_STATUS  (ci-kit machine/heartbeat.sh on the M1)
#   M1_QUEUE / M5_QUEUE  vars.M1_QUEUE / M5_QUEUE: "<unix time> <start s> <free MB> <tickets> [<est s> <runs>]"
#               (heartbeat.sh; start = when the machine's scheduler would start this repo's gate if it were
#               submitted now, est = the gate's time on that machine from its history; empty or older than
#               10 min = unknown, then the fixed order below is used)
#   M5_STATUS   vars.M5_STATUS  (ci-kit machine/heartbeat.sh on the M5)
#   GH_HOSTED   vars.GH_HOSTED: "<unix time> <reason>" when GitHub-hosted runners last refused to start a job
#               (free minutes used up; set by ci-kit machine/watchdog.sh). Empty = available.
#   M1_RUNS / M5_RUNS  quality / nightly runs with an unfinished job on that machine's gate label
#               (counted from the API by the route job; empty = unknown, then the heartbeat's busy flag is used)
#   FORCE       workflow_dispatch input: auto | m1 | github | m5 (empty = auto)
#   NOW         unix time (tests only; default: now)
#
# Order (user decision 2026-11-26): M1 -> GitHub -> M5. The Windows PC is no longer used (its runners and
# heartbeat task are disabled; WIN_STATUS / WIN_RUNS / FORCE=win are ignored). The M5 is the user's working
# MacBook, so it is the last resort.
#   1. M1 usable and free                          -> m1
#   2. M1 usable and not crowded (no run waiting behind the running one) -> queue on m1
#   3. GitHub available                            -> github
#   4. M5 usable and free                          -> m5
#   5. otherwise the usable machine with the fewest runs (ties: m1, m5) -> queue there
#   6. nothing usable                              -> github while it is available, else queue on m1: the run waits
#      there (neither red nor green) and watchdog.sh cancels and re-dispatches it every ~20 min, so the order
#      above is tried again until a machine takes it (user decision 2026-11-27: repeat the loop, never give up)
# A machine is unusable when its heartbeat is missing / older than 10 min, its runner isn't running, or it is
# idle for us but busy with other work (CPU idle < 15%; not when it publishes its queue, which counts that load).
#
# ETA mode (2026-12-07; by measured start since 2026-12-12): when every usable machine also publishes its queue
# numbers (M1_QUEUE / M5_QUEUE), they decide instead of the fixed order:
#   start  = the machine's own answer to "when would this gate start here": its recorded cores and memory
#            against what runs and waits there and the cores busy outside the queue (sched.py whatif),
#            + one job time per run GitHub already sent there that has not reached its queue (runs - tickets)
#   finish = start + job (+ M5_PENALTY on the M5)
#   job    = the machine's own estimate for this repo's gate when it rests on 3+ runs, else JOB_EST * speed
#   a. the M1 when it starts the run within M1_FIRST s (120): CI's own machine, even when the M5 (the user's
#      working Mac, ~1.8x faster on heavy gates) would finish sooner. M1_FIRST=-1: always rule b.
#   b. otherwise the machine that finishes first: a run no longer waits behind the M1's queue while the M5 has
#      idle cores (until 2026-12-12 the M5 counted as 900 s later; M5_PENALTY, now 0, brings that back)
#   c. GitHub-hosted only when that finish is later than GH_AFTER s (1500) and GitHub is available.
# JOB_EST (600 s on the M5), SPEED_M1 (1.8 = the M1 takes 1.8x as long), SPEED_M5 (1.0).
set -u
case "${FORCE:-auto}" in m1 | github | m5) echo "$FORCE"; echo "forced: $FORCE" >&2; exit 0 ;; esac

now=${NOW:-$(date +%s)}
GH_DOWN_TTL=${GH_DOWN_TTL:-86400} # retry GitHub-hosted a day after it last refused (watchdog sets it again)
# A billing refusal (minutes used up / spending limit) lasts: retry only after 3 days (user request 2026-12-07:
# runs routed to GitHub on a stale 24 h mark failed to start). watchdog.sh refreshes the mark on every refusal.
GH_DOWN_TTL_BILLING=${GH_DOWN_TTL_BILLING:-259200}

eta_fields() { # queue variable -> "start free_mb tickets est runs" when fresh (est/runs 0 when not published)
  local ts d f t e n
  read -r ts d f t e n _ <<<"$1"
  [[ "${ts:-}" =~ ^[0-9]+$ && "${d:-}" =~ ^[0-9]+$ && "${t:-}" =~ ^[0-9]+$ ]] && [ $((now - ts)) -le 600 ] &&
    echo "$d ${f:-0} $t ${e:-0} ${n:-0}"
}
usable() { # $1 = name, $2 = heartbeat[, $3 = its queue variable]; returns 0 when usable, logs the reason either way
  local name=$1 ts load ncpu up busy idle age
  read -r ts load ncpu up busy idle _ <<<"$2"
  if ! [[ "${ts:-}" =~ ^[0-9]+$ && "${ncpu:-}" =~ ^[0-9]+$ ]]; then
    echo "$name: no heartbeat ('$2')" >&2; return 1
  fi
  age=$((now - ts))
  if [ "$age" -gt 600 ]; then echo "$name: heartbeat is ${age}s old" >&2; return 1; fi
  if [ "${up:-0}" != 1 ]; then echo "$name: runner not running" >&2; return 1; fi
  # A CI run of our own keeps the CPU busy too; only an idle runner on a loaded machine means other work.
  # A machine that publishes its queue answers "when would it start here" counting the cores busy outside the
  # queue itself: its CPU idle says nothing more. On 2026-12-18 the M5 said "start in 9 s" and was skipped as
  # "overloaded" (idle 0 %, its own queue jobs), and 14 runs queued on the M1, which said 738 s.
  if [ -n "${3:-}" ] && [ -n "$(eta_fields "$3")" ]; then
    echo "$name: usable: age=${age}s cpu idle=${idle:-?}% cores=$ncpu busy=$busy (its queue plans around the load)" >&2; return 0
  fi
  if [ "${busy:-0}" != 1 ] && [[ "${idle:-}" =~ ^[0-9]+$ ]] && [ "$idle" -lt 15 ]; then
    echo "$name: overloaded: cpu idle=${idle}% load5=$load cores=$ncpu" >&2; return 1
  fi
  echo "$name: usable: age=${age}s cpu idle=${idle:-?}% cores=$ncpu busy=$busy" >&2
}

runs() { # $1 = API count (may be empty), $2 = heartbeat -> number of runs on the machine
  if [[ "${1:-}" =~ ^[0-9]+$ ]]; then echo "$1"; return; fi
  local ts load ncpu up busy idle
  read -r ts load ncpu up busy idle _ <<<"$2"
  echo "${busy:-0}"
}

state() { # $1 = name, $2 = heartbeat, $3 = API count, $4 = queue variable -> prints the run count, or -1 when unusable
  if usable "$1" "$2" "${4:-}"; then runs "$3" "$2"; else echo -1; fi
}
n_m1=$(state M1 "${STATUS:-}" "${M1_RUNS:-}" "${M1_QUEUE:-}")
n_m5=$(state M5 "${M5_STATUS:-}" "${M5_RUNS:-}" "${M5_QUEUE:-}")
echo "runs: m1=$n_m1 m5=$n_m5 (-1 = unusable)" >&2

gh_ok=1
read -r gh_ts gh_why <<<"${GH_HOSTED:-}"
ttl=$GH_DOWN_TTL; [ "${gh_why:-}" = billing ] && ttl=$GH_DOWN_TTL_BILLING
if [[ "${gh_ts:-}" =~ ^[0-9]+$ ]] && [ $((now - gh_ts)) -lt "$ttl" ]; then
  gh_ok=0; echo "GitHub-hosted: unavailable since $(( (now - gh_ts) / 60 )) min (${gh_why:-?})" >&2
fi

pick() { echo "$1"; exit 0; }
shortest() { # args: "name count" pairs -> echoes the usable one with the fewest runs (first wins ties), or nothing
  local best= best_n= k n kn
  for kn in "$@"; do
    read -r k n <<<"$kn"
    if [ "$n" -ge 0 ] && { [ -z "$best" ] || [ "$n" -lt "$best_n" ]; }; then best=$k; best_n=$n; fi
  done
  echo "$best"
}
finish() { # name runs queue-var speed penalty -> "<predicted finish s> <predicted start s>"
  local start free tickets est n extra job
  read -r start free tickets est n <<<"$(eta_fields "$3")"
  extra=$(( $2 > tickets ? $2 - tickets : 0 ))
  if [[ "${n:-0}" =~ ^[0-9]+$ ]] && [ "${n:-0}" -ge 3 ] && [[ "${est:-0}" =~ ^[0-9]+$ ]] && [ "$est" -gt 0 ]; then job=$est
  else job=$(awk -v e="${JOB_EST:-600}" -v s="$4" 'BEGIN { printf "%d", e * s }'); fi
  echo "$(( start + (extra + 1) * job + $5 )) $(( start + extra * job ))"
}
eta_ok=1 cands=
for kv in "m1 $n_m1 ${M1_QUEUE:-x} ${SPEED_M1:-1.8} 0" "m5 $n_m5 ${M5_QUEUE:-x} ${SPEED_M5:-1.0} ${M5_PENALTY:-0}"; do
  read -r k n rest <<<"$kv"
  [ "$n" -ge 0 ] || continue
  hb=$(echo "$rest" | awk '{ NF -= 2; print }') spd=$(echo "$rest" | awk '{ print $(NF - 1) }') pen=$(echo "$rest" | awk '{ print $NF }')
  [ -n "$(eta_fields "$hb")" ] || { eta_ok=0; break; }
  cands="$cands$k $(finish "$k" "$n" "$hb" "$spd" "$pen")"$'\n'
done
if [ "$eta_ok" = 1 ] && [ -n "$cands" ]; then
  echo "eta mode (machine, finish s, start s): $(echo "$cands" | tr '\n' ' ')" >&2
  m1_start=$(echo "$cands" | awk '$1 == "m1" { print $3 }')
  if [ -n "$m1_start" ] && [ "$m1_start" -le "${M1_FIRST:-120}" ]; then
    echo "the M1 starts it within ${M1_FIRST:-120}s" >&2; pick m1
  fi
  read -r best best_t _ <<<"$(echo "$cands" | awk 'NF == 3' | sort -k2,2n -s | head -1)"
  if [ "$gh_ok" = 1 ] && [ "$best_t" -gt "${GH_AFTER:-1500}" ]; then
    echo "best machine finishes in ${best_t}s > ${GH_AFTER:-1500}s: GitHub-hosted" >&2; pick github
  fi
  pick "$best"
fi
echo "fixed order (no fresh M1_QUEUE / M5_QUEUE)" >&2
[ "$n_m1" = 0 ] && pick m1
[ "$n_m1" -ge 0 ] && [ "$n_m1" -lt 2 ] && pick m1 # one running, none waiting: queue behind it
[ "$gh_ok" = 1 ] && pick github
[ "$n_m5" = 0 ] && pick m5
best=$(shortest "m1 $n_m1" "m5 $n_m5")
[ -n "$best" ] && pick "$best"
echo "nothing usable" >&2
[ "$gh_ok" = 1 ] && pick github
echo "GitHub-hosted refused too: wait on the M1; watchdog re-routes until a machine takes it" >&2
pick m1
