#!/usr/bin/env bash
# I-903: an unreachable flag stands only while its facts hold.
#
#   1. During a herdr API outage every `pane get` failed, and the sweep flagged
#      each session "registered pane ... is not live": a failed read was taken
#      as a gone pane. Those flags later vanished with no log line.
#   2. "pane <id> ownership refused (owner: ...)" flags of dead sessions stood
#      for weeks: REAP never takes them, because another session's live pane
#      now holds their old pane id.
#
# Unknown (a failed herdr call or read) never sets and never clears a flag.
# Every clear writes one CLEAR line with its reason. A dead session's
# ownership-refused flag clears with the reason "session dead, pane reused".
#
# These run the REAL mux-lib.sh and sweep against a fake herdr. All ids, panes
# and owners are synthetic.

# shellcheck disable=SC2015,SC2016  # _pass always returns 0; MUTATE holds literal sed text
. "$(dirname "$0")/lib.sh"

export TZ=UTC AUTODEV_SETTLE=0 AUTODEV_POLL=1
ORIG_PATH="$PATH"
MUTATE=""   # V3: a sed script applied to the sandbox copy of bin/ by setup

# --- fake herdr ------------------------------------------------------------------
# $SB/herdr/panes      "pane_id session" rows, served by `pane list` and `pane get`
# $SB/herdr/down       present: every call fails (the API outage)
# $SB/herdr/get-allow  present: only this many more `pane get` calls succeed
setup() {
  sandbox_new
  if [ -n "$MUTATE" ]; then
    sed -i -e "$MUTATE" "$BIN/mux-lib.sh" "$BIN/auto-handoff-sweep.sh"
  fi
  stub_watcher   # no detached watcher may race the counts
  mkdir -p "$SB/herdr" "$SB/fakebin"
  : > "$SB/herdr/panes"
  cat > "$SB/fakebin/herdr" <<'STUB'
#!/usr/bin/env bash
H="$SB/herdr"
[ -f "$H/down" ] && { echo "herdr: too many open files" >&2; exit 1; }
case "${1:-} ${2:-}" in
  "pane get")
      if [ -f "$H/get-allow" ]; then
        n=$(cat "$H/get-allow"); [ "$n" -gt 0 ] || exit 1
        echo $(( n - 1 )) > "$H/get-allow"
      fi
      grep -q "^$3 " "$H/panes" || exit 1
      printf '{"result":{"pane":{"pane_id":"%s","agent_status":"idle","agent_session":{"value":"%s"}}}}\n' \
        "$3" "$(awk -v p="$3" '$1==p{print $2}' "$H/panes")" ;;
  "pane list")
      awk 'BEGIN{printf "{\"result\":{\"panes\":["} NF{printf "%s{\"pane_id\":\"%s\",\"agent_session\":{\"value\":\"%s\"}}", (n++?",":""), $1, $2} END{print "]}}"}' "$H/panes" ;;
  "tab get") printf '{"result":{"tab":{"label":"fixture"}}}\n' ;;
  *) echo "fake herdr: unhandled [$*]" >&2; exit 64 ;;
esac
STUB
  chmod +x "$SB/fakebin/herdr"
  export PATH="$SB/fakebin:$ORIG_PATH" MUX_HERDR="$SB/fakebin/herdr"
}
# home_at <dir>: move AUTODEV_HOME (and STATE) to <dir>, for the input-class runs.
home_at() {
  export AUTODEV_HOME="$1" STATE="$1/state"
  mkdir -p "$STATE" "$AUTODEV_HOME/logs" "$AUTODEV_HOME/handoffs"
}
pane() { printf '%s %s\n' "$1" "$2" >> "$SB/herdr/panes"; }   # $1 pane, $2 session label
# A session past its line (pct 50), so the sweep's loop reaches its pane check.
live() { session_new "$1" 50 "$2"; pane "$2" "$1"; }            # a live session in its own pane
flag() { printf '%s\n' "$2" > "$STATE/$1.unreachable"; touch -d '1 hour ago' "$STATE/$1.unreachable"; }
# dead <sid> <pane> <owner>: an old session bound to <pane>, flagged as refused
# by <owner>; ctx and binding 30 h old, no heartbeat.
dead() {
  printf '%s\n' "$2" > "$STATE/$1.herdr-pane"
  printf 'pct=40 ts=1\n' > "$STATE/$1.ctx"
  printf 'pane %s ownership refused (owner: %s)\n' "$2" "$3" > "$STATE/$1.unreachable"
  touch -d '30 hours ago' "$STATE/$1.herdr-pane" "$STATE/$1.ctx" "$STATE/$1.unreachable"
}
sweep() { timeout 60 bash "$BIN/auto-handoff-sweep.sh" </dev/null >"$SB/sweep.out" 2>&1; }
summary() { grep -o 'flags_set=[0-9]* flags_cleared=[0-9]* flags_present=[0-9]*' "$SB/sweep.out"; }
clears() { grep -c "CLEAR unreachable" "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null || true; }
clears_for() { grep -c "\[$1\] CLEAR unreachable${2:-}" "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null || true; }
has() { if [ -e "$STATE/$1.unreachable" ] || [ -L "$STATE/$1.unreachable" ]; then echo 1; else echo 0; fi; }

# --- the gates, each as one verdict line (V3 re-runs them on a mutated copy) ----
G1_WANT="down[flags_set=0 flags_cleared=0 flags_present=1 a=0 b=1 clears=0] up[flags_set=0 flags_cleared=1 flags_present=0 b=0 clears_b=1]"
g1() {
  setup
  live sid-a w1:p1
  live sid-b w1:p2
  flag sid-b 'registered pane w1:p2 is not live; no unique session match'
  : > "$SB/herdr/down"
  sweep
  local down
  down="down[$(summary) a=$(has sid-a) b=$(has sid-b) clears=$(clears)]"
  rm -f "$SB/herdr/down"
  sweep
  printf '%s up[%s b=%s clears_b=%s]\n' "$down" "$(summary)" "$(has sid-b)" "$(clears_for sid-b ': pane w1:p2 is live and ours')"
  sandbox_rm
}

G3_WANT="first[flags_set=0 flags_cleared=2 flags_present=0 e=0 g=0 lines_e=1 lines_g=1 binding=archived] second[flags_set=0 flags_cleared=0 flags_present=0 clears=2]"
g3() {
  setup
  live sid-f w1:p5
  dead sid-e w1:p5 sid-f
  dead sid-g w1:p5 sid-f
  rm -f "$STATE/sid-g.ctx"                # the first sign also holds with no ctx at all
  sweep
  local first day binding=kept
  day=$(date +%Y-%m-%d)
  [ ! -e "$STATE/sid-e.herdr-pane" ] && [ -f "$AUTODEV_HOME/state-archive/$day/sid-e.herdr-pane" ] &&
    [ -f "$AUTODEV_HOME/state-archive/$day/sid-e.unreachable" ] && binding=archived
  first="first[$(summary) e=$(has sid-e) g=$(has sid-g) lines_e=$(clears_for sid-e ': session dead, pane reused') lines_g=$(clears_for sid-g ': session dead, pane reused') binding=$binding]"
  sweep
  printf '%s second[%s clears=%s]\n' "$first" "$(summary)" "$(clears)"
  sandbox_rm
}

echo "== G1: a failing herdr sets no flag; a standing flag clears, logged, once herdr answers =="
assert_eq "G1 verdict" "$(g1)" "$G1_WANT"

echo "== G1b: a failed owner read sets no ownership flag =="
setup
session_new sid-c2 50 w1:p3
pane w1:p3 sid-other
printf 'sid-other\n' > "$STATE/.paneowner-herdr-w1_p3"
echo 1 > "$SB/herdr/get-allow"
sweep
assert_eq "an unproved owner on a failed read sets no flag" "$(has sid-c2)" "0"
assert_contains "flags_set=0" "$(summary)" "flags_set=0"
sandbox_rm

G2_WANT="d=1 d2=1 d2_text=not-live clears=0 flags_set=1 flags_cleared=0 flags_present=2"
g2() {
  setup
  pane w9:p9 sid-z
  session_new sid-d 50 w1:p4
  flag sid-d 'registered pane w1:p4 is not live; no unique session match'
  session_new sid-d2 50 w1:p40
  sweep
  local text=other
  case "$(cat "$STATE/sid-d2.unreachable" 2>/dev/null)" in 'registered pane w1:p40 is not live'*) text=not-live ;; esac
  printf 'd=%s d2=%s d2_text=%s clears=%s %s\n' "$(has sid-d)" "$(has sid-d2)" "$text" "$(clears)" "$(summary)"
  sandbox_rm
}

G4_WANT="h=1 i=1 clears=0 binding=kept"
g4() {
  setup
  live sid-j w1:p6
  live sid-k w1:p7
  session_new sid-h 50 w1:p6; printf 'sid-j\n' > "$STATE/.paneowner-herdr-w1_p6"
  flag sid-h 'pane w1:p6 ownership refused (owner: sid-j)'
  dead sid-i w1:p7 sid-k
  : > "$STATE/sid-i.heartbeat"            # stale ctx, fresh heartbeat: alive
  sweep
  local binding=gone
  [ -f "$STATE/sid-i.herdr-pane" ] && binding=kept
  printf 'h=%s i=%s clears=%s binding=%s\n' "$(has sid-h)" "$(has sid-i)" "$(clears)" "$binding"
  sandbox_rm
}

# Two failures: the API down for the whole sweep, and herdr failing mid-sweep
# (one `pane get` answers, the owner read after it fails).
G5_WANT="down[e=1 b=1 clears=0 flags_cleared=0 binding=kept] mid[c=1 clears=0 flags_cleared=0]"
g5() {
  setup
  live sid-f w1:p5
  dead sid-e w1:p5 sid-f
  live sid-b w1:p2
  flag sid-b 'registered pane w1:p2 is not live; no unique session match'
  : > "$SB/herdr/down"
  sweep
  local binding=gone down
  [ -f "$STATE/sid-e.herdr-pane" ] && binding=kept
  down="down[e=$(has sid-e) b=$(has sid-b) clears=$(clears) $(summary | grep -o 'flags_cleared=[0-9]*') binding=$binding]"
  sandbox_rm
  setup
  live sid-c w1:p3
  flag sid-c 'registered pane w1:p3 is not live; no unique session match'
  echo 1 > "$SB/herdr/get-allow"
  sweep
  printf '%s mid[c=%s clears=%s %s]\n' "$down" "$(has sid-c)" "$(clears)" "$(summary | grep -o 'flags_cleared=[0-9]*')"
  sandbox_rm
}

echo "== G2: herdr answers and no pane has the session: the flag stays, as today =="
assert_eq "G2 verdict" "$(g2)" "$G2_WANT"

echo "== G3: a dead session's ownership-refused flag clears in one sweep, with one line =="
assert_eq "G3 verdict" "$(g3)" "$G3_WANT"

echo "== G4: a live session whose pane another session holds stays flagged =="
assert_eq "G4 verdict" "$(g4)" "$G4_WANT"

echo "== G5: herdr fails during the sweep: nothing clears, of either kind =="
assert_eq "G5 verdict" "$(g5)" "$G5_WANT"

echo "== V3: with the new clear paths removed, G1 and G3 fail =="
MUTATE='/mux_clear_unreachable "\$sid" "pane \$PANE is live and ours"/d'
v=$(g1)
assert_not_contains "G1 fails without the logged reachable clear" "$v" "clears_b=1"
MUTATE='/^clear_dead_owner_flags$/d'
v=$(g3)
assert_not_contains "G3 fails without the dead-session clear" "$v" "lines_e=1"
[ "$v" != "$G3_WANT" ] && _pass "G3 verdict differs" || _fail "G3 verdict differs" "$v"

echo "== the stay-gates are not vacuous: each fails when its guard is removed =="
# G2 and G4 hold on 76706c8 too (it never cleared these flags); these show
# they catch a clear path that ignores the facts.
MUTATE='s/^_mux_pane_gone_proved(){$/_mux_pane_gone_proved(){ return 1/'
v=$(g2)
[ "$v" != "$G2_WANT" ] && _pass "G2 fails when a gone pane is taken as unknown" || _fail "G2 fails when a gone pane is taken as unknown" "$v"
MUTATE='s/^session_quiet(){ .*/session_quiet(){ return 0; }/'
v=$(g4)
[ "$v" != "$G4_WANT" ] && _pass "G4 fails when liveness is not checked" || _fail "G4 fails when liveness is not checked" "$v"
MUTATE='s/^  \[ "\${PANES_PUBLISHED:-0}" = 1 \]$/  true/'
v=$(g5)
[ "$v" != "$G5_WANT" ] && _pass "G5 fails when a failed listing counts as an answer" || _fail "G5 fails when a failed listing counts as an answer" "$v"
MUTATE=""

echo "== input classes =="
# 1-3: a dangling symlink, a symlink loop and a symlink to a directory as flags,
# and a dangling symlink as a dead session's ctx: skipped, never followed.
setup
live sid-f w1:p5
dead sid-e w1:p5 sid-f
ln -s "$SB/nowhere" "$STATE/sid-l1.unreachable"
ln -s "$STATE/sid-l2.unreachable" "$STATE/sid-l2.unreachable"
ln -s "$SB" "$STATE/sid-l3.unreachable"
dead sid-m w1:p5 sid-f; rm -f "$STATE/sid-m.ctx"; ln -s "$SB/nowhere" "$STATE/sid-m.ctx"
sweep
assert_contains "the sweep completes" "$(cat "$SB/sweep.out")" "SWEEP-SUMMARY"
assert_eq "the real dead flag clears" "$(has sid-e)" "0"
for s in sid-l1 sid-l2 sid-l3; do
  [ -L "$STATE/$s.unreachable" ] && _pass "symlink flag $s left alone" || _fail "symlink flag $s left alone" "gone"
done
assert_eq "a dangling-symlink ctx is not proof of death: the flag stays" "$(has sid-m)" "1"
sandbox_rm
# 4-6: AUTODEV_HOME starting with an unexpanded ~, relative, and with spaces
# and quotes.
for form in tilde relative spaces; do
  setup
  # shellcheck disable=SC2088  # the unexpanded ~ is the input under test
  case "$form" in
    tilde)    home='~/agents' ;;
    relative) home='rel dir/agents' ;;
    spaces)   home="$SB/dir with 'q' \"dq\"/agents" ;;
  esac
  v=$( cd "$SB" || exit 1
        home_at "$home"
        live sid-f w1:p5
        dead sid-e w1:p5 sid-f
        sweep
        printf 'flag=%s lines=%s' "$(has sid-e)" "$(clears_for sid-e ': session dead, pane reused')" )
  assert_eq "[$form] AUTODEV_HOME: the dead flag clears, with one line" "$v" "flag=0 lines=1"
  sandbox_rm
done
# 7: the archive's parent cannot be read or written: the flag stays, one line says why.
setup
live sid-f w1:p5
dead sid-e w1:p5 sid-f
mkdir -p "$AUTODEV_HOME/state-archive"; chmod 000 "$AUTODEV_HOME/state-archive"
sweep
chmod 700 "$AUTODEV_HOME/state-archive"
assert_eq "unwritable archive: the flag stays" "$(has sid-e)" "1"
assert_contains "and the skip is logged" "$(cat "$AUTODEV_HOME/logs/auto-handoff.log")" "CLEAR-SKIP cannot create"
assert_file "the binding stays" "$STATE/sid-e.herdr-pane"
sandbox_rm
# 8: no flag at all: the glob matches nothing.
setup
live sid-f w1:p5
sweep
assert_contains "no flags: an empty summary" "$(summary)" "flags_set=0 flags_cleared=0 flags_present=0"
assert_eq "and no CLEAR line" "$(clears)" "0"
sandbox_rm

finish
