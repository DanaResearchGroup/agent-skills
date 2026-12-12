#!/usr/bin/env bash
# I-1009 G4: a seat more than 100k tokens past its handoff line (300k on a
# 1M-context seat) gets ONE notice per episode, to its owner (Slack) and to the
# Method Persona (session lane), naming the last abort reason. The episode ends
# when the seat compacts; a seat that runs over again after that gets a new one.
# Scope addition (a): a compact-request pending more than 30 minutes gets ONE
# notice per episode on the same route, naming the tab to type /compact in.

. "$(dirname "$0")/lib.sh"

SID=10091009-0004-0004-0004-100910091009

setup() {
  sandbox_new
  stub_mux
  stub_watcher
  arm
  session_new "$SID" 40 "w1:p1"
  export MUX_LIVE_PANES="w1:p1" MUX_BUSY=0
  # Fakes over the harness's tripwires: record every send, succeed.
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$SB/slack.log"\n' > "$SB/fake-slack"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$SB/lane.log"\n' > "$SB/fake-lane"
  chmod +x "$SB/fake-slack" "$SB/fake-lane"
  export AUTODEV_SLACK_CMD="$SB/fake-slack" AUTODEV_LANE_CMD="$SB/fake-lane"
  : > "$SB/slack.log"; : > "$SB/lane.log"
  # A fake machine name, so the Slack head is checked without this host's name.
  mkdir -p "$SB/fakehost"
  printf '#!/usr/bin/env bash\necho fake-machine-7\n' > "$SB/fakehost/hostname"
  chmod +x "$SB/fakehost/hostname"
  PATH="$SB/fakehost:${PATH#"$SB/fakehost:"}"
}
reading() { # $1 = tok, $2 = win: a status-line reading
  printf 'pct=%s tok=%s win=%s ts=%s\n' "$(( $1 * 100 / $2 ))" "$1" "$2" "$(date +%s)" > "$STATE/$SID.ctx"
}
sweep() { bash "$BIN/auto-handoff-sweep.sh" >/dev/null 2>&1; }
lines() { grep -c . "$1" 2>/dev/null || true; }

echo "== one notice per episode at the threshold =="
setup
printf '%s pane busy before /compact\n' "$(( $(date +%s) - 120 ))" > "$STATE/$SID.last-abort"
reading 160000 200000          # line 70k: 90k over, below the alarm
sweep
assert_eq "90k past the line: no Slack line" "$(lines "$SB/slack.log")" 0
assert_eq "90k past the line: no lane line" "$(lines "$SB/lane.log")" 0
reading 171000 200000          # 101k over
sweep
assert_eq "101k past the line: one Slack line" "$(lines "$SB/slack.log")" 1
assert_eq "101k past the line: one lane line" "$(lines "$SB/lane.log")" 1
assert_contains "the notice names the last abort reason" "$(cat "$SB/slack.log")" \
  "Last abort reason: pane busy before /compact (2 min ago)"
assert_contains "the Slack line names the machine (alert_host)" "$(cat "$SB/slack.log")" \
  "⚠️ *fake-machine-7* — \`autodev\` seat "
printf 'G3 rendered: %s\n' "$(head -n1 "$SB/slack.log")"
assert_contains "the lane line goes to the Method Persona" "$(cat "$SB/lane.log")" "--to persona:method"
assert_contains "and says how far past the line" "$(cat "$SB/lane.log")" "101k tokens past its handoff line"
reading 190000 200000
sweep; sweep
assert_eq "later sweeps in the episode send no second Slack line" "$(lines "$SB/slack.log")" 1
assert_eq "nor a second lane line" "$(lines "$SB/lane.log")" 1
# The seat compacts: the episode is over. Still over after it (a new reading),
# it is a new episode.
printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.compacted"
reading 50000 200000
sweep
assert_eq "below the line after compacting: nothing sent" "$(lines "$SB/slack.log")" 1
reading 175000 200000
sweep; sweep
assert_eq "over again after a compaction: one new Slack line" "$(lines "$SB/slack.log")" 2
assert_eq "and one new lane line" "$(lines "$SB/lane.log")" 2
sandbox_rm

echo "== a failed send retries, a sent one does not =="
setup
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$SB/lane-fail.log"\nexit 1\n' > "$SB/fake-lane"
reading 180000 200000
sweep
assert_eq "Slack sent once" "$(lines "$SB/slack.log")" 1
assert_eq "the lane send failed" "$(lines "$SB/lane-fail.log")" 1
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$SB/lane.log"\n' > "$SB/fake-lane"
sweep
assert_eq "the next sweep retries the lane line" "$(lines "$SB/lane.log")" 1
assert_eq "and does not repeat the Slack line" "$(lines "$SB/slack.log")" 1
sandbox_rm

echo "== no notice in dry-run, nor on a stale reading =="
setup
rm -f "$STATE/auto-handoff.armed"
reading 180000 200000
sweep
assert_eq "unarmed (dry-run): no notice" "$(lines "$SB/slack.log")" 0
arm
touch -d '2 hours ago' "$STATE/$SID.ctx"
sweep
assert_eq "a reading two hours old (a closed seat): no notice" "$(lines "$SB/slack.log")" 0
reading 180000 200000
touch -d '1 minute ago' "$STATE/$SID.ctx"
printf '%s\n' "$(date +%s)" > "$STATE/$SID.compacted"
sweep
assert_eq "a reading older than the last compaction: no notice" "$(lines "$SB/slack.log")" 0
reading 180000 200000
sweep
assert_eq "control: the same reading, fresh and armed, alarms" "$(lines "$SB/slack.log")" 1
sandbox_rm

echo "== a 1M-context seat alarms at 300k =="
setup
reading 600000 1000000         # line 350k: 250k over
sweep
assert_eq "250k past the line on 1M: no notice" "$(lines "$SB/slack.log")" 0
reading 651000 1000000         # 301k over
sweep
assert_eq "301k past the line on 1M: one notice" "$(lines "$SB/slack.log")" 1
assert_contains "with no abort recorded, it says so" "$(cat "$SB/slack.log")" "Last abort reason: none recorded"
sandbox_rm

echo "== a Persona seat measures from its token line =="
setup
export AUTODEV_PERSONA_ROOT="$SB/Persona"
mkdir -p "$SB/Persona/method"
printf '%s\n' "$SB/Persona/method" > "$STATE/$SID.workdir"
reading 450000 1000000         # token line 200k: 250k over
sweep
assert_eq "250k past the token line: no notice" "$(lines "$SB/slack.log")" 0
reading 501000 1000000
sweep
assert_eq "301k past the token line: one notice" "$(lines "$SB/slack.log")" 1
unset AUTODEV_PERSONA_ROOT
sandbox_rm

echo "== the condition is re-checked under the page lock =="
# The seat compacts while the sweep waits for the page lock: no notice.
for variant in compacted control; do
  setup
  reading 180000 200000
  ( flock 9; : > "$SB/held"; while [ ! -f "$SB/release" ]; do sleep 0.1; done ) 9>"$STATE/$SID.page.lock" &
  holder=$!
  for _ in $(seq 1 50); do [ -f "$SB/held" ] && break; sleep 0.1; done
  AUTODEV_ALERT_LOCK_WAIT=20 bash "$BIN/auto-handoff-sweep.sh" >/dev/null 2>&1 &
  sweeper=$!
  for _ in $(seq 1 100); do
    grep -qF "OVERSHOOT waiting for the page lock" "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null && break
    sleep 0.1
  done
  assert_contains "[$variant] the sweep waits for the page lock" \
    "$(cat "$AUTODEV_HOME/logs/auto-handoff.log")" "OVERSHOOT waiting for the page lock"
  if [ "$variant" = compacted ]; then
    printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.compacted"
    reading 40000 200000
  fi
  : > "$SB/release"; wait "$holder"; wait "$sweeper"
  if [ "$variant" = compacted ]; then
    assert_eq "a seat that compacted during the wait gets no notice" "$(lines "$SB/slack.log")" 0
  else
    assert_eq "control: the notice goes out once the lock frees" "$(lines "$SB/slack.log")" 1
  fi
  sandbox_rm
done

echo "== Scope (a): a compact-request pending over 30 minutes =="
# The seat sits below the overshoot alarm, so only the pending request speaks.
pending_setup() {
  setup
  printf 't1\n' > "$STATE/$SID.herdr-tab"; printf 'Grants ⌛30s' > "$SB/tab-t1"
  handoff_pointer "$SID"
  reading 80000 200000
  : > "$STATE/$SID.compact-request"
}
pending_setup
touch -d '29 minutes ago' "$STATE/$SID.compact-request"
sweep
assert_eq "29 minutes: no Slack line" "$(lines "$SB/slack.log")" 0
assert_eq "29 minutes: no lane line" "$(lines "$SB/lane.log")" 0
printf '%s busy pane at the pre-send idle gate\n' "$(( $(date +%s) - 180 ))" > "$STATE/$SID.last-abort"
touch -d '31 minutes ago' "$STATE/$SID.compact-request"
sweep
assert_eq "31 minutes: one Slack line" "$(lines "$SB/slack.log")" 1
assert_eq "31 minutes: one lane line" "$(lines "$SB/lane.log")" 1
assert_contains "the notice names the tab to type /compact in" "$(cat "$SB/slack.log")" \
  "type /compact in tab 'Grants'"
assert_contains "and how long the request waited" "$(cat "$SB/slack.log")" "a /compact pending for 31 min"
assert_contains "and the last abort reason" "$(cat "$SB/slack.log")" \
  "Last abort reason: busy pane at the pre-send idle gate (3 min ago)"
assert_contains "the lane line goes to the Method Persona" "$(cat "$SB/lane.log")" "--to persona:method"
assert_contains "and names the tab too" "$(cat "$SB/lane.log")" "type /compact in tab 'Grants'"
sweep; sweep
assert_eq "later sweeps in the episode send no second Slack line" "$(lines "$SB/slack.log")" 1
assert_eq "nor a second lane line" "$(lines "$SB/lane.log")" 1
# The watcher's re-file keeps the request's age: still the same episode.
mt=$(date -r "$STATE/$SID.compact-request" +%s.%N)
rm -f "$STATE/$SID.compact-request"; : > "$STATE/$SID.compact-request"
touch -d "@$mt" "$STATE/$SID.compact-request"
sweep
assert_eq "a re-filed request with its original age is the same episode" "$(lines "$SB/slack.log")" 1
# The compaction lands and consumes the request; a later request that waits
# again is a new episode.
printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.compacted"
rm -f "$STATE/$SID.compact-request"
sweep
assert_eq "no request after the compaction: nothing sent" "$(lines "$SB/slack.log")" 1
sleep 1
handoff_pointer "$SID"
: > "$STATE/$SID.compact-request"; touch -d '40 minutes ago' "$STATE/$SID.compact-request"
rm -f "$STATE/$SID.compacted"
sweep
assert_eq "a new request that waits 30 minutes: one new Slack line" "$(lines "$SB/slack.log")" 2
assert_eq "and one new lane line" "$(lines "$SB/lane.log")" 2
sandbox_rm

echo "== Scope (a): no notice in dry-run, nor for a request with no handoff =="
pending_setup
touch -d '45 minutes ago' "$STATE/$SID.compact-request"
rm -f "$STATE/auto-handoff.armed"
sweep
assert_eq "unarmed (dry-run): no notice" "$(lines "$SB/slack.log")" 0
arm
rm -f "$AUTODEV_HOME/handoffs/.latest.$SID"
: > "$STATE/$SID.compact-request"; touch -d '45 minutes ago' "$STATE/$SID.compact-request"
sweep
assert_eq "a request with no handoff pointer (stale, reaped): no notice" "$(lines "$SB/slack.log")" 0
handoff_pointer "$SID"
: > "$STATE/$SID.compact-request"; touch -d '45 minutes ago' "$STATE/$SID.compact-request"
sweep
assert_eq "control: with its handoff pointer, it alarms" "$(lines "$SB/slack.log")" 1
sandbox_rm

echo "== Scope (a): a seat with no tab label names its session =="
setup
handoff_pointer "$SID"
reading 80000 200000
: > "$STATE/$SID.compact-request"; touch -d '35 minutes ago' "$STATE/$SID.compact-request"
sweep
assert_contains "no tab: the notice names the session" "$(cat "$SB/slack.log")" \
  "type /compact in the pane of session ${SID:0:8}"
sandbox_rm

echo "== rework G3: notices the budget skipped go first next sweep =="
# Three seats owe a notice. The first seat's Slack and lane sends each time out,
# which spends the whole budget, so the sweep skips the two after it. The next
# sweep must deliver those two before it retries the slow seat.
setup
SLOW=aaaa0000-0000-0000-0000-000000000000
B=bbbb0000-0000-0000-0000-000000000000
C=cccc0000-0000-0000-0000-000000000000
rm -f "$STATE/$SID".*
for s in "$SLOW" "$B" "$C"; do
  session_new "$s" 40 "p-${s:0:4}"
  printf 'pct=90 tok=180000 win=200000 ts=%s\n' "$(date +%s)" > "$STATE/$s.ctx"
done
export MUX_LIVE_PANES="p-aaaa p-bbbb p-cccc"
# exec: the timeout's signal must reach the sleep, or the open pipe holds the
# command substitution until it ends.
for f in fake-slack fake-lane; do
  log=${f#fake-}.log
  printf '#!/usr/bin/env bash\ncase "$*" in *"session %s"*) exec sleep 20 ;; esac\nprintf "%%s\\n" "$*" >> "$SB/%s"\n' \
    "${SLOW:0:8}" "$log" > "$SB/$f"
done
export AUTODEV_ALERT_BUDGET=2 AUTODEV_ALERT_TIMEOUT=2
sweep
assert_eq "sweep 1: the slow seat spends the budget, nothing reaches Slack" "$(lines "$SB/slack.log")" 0
assert_contains "and the seats after it are skipped" "$(cat "$AUTODEV_HOME/logs/auto-handoff.log")" \
  "[$B] OVERSHOOT-SKIP"
sweep
assert_contains "sweep 2: the skipped seat B gets its Slack line" "$(cat "$SB/slack.log")" "session ${B:0:8}"
assert_contains "and seat C too" "$(cat "$SB/slack.log")" "session ${C:0:8}"
assert_contains "and B its lane line" "$(cat "$SB/lane.log")" "session ${B:0:8}"
assert_contains "and C its lane line" "$(cat "$SB/lane.log")" "session ${C:0:8}"
unset AUTODEV_ALERT_BUDGET AUTODEV_ALERT_TIMEOUT
sandbox_rm

finish
