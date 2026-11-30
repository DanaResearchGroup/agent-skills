#!/usr/bin/env bash
# A compaction that lands after the watcher stopped waiting for it (I-693).
#
# The watcher waits WAIT_COMPACT for <sid>.compacted to move past its /compact,
# then aborts. A slow compaction still finishes afterwards. Before this fix
# nothing sent the reload line: the cycle had exited, and the next pass removed
# the session's compact-request as stale. The session sat compacted and idle,
# its handoff never read. Now the abort leaves <sid>.late-compact, and the sweep
# or the next watcher sends the reload once the stamp moves past the /compact.

. "$(dirname "$0")/lib.sh"

SID=69369369-6936-6936-6936-693693693693
export SID
export AUTODEV_WAIT_COMPACT=1 AUTODEV_POLL=0.1 AUTODEV_SETTLE=0

setup() {
  sandbox_new
  stub_mux
  arm
  session_new "$SID" 55 "w1:p1"
  export MUX_LIVE_PANES="w1:p1" MUX_BUSY=0 MUX_AWAITING=0
  H="$AUTODEV_HOME/handoffs/2026.01.03 00.00.00 handoff-late.md"
  printf 'ours\n' > "$H"
  touch -d '1 hour ago' "$H"
  printf '%s\n' "$H" > "$AUTODEV_HOME/handoffs/.latest.$SID"
  # The handoff turn ended before the /compact went out.
  printf '%s\n' "$(( $(date +%s) - 60 ))" > "$STATE/$SID.idle"
  RELOAD="Read the handoff at \"$H\" and continue execution from where it leaves off."
}

watch() { bash "$BIN/auto-handoff-watch.sh" "$SID" >/dev/null 2>&1; }
reloads() { grep -cxF -- "$RELOAD" "$SB/sent.log" 2>/dev/null; }
logtext() { cat "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null; }

# A real cycle whose /compact confirmation times out: the session's own
# compact-request (as the handoff skill files it) drives a compact-only cycle.
abort_compact() {
  : > "$STATE/$SID.compact-request"
  rm -f "$STATE/$SID.cooldown"
  watch
}
# The compaction lands now, after the abort.
land_compaction() { printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.compacted"; }
late_field() { sed -n "s/^$1=//p" "$STATE/$SID.late-compact" 2>/dev/null; }
# Wait (bounded) for a detached watcher to finish its work.
wait_for_log() { # $1 = fixed string
  for _ in $(seq 1 100); do
    grep -qF -- "$1" "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}

echo "== a compaction after the abort still gets its reload, once (watcher path) =="

setup
abort_compact
assert_contains "the cycle aborted on the /compact wait" "$(logtext)" "ABORT /compact did not complete"
assert_file "the abort records the pending reload" "$STATE/$SID.late-compact"
assert_eq "the state names the handoff the reload would name" "$(late_field handoff)" "$H"
assert_eq "no reload before the compaction lands" "$(reloads)" "0"
land_compaction
watch
assert_eq "the late compaction gets exactly one reload line" "$(reloads)" "1"
assert_contains "the log names the case" "$(logtext)" "LATE-COMPACT reload sent (compacted "
assert_no_file "the state is cleared once the reload lands" "$STATE/$SID.late-compact"
assert_no_file "a late reload clears the abort counter like a completed cycle" "$STATE/$SID.abort-count"
watch
assert_eq "a later watcher run does not send it again" "$(reloads)" "1"
sandbox_rm

echo "== the sweep sends it within one tick, past cooldown and the abort ceiling =="

setup
abort_compact
land_compaction
printf '5\n' > "$STATE/$SID.abort-count"   # at MAX_ABORTS: the sweep would mark it stuck
bash "$BIN/auto-handoff-sweep.sh" >/dev/null 2>&1
wait_for_log "LATE-COMPACT reload sent"
assert_contains "the sweep re-arms the watcher for the late compaction" "$(logtext)" "SWEEP re-arming watcher (late compaction"
assert_eq "the sweep tick sends exactly one reload" "$(reloads)" "1"
assert_no_file "the sweep path clears the state" "$STATE/$SID.late-compact"
assert_no_file "the sweep path clears the abort counter" "$STATE/$SID.abort-count"
assert_no_file "a late compaction that got its reload is not flagged stuck" "$STATE/$SID.stuck"
sandbox_rm

echo "== a stamp that never moves: no reload, state dropped after the bound =="

setup
abort_compact
watch
assert_eq "no compaction yet: no reload" "$(reloads)" "0"
assert_file "inside the bound the state waits" "$STATE/$SID.late-compact"
# Age the state past its 2 h bound.
sed -i "s/^sent=.*/sent=$(( $(date +%s) - 7300 ))/" "$STATE/$SID.late-compact"
bash "$BIN/auto-handoff-sweep.sh" >/dev/null 2>&1
assert_no_file "past the bound the sweep clears the state" "$STATE/$SID.late-compact"
assert_contains "the drop is logged with its reason" "$(logtext)" "LATE-COMPACT dropped: no reload within 7200s"
assert_eq "an expired state sends nothing" "$(reloads)" "0"
sandbox_rm

# The bound holds even when the compaction does land, but too late.
setup
abort_compact
sed -i "s/^sent=.*/sent=$(( $(date +%s) - 7300 ))/" "$STATE/$SID.late-compact"
land_compaction
watch
assert_eq "a compaction past the bound gets no reload" "$(reloads)" "0"
assert_no_file "the watcher clears an expired state" "$STATE/$SID.late-compact"
sandbox_rm

echo "== a stamp older than the send: no reload =="

setup
abort_compact
printf '%s\n' "$(( $(late_field sent) - 30 ))" > "$STATE/$SID.compacted"
watch
bash "$BIN/auto-handoff-sweep.sh" >/dev/null 2>&1
sleep 1
assert_eq "an older compaction stamp sends no reload" "$(reloads)" "0"
assert_file "the state keeps waiting for a newer stamp" "$STATE/$SID.late-compact"
sandbox_rm

echo "== a missing or moved pointer: no reload, reason logged =="

setup
abort_compact
rm -f "$AUTODEV_HOME/handoffs/.latest.$SID"
land_compaction
watch
assert_eq "a missing pointer sends no reload" "$(reloads)" "0"
assert_contains "the missing pointer is the logged reason" "$(logtext)" "LATE-COMPACT dropped: no handoff pointer"
assert_no_file "the state is cleared" "$STATE/$SID.late-compact"
sandbox_rm

setup
abort_compact
H2="$AUTODEV_HOME/handoffs/2026.01.04 00.00.00 handoff-newer.md"
printf 'newer\n' > "$H2"; printf '%s\n' "$H2" > "$AUTODEV_HOME/handoffs/.latest.$SID"
land_compaction
watch
assert_eq "a pointer that moved since the abort sends no reload" "$(reloads)" "0"
assert_contains "the moved pointer is the logged reason" "$(logtext)" "LATE-COMPACT dropped: the pointer names a different handoff"
sandbox_rm

setup
abort_compact
touch "$H"   # a fixed-name handoff rewritten after the /compact
land_compaction
watch
assert_eq "a handoff written after the /compact sends no reload" "$(reloads)" "0"
assert_contains "the rewrite is the logged reason" "$(logtext)" "LATE-COMPACT dropped: the handoff was written after /compact"
sandbox_rm

echo "== a session that moved on gets no reload =="

setup
abort_compact
land_compaction
printf '%s\n' "$(( $(date +%s) + 5 ))" > "$STATE/$SID.idle"   # a turn ended after the compaction
watch
assert_eq "a turn after the compaction cancels the reload" "$(reloads)" "0"
assert_contains "moving on is the logged reason" "$(logtext)" "LATE-COMPACT dropped: a turn completed after the compaction"
sandbox_rm

echo "== a pane at a menu: no reload this tick, state kept, next free tick sends =="

setup
abort_compact
land_compaction
export MUX_AWAITING=1
watch
assert_eq "no reload into a pane at a menu" "$(reloads)" "0"
assert_file "the state stays for the next tick" "$STATE/$SID.late-compact"
assert_contains "the deferral is logged" "$(logtext)" "DEFER LATE-COMPACT reload: pane shows a prompt"
export MUX_BUSY=1 MUX_AWAITING=0
watch
assert_eq "no reload into a busy pane" "$(reloads)" "0"
assert_file "the state stays while the pane is busy" "$STATE/$SID.late-compact"
export MUX_BUSY=0
bash "$BIN/auto-handoff-sweep.sh" >/dev/null 2>&1
wait_for_log "LATE-COMPACT reload sent"
assert_eq "the next free tick sends it, once" "$(reloads)" "1"
sandbox_rm

echo "== the sweep path and the watcher path race: one reload =="

setup
abort_compact
land_compaction
bash "$BIN/auto-handoff-sweep.sh" >/dev/null 2>&1 &
for _ in 1 2 3 4; do watch & done
wait
wait_for_log "LATE-COMPACT reload sent"
sleep 2   # let any loser of the race finish
assert_eq "racing sweep and watchers send one reload" "$(reloads)" "1"
assert_eq "one LATE-COMPACT line" "$(grep -c 'LATE-COMPACT reload sent' "$AUTODEV_HOME/logs/auto-handoff.log")" "1"
sandbox_rm

echo "== the condition changes while the caller is on its way to the lock =="

# The pre-lock verdict says send. Between it and the cycle lock, another process
# sends the reload and clears the state (or the session moves on). The watcher
# must judge again under the lock and send nothing.
lock_race() { # $1 = what changes between the pre-lock verdict and the lock
  cat >> "$BIN/mux-lib.sh" <<STUB
mux_pane_live(){
  if [ -f "\$SB/live-hook" ]; then rm -f "\$SB/live-hook"; $1; fi
  case " \${MUX_LIVE_PANES:-} " in *" \$PANE "*) return 0;; *) return 1;; esac
}
STUB
  : > "$SB/live-hook"
}
setup
abort_compact
land_compaction
# shellcheck disable=SC2016  # expanded inside the stub, at run time
lock_race 'rm -f "$STATE/$SID.late-compact"'
watch
assert_eq "state cleared before the lock: no reload" "$(reloads)" "0"
sandbox_rm

setup
abort_compact
land_compaction
# shellcheck disable=SC2016  # expanded inside the stub, at run time
lock_race 'printf "%s\n" "$(( $(date +%s) + 5 ))" > "$STATE/$SID.idle"'
watch
assert_eq "session moved on before the lock: no reload" "$(reloads)" "0"
assert_no_file "the re-check under the lock drops the state" "$STATE/$SID.late-compact"
sandbox_rm

# A held cycle lock: the caller backs off, and once the holder has sent the
# reload, a later caller finds nothing to send.
setup
abort_compact
land_compaction
hold_cycle_lock "$SID"
watch
assert_eq "a held cycle lock blocks the late reload" "$(reloads)" "0"
rm -f "$STATE/$SID.late-compact"   # the holder sent it
release_cycle_lock; rm -f "$STATE/$SID.cycle.lock"
watch
assert_eq "after the holder sent it, nothing is sent again" "$(reloads)" "0"
sandbox_rm

echo "== a new cycle supersedes a pending late compaction =="

setup
abort_compact
assert_file "a late compaction is pending" "$STATE/$SID.late-compact"
(
  for _ in $(seq 1 100); do
    if [ "$(grep -cxF '/compact' "$SB/sent.log" 2>/dev/null)" -ge 2 ]; then
      printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.compacted"; exit 0
    fi
    sleep 0.1
  done
) &
AUTODEV_WAIT_COMPACT=5 abort_compact
wait
assert_contains "the new cycle completes" "$(logtext)" "CYCLE COMPLETE"
assert_contains "the pending state is dropped as superseded" "$(logtext)" "LATE-COMPACT dropped: superseded by a new cycle"
assert_eq "only the new cycle's reload is sent" "$(reloads)" "1"
watch
assert_eq "no second reload from the old state" "$(reloads)" "1"
sandbox_rm

finish
