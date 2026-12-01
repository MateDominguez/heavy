#!/usr/bin/env bash
# Tests for heavy with dummy workloads (sleep, a small allocator). Never runs Gradle.
# usage: test-heavy.sh [path-to-heavy]
H=${1:-$HOME/.local/bin/heavy}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HEAVY_STATE_DIR=$T/state HEAVY_OLD_LOCK=$T/old.lock HEAVY_HISTORY=$T/history.tsv HEAVY_MEM_GB=0.1 HEAVY_RESERVE_GB=0 HEAVY_MAX_PSI=1000
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
stamp() { echo "$1 $(date +%s.%N)" >> "$T/log"; }
export -f stamp; export T

# 1. two slots: three 3 s jobs take ~6 s, not ~3 s and not ~9 s
start=$(date +%s)
for i in 1 2 3; do HEAVY_MAX_SLOTS=2 "$H" bash -c "stamp s$i; sleep 3; stamp e$i" 2>/dev/null & done; wait
el=$(( $(date +%s) - start ))
check "3 jobs on 2 slots take two rounds (${el}s)" "(( el >= 5 && el <= 8 ))"
ov=$(sort -k2 -n "$T/log" | awk '$1~/^s/{r++; if(r>m)m=r} $1~/^e/{r--} END{print m}')
check "2 jobs overlapped, never 3 (max concurrent=$ov)" "(( ov == 2 ))"

# 2. alone, a job starts even if its estimate exceeds free memory; beside another job it waits and says why
HEAVY_MEM_GB=100000 timeout 4 "$H" true; rc=$?
check "a job alone starts regardless of its estimate (rc=$rc)" "(( rc == 0 ))"
"$H" sleep 6 & sleep 1
HEAVY_MEM_GB=100000 timeout 4 "$H" true 2> "$T/err"; rc=$?
check "oversized estimate beside a running job waits (timeout rc=$rc)" "(( rc == 124 ))"
check "wait message names memory" "grep -q 'not enough free memory' '$T/err'"
wait

# 3. nested call runs directly, without a slot (one slot only, would deadlock otherwise)
HEAVY_MAX_SLOTS=1 timeout 10 "$H" "$H" true; rc=$?
check "nested heavy runs without a slot (rc=$rc)" "(( rc == 0 ))"

# 4. old-version lock held: wait
( exec 9>"$HEAVY_OLD_LOCK"; flock 9; sleep 5 ) & sleep 0.5
timeout 3 "$H" true 2> "$T/err"; rc=$?
check "waits while a pre-slice job holds the old lock" "(( rc == 124 )) && grep -q 'previous heavy' '$T/err'"
wait

# 4b. the governor a high-priority job starts (it outlives the job by ~10 s) does not hold normal jobs back
HEAVY_STATE_DIR=$T/state-gov HEAVY_PRIORITY=high "$H" true 2>/dev/null
HEAVY_STATE_DIR=$T/state-gov timeout 4 "$H" true 2> "$T/err"; rc=$?
check "a normal job starts while a high job's governor lives (rc=$rc)" "(( rc == 0 ))"

# 5. exclusive waits for running jobs and blocks new ones
: > "$T/log"
HEAVY_MAX_SLOTS=2 "$H" bash -c 'stamp a_s; sleep 3; stamp a_e' & sleep 1
HEAVY_EXCLUSIVE=1 HEAVY_MAX_SLOTS=2 "$H" bash -c 'stamp x_s; sleep 2; stamp x_e' 2>/dev/null & sleep 1
HEAVY_MAX_SLOTS=2 "$H" bash -c 'stamp b_s; stamp b_e' 2>/dev/null &
wait
t() { awk -v k="$1" '$1==k{print $2}' "$T/log"; }
check "exclusive starts after the running job ends" "awk 'BEGIN{exit !($(t x_s) >= $(t a_e))}'"
check "a later normal job waits for the exclusive one" "awk 'BEGIN{exit !($(t b_s) >= $(t x_e))}'"

# 6. high priority jumps the queue
: > "$T/log"
HEAVY_MAX_SLOTS=1 "$H" bash -c 'sleep 3' & sleep 1
HEAVY_MAX_SLOTS=1 "$H" bash -c 'stamp normal' 2>/dev/null & sleep 1
HEAVY_PRIORITY=high HEAVY_MAX_SLOTS=1 "$H" bash -c 'stamp high' 2>/dev/null &
wait
check "high-priority job starts before the earlier normal one" "awk 'BEGIN{exit !($(t high) < $(t normal))}'"

# 7. over MemoryHigh the job is slowed down and swapped, not killed (test slice: High 100M, no Max)
HEAVY_SLICE=heavy-test.slice "$H" python3 -c 'b=bytearray(300*1024*1024); b[::4096]=b"x"*len(b[::4096]); print("done")' > "$T/out" 2> "$T/err"; rc=$?
check "allocator 3x over MemoryHigh finishes (rc=$rc)" "(( rc == 0 )) && grep -q done '$T/out'"

# Governor helpers: a job that appends a tick every 0.2 s; paused = its ticks stop.
# Governor tests use their own slice: the production governor service watches heavy.slice and would thaw them.
export HEAVY_SLICE=heavygtest.slice
CG=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/$HEAVY_SLICE
ticker() { "$H" bash -c "for i in \$(seq 1 $2); do echo t >> '$T/$1'; sleep 0.2; done" 2>>"$T/$1.err" & }
ticks() { wc -l < "$T/$1" 2>/dev/null || echo 0; }
unit_of() { awk '{print $4}' "$HEAVY_STATE_DIR"/jobs/* 2>/dev/null | while read -r u; do
  [[ -e $CG/$u ]] && grep -q "$1" /proc/$(head -1 "$CG/$u/cgroup.procs")/cmdline 2>/dev/null && echo "$u"; done; }

# Every governor watches the whole slice, so a governor left from an earlier test (started by a job, it lives until
# the slice is idle) would act on the next test with its own thresholds. Stop the test-slice governors between tests.
stop_test_governors() {
  local p
  for p in $(pgrep -f -- '--governor'); do
    tr '\0' '\n' < /proc/$p/environ 2>/dev/null | grep -qx "HEAVY_SLICE=$HEAVY_SLICE" && kill "$p" 2>/dev/null
  done
  sleep 0.5
}

# 8. low memory with 2 jobs: the newer one is paused, the older keeps running, then the newer resumes
# Fresh state dir: the governor reads its thresholds at start, and the one from earlier tests may still run.
export HEAVY_STATE_DIR=$T/state-gov1
export HEAVY_FREEZE_BELOW_GB=100000 HEAVY_CRITICAL_GB=0 HEAVY_THAW_ABOVE_GB=100000 HEAVY_SETTLE_S=1 HEAVY_MAX_SLOTS=2
ticker old 40; sleep 1; ticker new 40; sleep 5
n1=$(ticks new); o1=$(ticks old); sleep 2; n2=$(ticks new); o2=$(ticks old)
check "newer job paused (ticks $n1 -> $n2)" "(( n2 == n1 ))"
check "older job keeps running (ticks $o1 -> $o2)" "(( o2 > o1 ))"
wait
check "paused job resumed and finished after the older one ended ($(ticks new) ticks)" "(( $(ticks new) == 40 ))"
check "the job printed that it was paused and resumed" "grep -q paused '$T/new.err' && grep -q resumed '$T/new.err'"

stop_test_governors
# 9. the only running job is not paused below the critical threshold: pausing it frees nothing (a frozen job keeps
# its memory) and stalls the queue behind it. It is paused only below HEAVY_EMERGENCY_GB, just above earlyoom.
export HEAVY_STATE_DIR=$T/state-gov2
mkdir -p "$HEAVY_STATE_DIR"
HEAVY_CRITICAL_GB=100000 HEAVY_FREEZE_BELOW_GB=100000 HEAVY_EMERGENCY_GB=0 "$H" --governor & gov=$!
sleep 1; HEAVY_CRITICAL_GB=0 ticker lone 40; sleep 5
l1=$(ticks lone); sleep 2; l2=$(ticks lone)
check "single job keeps running below the critical threshold (ticks $l1 -> $l2)" "(( l2 > l1 ))"
wait
kill "$gov" 2>/dev/null; wait "$gov" 2>/dev/null

stop_test_governors
# 9b. at emergency memory a single job is paused instead of killed
export HEAVY_STATE_DIR=$T/state-gov3
mkdir -p "$HEAVY_STATE_DIR"
HEAVY_EMERGENCY_GB=100000 "$H" --governor & gov=$!
sleep 1; HEAVY_CRITICAL_GB=0 ticker solo 100; sleep 5
s1=$(ticks solo); sleep 2; s2=$(ticks solo)
check "single job paused at emergency memory (ticks $s1 -> $s2)" "(( s2 == s1 && s1 < 100 ))"
u=$(awk '{print $4}' "$HEAVY_STATE_DIR"/jobs/* | head -1)
check "its cgroup is frozen, not killed" "[[ \$(cat $CG/$u/cgroup.freeze) == 1 ]]"
systemctl --user kill --signal=SIGKILL "$u"; wait
kill "$gov" 2>/dev/null; wait "$gov" 2>/dev/null

stop_test_governors
# Tests 11-13 must not inherit test 8's thresholds (critical 0 GB and a 1 s settle make pause/resume flip every second).
unset HEAVY_FREEZE_BELOW_GB HEAVY_CRITICAL_GB HEAVY_EMERGENCY_GB HEAVY_THAW_ABOVE_GB HEAVY_SETTLE_S HEAVY_MAX_SLOTS
# 11. a frozen job's memory is reclaimed (sent to swap), so pausing frees RAM for other programs
export HEAVY_STATE_DIR=$T/state-gov4
mkdir -p "$HEAVY_STATE_DIR"
HEAVY_EMERGENCY_GB=100000 "$H" --governor & gov=$!
sleep 1
HEAVY_CRITICAL_GB=0 "$H" python3 -c 'import os,time; b=bytearray(os.urandom(150<<20)); time.sleep(60)' 2>/dev/null & sleep 8
u=$(awk '{print $4}' "$HEAVY_STATE_DIR"/jobs/* | head -1)
# Resident anon memory, not memory.current: with zswap, swapped pages stay in a compressed pool in RAM that is
# charged to the cgroup, and random data does not compress. The check is that reclaim moved the pages to swap.
anon=$(( $(awk '$1=="anon"{print $2}' $CG/$u/memory.stat 2>/dev/null || echo 999999999) >> 20 ))
swp=$(( $(cat $CG/$u/memory.swap.current 2>/dev/null || echo 0) >> 20 ))
check "frozen 150 MB job: reclaim moves its pages to swap (anon ${anon} MB, swap ${swp} MB)" "[[ \$(cat $CG/$u/cgroup.freeze) == 1 ]] && (( anon < 40 && swp >= 100 ))"
systemctl --user kill --signal=SIGKILL "$u"; wait $!
kill "$gov" 2>/dev/null; wait "$gov" 2>/dev/null

stop_test_governors
# 12. the governor governs any cgroup in the slice, also one started without heavy (systemd-run --slice=...)
export HEAVY_STATE_DIR=$T/state-gov5
mkdir -p "$HEAVY_STATE_DIR"
HEAVY_EMERGENCY_GB=100000 "$H" --governor & gov=$!
systemd-run --user --scope --quiet --collect --slice=$HEAVY_SLICE --unit=bare-$$.scope bash -c "for i in \$(seq 1 60); do echo t >> '$T/bare'; sleep 0.2; done" & bare=$!
sleep 5; b1=$(ticks bare); sleep 2; b2=$(ticks bare)
check "a scope started without heavy is paused too (ticks $b1 -> $b2)" "(( b2 == b1 && b1 < 60 ))"
systemctl --user kill --signal=SIGKILL bare-$$.scope; wait $bare 2>/dev/null
kill "$gov" 2>/dev/null; wait "$gov" 2>/dev/null

stop_test_governors
# 13. a persistent governor (the systemd service) stays up while the slice is empty
export HEAVY_STATE_DIR=$T/state-gov6
mkdir -p "$HEAVY_STATE_DIR"
HEAVY_GOVERNOR_PERSIST=1 "$H" --governor & gov=$!
sleep 13
check "persistent governor is still running after 13 s idle" "kill -0 $gov 2>/dev/null"
kill "$gov" 2>/dev/null; wait "$gov" 2>/dev/null
stop_test_governors
unset HEAVY_FREEZE_BELOW_GB HEAVY_CRITICAL_GB HEAVY_EMERGENCY_GB HEAVY_THAW_ABOVE_GB HEAVY_SETTLE_S HEAVY_MAX_SLOTS
export HEAVY_STATE_DIR=$T/state

# 10. exit code passes through
"$H" bash -c 'exit 7'; rc=$?
check "exit code passes through (rc=$rc)" "(( rc == 7 ))"

# 14. the peak memory of each run is recorded per command key
export HEAVY_HISTORY=$T/history.tsv
HEAVY_KEY=alloc80 "$H" python3 -c 'import os,time; b=bytearray(os.urandom(80<<20)); time.sleep(3)'
pk=$(awk -F'\t' '$2=="alloc80"{print int($4/1048576)}' "$HEAVY_HISTORY" | tail -1)
check "history records the run's peak (${pk:-none} MB)" "(( ${pk:-0} >= 80 && ${pk:-0} < 200 ))"

# 14b. the recorded peak counts swapped memory too: a job paused and swapped out, or held at MemoryHigh, still needs it
# all to finish. heavy-test.slice (a child of heavy.slice: dashes nest slices) has MemoryHigh 100M, so most of a
# 250 MB allocation lives in swap.
HEAVY_SLICE=heavy-test.slice HEAVY_KEY=swapped "$H" python3 -c 'import os,time; b=bytearray(os.urandom(250<<20)); time.sleep(3)'
pk=$(awk -F'\t' '$2=="swapped"{print int($4/1048576)}' "$HEAVY_HISTORY" | tail -1)
check "peak of a job held at MemoryHigh includes its swap (${pk:-none} MB)" "(( ${pk:-0} >= 240 ))"

# 15. the estimate uses the input size: the smallest recorded input at least as big, else linear extrapolation
printf '%s\t%s\t%s\t%s\t%s\n' 1 ghidra 1000 100000000 0 1 ghidra 4000 400000000 0 1 ghidra 0 900000000 0 > "$HEAVY_HISTORY"
head -c 1500 /dev/zero > "$T/in1500"; head -c 8000 /dev/zero > "$T/in8000"
e1=$(HEAVY_KEY=ghidra HEAVY_INPUT=$T/in1500 "$H" --estimate)
e2=$(HEAVY_KEY=ghidra HEAVY_INPUT=$T/in8000 "$H" --estimate)
e3=$(HEAVY_KEY=ghidra "$H" --estimate)
e4=$(HEAVY_KEY=never-seen "$H" --estimate)
check "input 1500 B uses the 4000 B run (est=$e1)" "(( e1 == 400000000 ))"
check "input 8000 B extrapolates from the largest run (est=$e2)" "(( e2 == 800000000 ))"
check "no input uses the max peak of the key (est=$e3)" "(( e3 == 900000000 ))"
check "an unknown key has no estimate (est='$e4')" "[[ -z '$e4' ]]"

# 16. a job whose estimate exceeds RAM + swap minus the desktop's protection never fits: it fails at once
printf '%s\t%s\t%s\t%s\t%s\n' 1 huge 0 999999999999999 0 > "$HEAVY_HISTORY"
HEAVY_KEY=huge timeout 5 "$H" true 2> "$T/err"; rc=$?
check "never-fitting job exits 125 at once (rc=$rc)" "(( rc == 125 )) && grep -q 'never fits' '$T/err'"
HEAVY_FORCE=1 HEAVY_KEY=huge timeout 5 "$H" true; rc=$?
check "HEAVY_FORCE=1 runs it anyway (rc=$rc)" "(( rc == 0 ))"

exit $fail
