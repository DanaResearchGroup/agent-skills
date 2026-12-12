#!/usr/bin/env bash
# I-1009: the watcher never gives up a /compact.
#
# A message that started a new turn between the /handoff turn and /compact used
# to abort the cycle: a 900 s cooldown and one more consecutive abort, with the
# handoff written and the compaction lost. The cycle now turns compact-only and
# retries at the next idle Stop or sweep until /compact lands (G1, G2). The
# reload line follows the compaction with no idle wait or other send between
# them (G3). A seat far past its line gets one notice per episode (G4).
# Scope addition: a compact-only cycle sends /compact at the first idle reading
# (test e), and a /goal-style continuation after the handoff turn keeps the
# compaction too.

. "$(dirname "$0")/lib.sh"

SID=10091009-1009-1009-1009-100910091009

LOGF() { cat "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null; }
sent() { cat "$SB/sent.log" 2>/dev/null; }
count_line() { grep -cxF -- "$2" "$1" 2>/dev/null || true; }

# The stub's busy and awaiting states are files the test flips, read at every
# call: 0 | 1 | after-handoff (from the moment the watcher logs the handoff turn
# as done) | after-skip (from its "compact-only: skipping handoff" line). The
# log's LAST line decides, so a state never leaks into the next run's gates.
# handoff-seen: any line of the log, for a single run whose handoff turn is
# followed by a WARN line. cycle-handoff: from the handoff turn of the
# current run (the lines since the last TRIGGER or "-- run" mark). pulse: busy, except for the one reading that finds
# $SB/idle-pulse, which it consumes (a short idle moment between two turns).
# Every mux_busy reading is appended to $SB/reads as busy or idle.
stub_states() {
  cat >> "$BIN/mux-lib.sh" <<'STUB'
_last_log_is(){ tail -n1 "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null | grep -qF -- "$1"; }
_state_on(){ # $1 = state file
  case "$(cat "$1" 2>/dev/null)" in
    1) return 0 ;;
    after-handoff) _last_log_is "handoff turn completed" ;;
    after-skip) _last_log_is "compact-only: skipping handoff" ;;
    handoff-seen) grep -qF "handoff turn completed" "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null ;;
    cycle-handoff) tac "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null | sed '/TRIGGER\|^-- run/q' |
                   grep -qF "handoff turn completed" ;;
    pulse) [ -f "$SB/idle-pulse" ] || return 0; rm -f "$SB/idle-pulse"; return 1 ;;
    *) return 1 ;;
  esac
}
mux_awaiting_human(){ [ "${MUX_AWAITING:-0}" = 1 ] || _state_on "$SB/awaiting"; }
# Another sender (a lane message) types into the pane the first time anyone
# checks it for idle after the compaction landed: any idle check in that gap
# is the window it needs.
mux_busy(){
  if [ -f "$SB/other-armed" ] && [ ! -f "$SB/other-done" ] &&
     ls "$STATE"/*.compacted >/dev/null 2>&1; then
    printf 'OTHER-SENDER\n' >> "$SB/sent.log"; : > "$SB/other-done"
  fi
  if mux_awaiting_human || _state_on "$SB/busy"; then
    echo busy >> "$SB/reads"; return 0
  fi
  echo idle >> "$SB/reads"; return 1
}
mux_session_name(){ cat "$SB/session-name" 2>/dev/null; }
# The last guard (the composer's quiet wait) sees a turn start and refuses
# /compact once, when $SB/refuse-compact is down: a lane line took the pane
# between the watcher's idle reading and the keystroke. The pane then reads busy.
mux_send_line(){
  if [ "$1" = /compact ] && [ -f "$SB/refuse-compact" ]; then
    rm -f "$SB/refuse-compact"; echo 1 > "$SB/busy"
    MUX_REFUSAL_REASON=composer-busy; return 3
  fi
  if mux_awaiting_human; then MUX_REFUSAL_REASON=dialog; return 3; fi
  printf '%s\n' "$1" >> "$SB/sent.log"
}
STUB
}

setup() {
  sandbox_new
  stub_mux
  stub_states
  arm
  session_new "$SID" 40 "w1:p1"
  export MUX_LIVE_PANES="w1:p1" MUX_BUSY=0 MUX_AWAITING=0
  export AUTODEV_SETTLE=0 AUTODEV_POLL=1 AUTODEV_PRECHECK=2 AUTODEV_WAIT_IDLE=10 \
    AUTODEV_WAIT_COMPACT=10 AUTODEV_COMPACT_IDLE_WAIT=2
  echo 0 > "$SB/busy"; echo 0 > "$SB/awaiting"
}

# The session's side of a cycle, in the background: /handoff writes a handoff
# and its pointer and ends the turn; /compact lands a compaction; the reload
# line ends its turn. Each fires once per line seen.
session_side() {
  (
    hd=0 cp=0 rl=0
    for _ in $(seq 1 120); do
      if [ "$hd" = 0 ] && [ ! -f "$SB/goal-mode" ] && grep -qxF '/handoff' "$SB/sent.log" 2>/dev/null; then
        hf="$AUTODEV_HOME/handoffs/2026.12.12 00.00.00 handoff-kept.md"
        printf 'ours\n' > "$hf"; printf '%s\n' "$hf" > "$AUTODEV_HOME/handoffs/.latest.$SID"
        printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.idle"; hd=1
      fi
      if [ "$cp" = 0 ] && grep -qxF '/compact' "$SB/sent.log" 2>/dev/null; then
        printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.compacted"; cp=1
      fi
      if [ "$rl" = 0 ] && grep -q '^Read the handoff at' "$SB/sent.log" 2>/dev/null; then
        printf '%s\n' "$(( $(date +%s) + 2 ))" > "$STATE/$SID.idle"; rl=1
      fi
      [ -f "$SB/side-stop" ] && exit 0
      sleep 0.2
    done
  ) &
  side=$!
}
side_stop() { : > "$SB/side-stop"; wait "$side" 2>/dev/null; rm -f "$SB/side-stop"; }

watch() { bash "$BIN/auto-handoff-watch.sh" "$SID" >/dev/null 2>&1; }

echo "== G1: busy after the handoff turn keeps the compaction =="
setup
echo after-handoff > "$SB/busy"
session_side
watch
side_stop
assert_contains "the handoff was typed" "$(sent)" "/handoff"
assert_not_contains "no /compact into the busy pane" "$(sent)" "/compact"
assert_no_file "no cooldown stamped" "$STATE/$SID.cooldown"
assert_no_file "no abort counted" "$STATE/$SID.abort-count"
assert_file "the cycle turned compact-only: a compact-request is filed" "$STATE/$SID.compact-request"
assert_contains "and logged as such" "$(LOGF)" "cycle turns compact-only (compact-request filed)"
assert_eq "the last abort reason is recorded" "$(cut -d' ' -f2- "$STATE/$SID.last-abort" 2>/dev/null)" \
  "pane busy before /compact"
# The next idle Stop hook: the pane is idle now.
echo 0 > "$SB/busy"
printf '%s\n' "$(date +%s)" > "$STATE/$SID.idle"
session_side
watch
side_stop
assert_eq "the next idle Stop types /compact" "$(count_line "$SB/sent.log" /compact)" 1
assert_eq "and no second /handoff" "$(count_line "$SB/sent.log" /handoff)" 1
assert_contains "the retry ran compact-only" "$(LOGF)" "TRIGGER (compact-requested)"
assert_contains "and the reload followed" "$(sent)" "Read the handoff at"
assert_contains "the cycle completed" "$(LOGF)" "CYCLE COMPLETE (compact-requested, dry=0)"
assert_no_file "the request is consumed" "$STATE/$SID.compact-request"
assert_no_file "and the last abort reason cleared" "$STATE/$SID.last-abort"
sandbox_rm

echo "== G1: a request-triggered cycle keeps it too =="
setup
echo after-handoff > "$SB/busy"
: > "$STATE/$SID.handoff-request"
session_side
watch
side_stop
assert_no_file "no cooldown stamped" "$STATE/$SID.cooldown"
assert_file "a compact-request replaces the consumed handoff-request" "$STATE/$SID.compact-request"
assert_no_file "and the handoff-request is not re-filed (the handoff is written)" "$STATE/$SID.handoff-request"
sandbox_rm

echo "== G1: no handoff pointer, so the full cycle retries =="
setup
echo handoff-seen > "$SB/busy"
: > "$STATE/$SID.handoff-request"; touch -d '10 minutes ago' "$STATE/$SID.handoff-request"
# This handoff turn ends without writing a pointer of its own.
( for _ in $(seq 1 50); do
    if grep -qxF '/handoff' "$SB/sent.log" 2>/dev/null; then
      printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.idle"; exit 0
    fi
    sleep 0.2
  done ) &
watch; wait
assert_no_file "no cooldown stamped" "$STATE/$SID.cooldown"
assert_no_file "no abort counted" "$STATE/$SID.abort-count"
assert_no_file "no compact-request without a handoff to compact onto" "$STATE/$SID.compact-request"
assert_file "the consumed handoff-request is put back" "$STATE/$SID.handoff-request"
age=$(( $(date +%s) - $(date -r "$STATE/$SID.handoff-request" +%s) ))
assert_eq "with its original age" "$([ "$age" -ge 590 ] && echo old || echo "fresh (${age}s)")" old
sandbox_rm

# A /goal-style continuation: the seat's Stop check continues the turn that
# ran /handoff. The handoff and its pointer are written and the Stop stamp is
# down, but the pane is busy again at once and stays busy for $1 seconds; then
# the continued turn ends (a new Stop stamp, pane idle) and $SB/goal-end is
# written. The watcher sees: idle stamp newer than its send, pane busy.
goal_side() { # $1 = continuation seconds
  : > "$SB/goal-mode"
  (
    for _ in $(seq 1 100); do
      if grep -qxF '/handoff' "$SB/sent.log" 2>/dev/null; then
        hf="$AUTODEV_HOME/handoffs/2026.12.12 00.00.00 handoff-goal.md"
        printf 'ours\n' > "$hf"; printf '%s\n' "$hf" > "$AUTODEV_HOME/handoffs/.latest.$SID"
        echo 1 > "$SB/busy"
        printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.idle"
        sleep "$1"
        echo 0 > "$SB/busy"
        printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.idle"
        : > "$SB/goal-end"; exit 0
      fi
      sleep 0.2
    done
  ) &
  goal=$!
}

echo "== G1 (b) with a /goal-style continuation longer than the handoff wait =="
setup
export AUTODEV_WAIT_IDLE=3
goal_side 6
watch
assert_contains "the handoff was typed" "$(sent)" "/handoff"
assert_not_contains "no /compact into the continued turn" "$(sent)" "/compact"
assert_no_file "no cooldown stamped" "$STATE/$SID.cooldown"
assert_no_file "no abort counted" "$STATE/$SID.abort-count"
assert_file "the cycle turned compact-only" "$STATE/$SID.compact-request"
assert_contains "logged as a busy pane after the handoff" "$(LOGF)" \
  "handoff written, pane still busy"
wait "$goal"
# The continued turn ends: its Stop hook launches the watcher.
session_side
watch
side_stop
assert_eq "the continuation's Stop types /compact" "$(count_line "$SB/sent.log" /compact)" 1
assert_eq "and no second /handoff" "$(count_line "$SB/sent.log" /handoff)" 1
assert_contains "the cycle completed" "$(LOGF)" "CYCLE COMPLETE (compact-requested, dry=0)"
unset AUTODEV_WAIT_IDLE
sandbox_rm

echo "== G1 (b) with a /goal-style continuation inside the handoff wait =="
setup
goal_side 3
session_side
watch
side_stop; wait "$goal"
assert_eq "one cycle: /compact after the continuation" "$(count_line "$SB/sent.log" /compact)" 1
assert_contains "the cycle completed in one run" "$(LOGF)" "CYCLE COMPLETE (threshold, dry=0)"
assert_no_file "no request left over" "$STATE/$SID.compact-request"
sandbox_rm

echo "== G2: a busy retry retries again, with no give-up count =="
setup
handoff_pointer "$SID"
: > "$STATE/$SID.compact-request"; touch -d '5 minutes ago' "$STATE/$SID.compact-request"
req_mtime=$(date -r "$STATE/$SID.compact-request" +%s)
# Busy whenever a compact-only cycle reads the pane, three cycles running.
echo 1 > "$SB/busy"
for n in 1 2 3; do
  watch
  assert_file "busy retry $n: the compact-request survives" "$STATE/$SID.compact-request"
  assert_no_file "busy retry $n: no cooldown stamped" "$STATE/$SID.cooldown"
  assert_no_file "busy retry $n: no abort counted" "$STATE/$SID.abort-count"
done
assert_eq "the request keeps its original age" "$(date -r "$STATE/$SID.compact-request" +%s)" "$req_mtime"
assert_eq "each retry logged a plain deferral" \
  "$(grep -c 'DEFER busy pane' "$AUTODEV_HOME/logs/auto-handoff.log")" 3
assert_not_contains "nothing typed while busy" "$(sent)" "/compact"
# The sweep still re-arms the watcher: nothing counts toward giving up.
stub_watcher
bash "$BIN/auto-handoff-sweep.sh" >/dev/null 2>&1
assert_launched "the sweep re-arms the watcher for the kept request" "$SID"
assert_no_file "and never marks the seat stuck" "$STATE/$SID.stuck"
sandbox_rm

echo "== G2: full-cycle retries never count toward giving up =="
# No handoff pointer of its own, so each retry is a full cycle, and the pane is
# busy after every handoff turn. The seat already has four aborts from other
# causes: one more would mark it stuck (MAX_ABORTS=5).
setup
echo cycle-handoff > "$SB/busy"
echo 4 > "$STATE/$SID.abort-count"
: > "$STATE/$SID.handoff-request"
( n=0
  for _ in $(seq 1 200); do
    c=$(count_line "$SB/sent.log" /handoff)
    if [ "${c:-0}" -gt "$n" ]; then
      n=$c; printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.idle"
    fi
    [ -f "$SB/side-stop" ] && exit 0
    sleep 0.2
  done ) &
side=$!
for n in 1 2 3; do
  echo "-- run $n" >> "$AUTODEV_HOME/logs/auto-handoff.log"
  watch
  assert_no_file "full retry $n: no cooldown stamped" "$STATE/$SID.cooldown"
  assert_eq "full retry $n: the abort count is unchanged" "$(cat "$STATE/$SID.abort-count")" 4
  assert_file "full retry $n: the handoff-request is put back" "$STATE/$SID.handoff-request"
done
side_stop
assert_eq "each retry typed its handoff" "$(count_line "$SB/sent.log" /handoff)" 3
assert_no_file "the seat is never marked stuck" "$STATE/$SID.stuck"
sandbox_rm

echo "== G2: awaiting-human still defers =="
setup
echo after-handoff > "$SB/awaiting"
session_side
watch
side_stop
assert_contains "an open question after the handoff defers as awaiting-human" "$(LOGF)" \
  "DEFER awaiting-human (before /compact)"
assert_not_contains "and does not turn compact-only" "$(LOGF)" "cycle turns compact-only"
assert_no_file "no cooldown stamped" "$STATE/$SID.cooldown"
assert_no_file "no abort counted" "$STATE/$SID.abort-count"
assert_not_contains "nothing typed over the question" "$(sent)" "/compact"
assert_file "the owed compaction is kept as compact-only" "$STATE/$SID.compact-request"
sandbox_rm
setup
handoff_pointer "$SID"
: > "$STATE/$SID.compact-request"
MUX_AWAITING=1 watch
assert_contains "an open question at the pre-send gate defers as before" "$(LOGF)" \
  "DEFER awaiting-human (pre-send)"
assert_file "and the request survives" "$STATE/$SID.compact-request"
sandbox_rm

echo "== Scope (e): busy most of the time, /compact within one idle reading =="
# The seat runs a turn every few minutes; between two turns the pane reads
# idle once, and a lane line takes the next moment. Compressed: each sweep
# finds the pane busy; then one idle reading comes.
setup
handoff_pointer "$SID"
: > "$STATE/$SID.compact-request"; touch -d '20 minutes ago' "$STATE/$SID.compact-request"
echo pulse > "$SB/busy"
watch; watch
assert_not_contains "busy sweeps type nothing" "$(sent)" "/compact"
assert_file "and keep the request" "$STATE/$SID.compact-request"
assert_no_file "with no cooldown" "$STATE/$SID.cooldown"
# The watcher is polling a busy pane when the idle reading comes.
export AUTODEV_PRECHECK=6
: > "$SB/reads"
session_side
( sleep 2; : > "$SB/idle-pulse" ) &
watch
side_stop; wait
assert_eq "/compact goes at that one idle reading" "$(count_line "$SB/sent.log" /compact)" 1
assert_eq "one idle reading was all it took" "$(grep -cx idle "$SB/reads")" 1
assert_contains "the cycle completed" "$(LOGF)" "CYCLE COMPLETE (compact-requested, dry=0)"
sandbox_rm
# The idle reading is the first one the watcher takes (a Stop or a sweep that
# lands on it).
setup
handoff_pointer "$SID"
: > "$STATE/$SID.compact-request"
echo pulse > "$SB/busy"
: > "$SB/idle-pulse"; : > "$SB/reads"
session_side
watch
side_stop
assert_eq "an idle first reading types /compact" "$(count_line "$SB/sent.log" /compact)" 1
assert_eq "from that one reading" "$(grep -cx idle "$SB/reads")" 1
sandbox_rm

echo "== G3: the reload line follows /compact directly =="
setup
handoff_pointer "$SID"
: > "$STATE/$SID.compact-request"
: > "$SB/other-armed"
printf 'seat-name\n' > "$SB/session-name"
session_side
watch
side_stop
after_compact=$(grep -A1 -xF '/compact' "$SB/sent.log" | sed -n 2p)
assert_contains "the line after /compact is the reload" "$after_compact" "Read the handoff at"
assert_not_contains "no other sender's line comes between them" "$after_compact" "OTHER-SENDER"
reload_n=$(grep -n '^Read the handoff at' "$SB/sent.log" | cut -d: -f1)
rename_n=$(grep -n '^/rename seat-name$' "$SB/sent.log" | cut -d: -f1)
assert_eq "the rename waits for the reload turn" \
  "$([ -n "$rename_n" ] && [ -n "$reload_n" ] && [ "$rename_n" -gt "$reload_n" ] && echo after || echo "reload=$reload_n rename=$rename_n")" after
assert_contains "the cycle completed" "$(LOGF)" "CYCLE COMPLETE"
sandbox_rm

# Rework r1 (P1): the last guard refuses /compact after the handoff landed. A
# turn starts during mux_send_line's quiet wait, so the composer guard refuses
# the keystroke. The compaction stays owed as compact-only.
# $1 = filed: the handoff helper filed a compact-request during the /handoff
# turn; none: it filed none (it saw this watcher's lock).
helper_side() { # $1 = filed | none
  (
    for _ in $(seq 1 100); do
      if grep -qxF '/handoff' "$SB/sent.log" 2>/dev/null; then
        hf="$AUTODEV_HOME/handoffs/2026.12.12 00.00.00 handoff-race.md"
        printf 'ours\n' > "$hf"; printf '%s\n' "$hf" > "$AUTODEV_HOME/handoffs/.latest.$SID"
        if [ "$1" = filed ]; then
          : > "$STATE/$SID.compact-request"; touch -d '3 minutes ago' "$STATE/$SID.compact-request"
        fi
        printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.idle"; exit 0
      fi
      sleep 0.2
    done
  ) &
  helper=$!
}
# The next idle reading: the turn the lane line started is over.
next_idle_stop() {
  echo 0 > "$SB/busy"
  printf '%s\n' "$(date +%s)" > "$STATE/$SID.idle"
  session_side
  watch
  side_stop
}
race_gates() { # $1 = case label
  assert_eq "[$1] the race: /compact is refused, nothing typed" "$(count_line "$SB/sent.log" /compact)" 0
  assert_contains "[$1] by the last guard" "$(LOGF)" "DEFER composer-busy (refused [/compact])"
  assert_file "[$1] the owed compaction is kept as a compact-request" "$STATE/$SID.compact-request"
  assert_no_file "[$1] no cooldown stamped" "$STATE/$SID.cooldown"
  assert_no_file "[$1] no abort counted" "$STATE/$SID.abort-count"
  next_idle_stop
  assert_eq "[$1] the next idle reading types /compact" "$(count_line "$SB/sent.log" /compact)" 1
  assert_eq "[$1] with no second /handoff" "$(count_line "$SB/sent.log" /handoff)" 1
  assert_contains "[$1] the retry ran compact-only" "$(LOGF)" "TRIGGER (compact-requested)"
  assert_contains "[$1] and completed" "$(LOGF)" "CYCLE COMPLETE (compact-requested, dry=0)"
  assert_no_file "[$1] no abort counted on the way" "$STATE/$SID.abort-count"
}

echo "== rework G1: over the line, a handoff-request existed and was consumed =="
setup
: > "$STATE/$SID.handoff-request"; touch -d '4 minutes ago' "$STATE/$SID.handoff-request"
: > "$SB/refuse-compact"
helper_side none
watch; wait "$helper"
assert_no_file "[requested] the handoff-request is not put back (its handoff is written)" \
  "$STATE/$SID.handoff-request"
req_age=$(( $(date +%s) - $(date -r "$STATE/$SID.compact-request" +%s 2>/dev/null || date +%s) ))
assert_eq "[requested] the compact-request carries the first ask's age" \
  "$([ "$req_age" -ge 230 ] && echo original || echo "fresh (${req_age}s)")" original
race_gates requested
sandbox_rm

# Control: a request the helper filed during the handoff turn was never
# consumed, so it survives the refusal even without the fix; the fix must keep
# it as it is (its own age), not replace it.
echo "== rework G1: over the line, a request filed during the handoff turn =="
setup
: > "$SB/refuse-compact"
helper_side filed
watch; wait "$helper"
req_age=$(( $(date +%s) - $(date -r "$STATE/$SID.compact-request" +%s 2>/dev/null || date +%s) ))
assert_eq "[filed] the helper's request keeps its own age" \
  "$([ "$req_age" -ge 170 ] && echo kept || echo "replaced (${req_age}s)")" kept
assert_contains "[filed] and is logged as kept" "$(LOGF)" "compact-request kept; cycle is compact-only"
race_gates filed
sandbox_rm

echo "== rework G1: over the line, the helper filed none (the watcher held the lock) =="
setup
: > "$SB/refuse-compact"
helper_side none
watch; wait "$helper"
assert_contains "[none] a compact-request is filed" "$(LOGF)" "compact-request filed; cycle is compact-only"
race_gates none
sandbox_rm

echo "== rework G2: below the line, a voluntary handoff keeps its /compact =="
setup
session_new "$SID" 20 "w1:p1"
: > "$STATE/$SID.handoff-request"; touch -d '4 minutes ago' "$STATE/$SID.handoff-request"
: > "$SB/refuse-compact"
helper_side none
watch; wait "$helper"
assert_no_file "[voluntary] the handoff-request is not put back (its handoff is written)" \
  "$STATE/$SID.handoff-request"
req_age=$(( $(date +%s) - $(date -r "$STATE/$SID.compact-request" +%s 2>/dev/null || date +%s) ))
assert_eq "[voluntary] the compact-request carries the first ask's age" \
  "$([ "$req_age" -ge 230 ] && echo original || echo "fresh (${req_age}s)")" original
race_gates voluntary
sandbox_rm

finish
