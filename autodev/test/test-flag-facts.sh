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

# shellcheck disable=SC2015,SC2016,SC1091  # _pass always returns 0; MUTATE holds literal sed text; sourced from the sandbox
. "$(dirname "$0")/lib.sh"

export TZ=UTC AUTODEV_SETTLE=0 AUTODEV_POLL=1
ORIG_PATH="$PATH"
MUTATE=""   # V3: a sed script applied to the sandbox copy of bin/ by setup

# --- fake herdr ------------------------------------------------------------------
# $SB/herdr/panes      "pane_id session" rows, served by `pane list` and `pane get`
# $SB/herdr/down       present: every call fails (the API outage)
# $SB/herdr/get-allow  present: only this many more `pane get` calls succeed
# $SB/herdr/get-junk   present: every `pane get` exits 0 with a reply that is
#                      not JSON (the pane answers; its owner cannot be read)
# $SB/herdr/screen     served by `pane read`; keys sent are appended to typed
# $SB/herdr/fail-under-lock  holds a lock path: `pane get` fails while it exists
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
      [ -f "$H/get-junk" ] && { echo "herdr: partial reply"; exit 0; }
      if [ -f "$H/fail-under-lock" ]; then
        l=$(cat "$H/fail-under-lock"); { [ -e "$l" ] || [ -L "$l" ]; } && exit 1
      fi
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
  "pane read") [ -f "$H/screen" ] || exit 1; cat "$H/screen" ;;
  "pane run"|"pane send-text"|"pane send-keys") printf '%s\n' "$*" >> "$H/typed" ;;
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
clears() { local n; n=$(grep -c "CLEAR unreachable" "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null); echo "${n:-0}"; }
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

# --- rework 1: two review findings ------------------------------------------------
# RW-G1: the first `pane get` answers, the owner read fails, the screen reads
# succeed. A failed owner read still printed the locally registered owner (ours),
# and the presence recheck and the send boundary compared only what it printed:
# the recheck cleared the flag, the send boundary typed. "count" fails every
# `pane get` after the first; "junk" answers each with a reply that is no JSON,
# so the pane stays live while its owner cannot be read.
RW1_WANT="count[flag=same clears=0 typed=0] junk[flag=same clears=0 typed=0]"
rw1_read_fails() { # $1 count | junk
  case "$1" in
    count) echo 1 > "$SB/herdr/get-allow" ;;
    junk)  : > "$SB/herdr/get-junk" ;;
  esac
}
rw1_case() { # $1 count | junk
  local before same=changed
  live sid-a w0:p1
  printf 'claude\n' > "$STATE/sid-a.runtime"
  flag sid-a 'screen presence unproved: pane w0:p1 lacks a live bottom-most ⟨cc:sid-a⟩ before send'
  sed 's/⟨cc:55555555⟩/⟨cc:sid-a⟩/' "$SKILL_DIR/test/fixtures/panes/presence-clear.txt" > "$SB/herdr/screen"
  before=$(stat -c '%i %Y %s' "$STATE/sid-a.unreachable"; cat "$STATE/sid-a.unreachable")
  rw1_read_fails "$1"
  ( . "$BIN/mux-lib.sh"; mux_presence_flag_recheck sid-a ) >/dev/null 2>&1
  rw1_read_fails "$1"
  ( . "$BIN/mux-lib.sh"; mux_init sid-a && mux_send_line /compact ) >/dev/null 2>&1
  rw1_read_fails "$1"
  ( . "$BIN/mux-lib.sh"; mux_init sid-a && mux_send_key Escape ) >/dev/null 2>&1
  [ "$(stat -c '%i %Y %s' "$STATE/sid-a.unreachable" 2>/dev/null; cat "$STATE/sid-a.unreachable" 2>/dev/null)" = "$before" ] &&
    same=same
  printf '%s[flag=%s clears=%s typed=%s]' "$1" "$same" "$(clears)" "$(cat "$SB/herdr/typed" 2>/dev/null | wc -l)"
}
rw1() {
  local count
  setup; count=$(rw1_case count); sandbox_rm
  setup; printf '%s %s\n' "$count" "$(rw1_case junk)"; sandbox_rm
}

# RW-G2 / RW-G3: a dead session's flag clears, but a move into the archive fails:
# "dir" is an archive day folder that exists and rejects writes (RW-G2); "pane"
# and "socket" block one binding's move (RW-G3; "socket" fails after the pane
# binding has moved, so that move is undone). The flag stays in place
# byte-identical, both bindings stay, one CLEAR-SKIP line, no CLEAR line.
RW2_WANT="flag=same pane=same socket=same skips=1 clears=0 flags_cleared=0"
rw2_snap() { stat -c '%i %Y %s' "$STATE/sid-e.$1" 2>/dev/null; cat "$STATE/sid-e.$1" 2>/dev/null; }
rw2_same() { if [ "$(rw2_snap "$1")" = "$2" ]; then echo same; else echo changed; fi; }
rw2() { # $1 dir | pane | socket: what rejects the move
  local dir f0 p0 s0
  setup
  live sid-f w0:p5
  dead sid-e w0:p5 sid-f
  printf '/run/fake-herdr/herdr.sock\n' > "$STATE/sid-e.herdr-socket"
  touch -d '30 hours ago' "$STATE/sid-e.herdr-socket"
  dir="$AUTODEV_HOME/state-archive/$(date +%Y-%m-%d)"
  mkdir -p "$dir"
  case "$1" in
    dir)    chmod 500 "$dir" ;;
    pane)   mkdir -p "$dir/sid-e.herdr-pane/held" ;;
    socket) mkdir -p "$dir/sid-e.herdr-socket/held" ;;
  esac
  f0=$(rw2_snap unreachable); p0=$(rw2_snap herdr-pane); s0=$(rw2_snap herdr-socket)
  sweep
  chmod 700 "$dir"
  printf 'flag=%s pane=%s socket=%s skips=%s clears=%s %s\n' \
    "$(rw2_same unreachable "$f0")" "$(rw2_same herdr-pane "$p0")" "$(rw2_same herdr-socket "$s0")" \
    "$(grep -c '\[sid-e\] CLEAR-SKIP' "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null)" \
    "$(clears)" "$(summary | grep -o 'flags_cleared=[0-9]*')"
  sandbox_rm
}

# RW-G1 under the lock: before the cycle lock the pane reads as another
# session's; once the sweep holds the lock, the owner read fails. The re-check
# under the lock is then unknown, and the reload retry state stays.
RW1L_WANT="attempt=kept drops=0"
rw1_lock() { # $1 = control: herdr never fails, so the drop must happen
  local kept=gone
  setup
  live sid-o w0:p2
  printf 'pct=50 ts=1\n' > "$STATE/sid-x.ctx"; touch -d '1 minute ago' "$STATE/sid-x.ctx"
  printf 'w0:p2\n' > "$STATE/sid-x.herdr-pane"
  : > "$STATE/sid-x.reload-attempt"
  [ "${1:-}" = control ] || printf '%s\n' "$STATE/sid-x.cycle.lock" > "$SB/herdr/fail-under-lock"
  sweep
  [ -f "$STATE/sid-x.reload-attempt" ] && kept=kept
  printf 'attempt=%s drops=%s\n' "$kept" \
    "$(grep -c '\[sid-x\] DROP reload-pending' "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null)"
  sandbox_rm
}

echo "== RW-G1: a failed owner read clears no flag and sends nothing =="
assert_eq "RW-G1 verdict" "$(rw1)" "$RW1_WANT"
assert_eq "RW-G1 verdict (owner read fails under the cycle lock)" "$(rw1_lock)" "$RW1L_WANT"
assert_eq "RW-G1 control: the same sweep drops it when herdr answers" "$(rw1_lock control)" "attempt=gone drops=1"
echo "== RW-G2: an archive day folder that rejects writes: nothing counts as cleared =="
assert_eq "RW-G2 verdict" "$(rw2 dir)" "$RW2_WANT"
echo "== RW-G3: a binding move that fails: the same result =="
assert_eq "RW-G3 verdict (pane binding)" "$(rw2 pane)" "$RW2_WANT"
assert_eq "RW-G3 verdict (socket binding, after the pane binding moved)" "$(rw2 socket)" "$RW2_WANT"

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

echo "== V3 (rework): with each new check removed, its gate fails =="
MUTATE='s/^  o=\$(mux_pane_owner) || return 2$/  o=$(mux_pane_owner)/'
v=$(rw1)
[ "$v" != "$RW1_WANT" ] && _pass "RW-G1 fails when a failed owner read counts" || _fail "RW-G1 fails when a failed owner read counts" "$v"
MUTATE='s/owner_now=\$(mux_pane_owner) || owner_now=""$/owner_now=$(mux_pane_owner)/'
v=$(rw1_lock)
[ "$v" != "$RW1L_WANT" ] && _pass "RW-G1 under the lock fails when the re-check ignores a failed read" || _fail "RW-G1 under the lock fails when the re-check ignores a failed read" "$v"
MUTATE='s/^    if ! mv -f "\$held" "\$dir\/\$sid.unreachable" 2>\/dev\/null; then$/    mv -f "$held" "$dir\/$sid.unreachable" 2>\/dev\/null; if false; then/'
v=$(rw2 dir)
[ "$v" != "$RW2_WANT" ] && _pass "RW-G2 fails when a failed flag move is ignored" || _fail "RW-G2 fails when a failed flag move is ignored" "$v"
MUTATE='s/ || { failed=\$k; break; }$//'
v=$(rw2 pane)
[ "$v" != "$RW2_WANT" ] && _pass "RW-G3 fails when a failed binding move is ignored" || _fail "RW-G3 fails when a failed binding move is ignored" "$v"
MUTATE='s/^      for k in \$moved; do$/      for k in ; do/'
v=$(rw2 socket)
[ "$v" != "$RW2_WANT" ] && _pass "RW-G3 fails when a moved binding is not put back" || _fail "RW-G3 fails when a moved binding is not put back" "$v"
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
