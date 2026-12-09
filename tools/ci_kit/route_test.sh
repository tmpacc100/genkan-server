#!/bin/bash
# Table test for route.sh Usage: tools/ci_kit/route_test.sh
set -u
cd "$(dirname "$0")" || exit 2
NOW=1000000
up="$((NOW - 60)) 1.0 8 1 0 80"     # fresh heartbeat, runner up, idle for us
busy="$((NOW - 60)) 6.0 8 1 1 5"    # running one of our jobs
stale="$((NOW - 900)) 1.0 8 1 0 80" # heartbeat 15 min old
loaded="$((NOW - 60)) 7.0 8 1 0 5"  # runner idle, CPU taken by other work
ghdown="$((NOW - 600)) spending-limit"
ghold="$((NOW - 90000)) spending-limit"
# queue variables (M1_QUEUE / M5_QUEUE): time, drain s, free MB, tickets
busy40="$((NOW - 60)) 6.0 8 1 1 40"
m5busy="$((NOW - 60)) 6.0 10 1 1 30"
q0="$((NOW - 60)) 0 9000 0"
q30m="$((NOW - 60)) 1800 2000 2"
q5m="$((NOW - 60)) 300 6000 1"
q20m="$((NOW - 60)) 1200 3000 1"
qold="$((NOW - 900)) 0 9000 0"
fails=0
t() { # expected, then env assignments
  local want=$1; shift
  local got
  got=$(env -i PATH="$PATH" NOW=$NOW "$@" bash route.sh 2>/dev/null)
  if [ "$got" != "$want" ]; then echo "route_test: want $want got $got for: $*"; fails=$((fails + 1)); fi
}
t m1     STATUS="$up" M5_STATUS="$up" M1_RUNS=0 M5_RUNS=0
t m1     STATUS="$up" M5_STATUS="$up" M1_RUNS=1 M5_RUNS=0                     # queue on M1 rather than use the M5
t github STATUS="$up" M5_STATUS="$up" M1_RUNS=2 M5_RUNS=0                     # M1 crowded: GitHub before the M5
t m5     STATUS="$up" M5_STATUS="$up" M1_RUNS=2 M5_RUNS=0 GH_HOSTED="$ghdown" # M5 last
t github STATUS="$up" M1_RUNS=2 GH_HOSTED="$ghold"                            # GitHub retried after a day
t m5     STATUS="$up" M5_STATUS="$up" M1_RUNS=3 M5_RUNS=1 GH_HOSTED="$ghdown" # shortest queue
t m1     STATUS="$up" M5_STATUS="$up" M1_RUNS=2 M5_RUNS=2 GH_HOSTED="$ghdown" # tie: m1 first
t github STATUS="$stale" M5_STATUS="$up" M5_RUNS=0                            # M1 down: GitHub, not the M5
t github STATUS="$loaded" M5_STATUS="$up" M5_RUNS=0
t m5     STATUS="" M5_STATUS="$up" M5_RUNS=0 GH_HOSTED="$ghdown"
t m5     STATUS="" M5_STATUS="$up" M5_RUNS=2 GH_HOSTED="$ghdown"               # only the M5: queue there
t m1     STATUS="" M5_STATUS="" GH_HOSTED="$ghdown"                           # nothing up: wait on M1, watchdog loops
t m1     STATUS="$stale" M5_STATUS="$loaded" GH_HOSTED="$ghdown"               # the 2026-11-27 case
t github STATUS="" M5_STATUS=""                                               # nothing up, GitHub not refused
t m1     STATUS="$up"                                                         # API count unknown: heartbeat idle
t m1     STATUS="$busy"                                                       # API count unknown: heartbeat busy
t github STATUS="" WIN_STATUS="$up" WIN_RUNS=0                                # Windows is never used
t m1     STATUS="$up" WIN_STATUS="$up" M1_RUNS=1 WIN_RUNS=0
t github FORCE=win STATUS="" WIN_STATUS="$up" WIN_RUNS=0                      # FORCE=win falls back to auto
t github FORCE=github STATUS="$up" M1_RUNS=0
t m5     FORCE=m5
# billing refusal: GitHub stays off for 3 days, other reasons for 1 day
ghbill2d="$((NOW - 172800)) billing"
ghother2d="$((NOW - 172800)) spending-limit"
t m5     STATUS="$up" M5_STATUS="$up" M1_RUNS=2 M5_RUNS=0 GH_HOSTED="$ghbill2d"
t github STATUS="$up" M5_STATUS="$up" M1_RUNS=2 M5_RUNS=0 GH_HOSTED="$ghother2d"
# per-machine estimates (5th/6th field): a fast learned gate on the M1 beats an idle M5
q5m_fast="$((NOW - 60)) 300 6000 1 120 5"
q5m_slow="$((NOW - 60)) 300 6000 1 2400 5"
t m1     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$q5m_fast" M5_QUEUE="$q0" M1_RUNS=1 M5_RUNS=0 GH_HOSTED="$ghdown"
t m5     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$q5m_slow" M5_QUEUE="$q0" M1_RUNS=1 M5_RUNS=0 GH_HOSTED="$ghdown"
# ETA mode
t m1     STATUS="$up" M5_STATUS="$up" M1_QUEUE="$q0" M5_QUEUE="$q0" M1_RUNS=0 M5_RUNS=0          # both idle: M1
t m5     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$q30m" M5_QUEUE="$q0" M1_RUNS=2 M5_RUNS=0 GH_HOSTED="$ghdown"
t m1     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$q5m" M5_QUEUE="$q0" M1_RUNS=1 M5_RUNS=0     # 5 min: M1
t github STATUS="$busy40" M5_STATUS="$m5busy" M1_QUEUE="$q30m" M5_QUEUE="$q20m" M1_RUNS=2 M5_RUNS=1 # late: GH
t m5     STATUS="$busy40" M5_STATUS="$m5busy" M1_QUEUE="$q30m" M5_QUEUE="$q20m" M1_RUNS=2 M5_RUNS=1 GH_HOSTED="$ghdown"
t m1     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$q5m" M5_QUEUE="$q0" M1_RUNS=1 M5_RUNS=0 JOB_EST=60
t m5     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$q5m" M5_QUEUE="$q0" M1_RUNS=4 M5_RUNS=0 GH_HOSTED="$ghdown"
t m1     STATUS="$up" M5_STATUS="$up" M1_QUEUE="$q0" M1_RUNS=1 M5_RUNS=0                           # M5 unknown: fixed
t m1     STATUS="$up" M5_STATUS="$up" M1_QUEUE="$q0" M5_QUEUE="$qold" M1_RUNS=1 M5_RUNS=0          # stale: fixed
t m1     STATUS="$busy40" M5_STATUS="$loaded" M1_QUEUE="$q30m" M5_QUEUE="$q0" M1_RUNS=2 M5_RUNS=0 GH_HOSTED="$ghdown"
[ "$fails" = 0 ] && echo "route_test: ok" && exit 0
exit 1
