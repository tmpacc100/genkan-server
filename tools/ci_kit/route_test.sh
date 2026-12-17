#!/bin/bash
# Table test for route.sh, and route_event.sh. Usage: tools/ci_kit/route_test.sh
set -u
cd "$(dirname "$0")" || exit 2
NOW=1000000
up="$((NOW - 60)) 1.0 8 1 0 80"     # fresh heartbeat, runner up, idle for us
busy="$((NOW - 60)) 6.0 8 1 1 5"    # running one of our jobs
stale="$((NOW - 900)) 1.0 8 1 0 80" # heartbeat 15 min old
loaded="$((NOW - 60)) 7.0 8 1 0 5"  # runner idle, CPU taken by other work
ghdown="$((NOW - 600)) spending-limit"
ghold="$((NOW - 90000)) spending-limit"
# queue variables (M1_QUEUE / M5_QUEUE): time, start s, free MB, tickets[, the gate's time there, runs it rests on]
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
t m5     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$q5m" M5_QUEUE="$q0" M1_RUNS=1 M5_RUNS=0     # M1 in 5 min, M5 idle: M5
t m5     STATUS="$busy40" M5_STATUS="$loaded" M1_QUEUE="$q20m" M5_QUEUE="$q0" M1_RUNS=1 M5_RUNS=0 GH_HOSTED="$ghdown" # 2026-12-18: CPU taken by its queue jobs, queue says now: M5
t m1     STATUS="$busy40" M5_STATUS="$loaded" M1_QUEUE="$q20m" M5_QUEUE="$qold" M1_RUNS=1 M5_RUNS=0 GH_HOSTED="$ghdown" # stale queue: the CPU rule still applies
t m1     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$q5m" M5_QUEUE="$q0" M1_RUNS=1 M5_RUNS=0 M5_PENALTY=900 # the old weight
t github STATUS="$busy40" M5_STATUS="$m5busy" M1_QUEUE="$q30m" M5_QUEUE="$q20m" M1_RUNS=2 M5_RUNS=1 # late: GH
t m5     STATUS="$busy40" M5_STATUS="$m5busy" M1_QUEUE="$q30m" M5_QUEUE="$q20m" M1_RUNS=2 M5_RUNS=1 GH_HOSTED="$ghdown"
t m5     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$q5m" M5_QUEUE="$q0" M1_RUNS=1 M5_RUNS=0 JOB_EST=60
t m5     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$q5m" M5_QUEUE="$q0" M1_RUNS=4 M5_RUNS=0 GH_HOSTED="$ghdown"
t m1     STATUS="$up" M5_STATUS="$up" M1_QUEUE="$q0" M1_RUNS=1 M5_RUNS=0                           # M5 unknown: fixed
t m1     STATUS="$up" M5_STATUS="$up" M1_QUEUE="$q0" M5_QUEUE="$qold" M1_RUNS=1 M5_RUNS=0          # stale: fixed
t m5     STATUS="$busy40" M5_STATUS="$loaded" M1_QUEUE="$q30m" M5_QUEUE="$q0" M1_RUNS=2 M5_RUNS=0 GH_HOSTED="$ghdown" # its queue counts the load (was m1 before 2026-12-18)
# measured start (2026-12-12): the M1 keeps a run it can start within 2 min, even though the M5 would finish sooner;
# past that the earliest finish wins; a run GitHub already sent to the M1 counts as one job time
m1_100="$((NOW - 60)) 100 6000 1 700 5"; m1_130="$((NOW - 60)) 130 6000 1 700 5"; m5_fast="$((NOW - 60)) 0 9000 0 400 5"
m5_500="$((NOW - 60)) 500 9000 2 400 5"
t m1     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$m1_100" M5_QUEUE="$m5_fast" M1_RUNS=1 M5_RUNS=0
t m5     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$m1_130" M5_QUEUE="$m5_fast" M1_RUNS=1 M5_RUNS=0
t m5     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$m1_100" M5_QUEUE="$m5_fast" M1_RUNS=1 M5_RUNS=0 M1_FIRST=-1
t m5     STATUS="$busy40" M5_STATUS="$up" M1_QUEUE="$m1_100" M5_QUEUE="$m5_fast" M1_RUNS=2 M5_RUNS=0   # one more on its way to the M1
t m1     STATUS="$busy40" M5_STATUS="$m5busy" M1_QUEUE="$m1_130" M5_QUEUE="$m5_500" M1_RUNS=1 M5_RUNS=2 # done in 830 s vs 900 s

# route_event.sh: the decision as a line in the machine's queue log; silent and exit 0 whatever happens, under
# the shell a route step runs in
tmp=$(mktemp -d)
mkdir -p "$tmp/home/ci-kit/bin" "$tmp/none"
printf 'm1 100 700 m5 0 400\nm1 starts it within 120 s\n' >"$tmp/route.log"
ev() { env -i PATH="$PATH" HOME="$1" REPO=o/r SELF_RUN=42 SHA=abc bash -e -o pipefail -c 'bash route_event.sh "$@"' _ "${@:2}"; }
out=$(ev "$tmp/none" m1 "$tmp/route.log" 2>&1) || { echo "FAIL route_event without a queue: exit $?"; fails=$((fails + 1)); }
[ -z "$out" ] || { echo "FAIL route_event without a queue printed: $out"; fails=$((fails + 1)); }
printf '#!/bin/bash\nprintf "%%s\\n" "$@" >"$HOME/args"\nexit 3\n' >"$tmp/home/ci-kit/bin/sched.py"
chmod +x "$tmp/home/ci-kit/bin/sched.py"
out=$(ev "$tmp/home" m1 "$tmp/route.log" "counts=M1_RUNS=1 M5_RUNS=0" 2>&1) || { echo "FAIL route_event: exit $?"; fails=$((fails + 1)); }
[ -z "$out" ] || { echo "FAIL route_event printed: $out"; fails=$((fails + 1)); }
want='event|route|repo=o/r|run=42|sha=abc|went=m1|why=m1 100 700 m5 0 400;m1 starts it within 120 s;|counts=M1_RUNS=1 M5_RUNS=0|'
got=$(tr '\n' '|' <"$tmp/home/args" 2>/dev/null)
[ "$got" = "$want" ] || { echo "FAIL route_event args: $got"; fails=$((fails + 1)); }
ev "$tmp/home" skip "" "already=https://x/1" >/dev/null 2>&1 || { echo "FAIL route_event skip: exit $?"; fails=$((fails + 1)); }
grep -qx 'why=' "$tmp/home/args" && grep -qx 'went=skip' "$tmp/home/args" || { echo "FAIL route_event skip args"; fails=$((fails + 1)); }
rm -rf "$tmp"
[ "$fails" = 0 ] && echo "route_test: ok" && exit 0
exit 1
