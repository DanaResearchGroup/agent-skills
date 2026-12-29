#!/usr/bin/env bash
# I-1090: the reload after a compaction lands in the same cycle when the only
# thing the send guard saw was the pane redrawing, and a completed turn retires
# a refused reload only when the compaction's SessionStart hook gave that turn
# the same handoff.
#
# The fake herdr shows one screen file. The guard's quiet wait runs on the fake
# clock (MUX_SLEEP); here each of its calls after /compact also takes the next
# step of a script: swap the screen (a redraw, or text typed in the
# composer), start a turn, or file a handoff request. So the screen changes
# exactly between the guard's two reads, as a redraw does on a real pane.

. "$(dirname "$0")/lib.sh"

SID=12121212-1212-1212-1212-121212121212
export SID
FX="$SKILL_DIR/test/fixtures"
ORIG_PATH="$PATH"

setup() {
  sandbox_new
  mkdir -p "$SB/herdr" "$SB/fakebin"
  printf 'idle\n' > "$SB/herdr/status"
  printf '%s\n' "$SID" > "$SB/herdr/owner"
  cp "$FX/panes/idle-prompt.txt" "$SB/herdr/pre.txt"
  # The redraw after /compact: the status row drops to the compacted size.
  sed 's/184.0k (18.0%)/22.0k (2.0%)/' "$FX/panes/idle-prompt.txt" > "$SB/herdr/redrawn.txt"
  # A person's unsent text in the composer of the redrawn pane.
  sed 's/^❯ *$/❯ half a sentence the owner has not sent yet/' "$SB/herdr/redrawn.txt" > "$SB/herdr/typed.txt"
  cp "$SB/herdr/pre.txt" "$SB/herdr/screen.txt"
  : > "$SB/typed.log"
  : > "$SB/herdr/script"
  cat > "$SB/fakebin/herdr" <<'STUB'
#!/usr/bin/env bash
H="$SB/herdr"
case "${1:-} ${2:-}" in
  "pane get")
      printf '{"id":"cli:pane:get","result":{"pane":{"pane_id":"%s","agent_status":"%s","agent_session":{"value":"%s"},"scroll":{"max_offset_from_bottom":0,"offset_from_bottom":0,"viewport_rows":128}},"type":"pane_info"}}\n' \
        "$3" "$(cat "$H/status")" "$(cat "$H/owner")" ;;
  "pane read")
      # A slow pane takes real seconds to read (the deadline tests).
      [ -f "$H/read-delay" ] && /bin/sleep "$(cat "$H/read-delay")"
      # A flickering pane shows a new status row on every read.
      if [ -f "$H/flicker" ]; then
        n=$(( $(cat "$H/flicker") + 1 )); echo "$n" > "$H/flicker"
        sed "s/22.0k (2.0%)/$(( 10 + n % 89 )).0k (2.0%)/" "$H/redrawn.txt"
      else
        cat "$H/screen.txt"
      fi ;;
  "pane run")
      printf 'RUN %s\n' "$4" >> "$SB/typed.log"
      date +%s >> "$SB/run-times"
      if [ "$4" = /compact ]; then
        # The real SessionStart hook runs at the compaction, a second on so
        # its stamp is newer than the watcher's send.
        sleep 1.1
        if [ ! -f "$SB/no-hook" ]; then
          printf '{"session_id":"%s"}' "$SID" | bash "$SB/bin/sessionstart-compact.sh" > "$SB/hook.out"
        else
          printf '%s\n' "$(date +%s)" > "$STATE/$SID.compacted"
        fi
        : > "$H/postcompact"
      fi ;;
  "tab get"|"tab rename") exit 1 ;;
  *) echo "fake herdr: unhandled [$*]" >&2; exit 64 ;;
esac
STUB
  # The guard's quiet wait: record it, and after /compact play the script.
  cat > "$SB/fake-sleep" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SB/mux-sleeps"
H="$SB/herdr"
[ -f "$H/postcompact" ] || exit 0
step=$(head -n 1 "$H/script")
sed -i '1d' "$H/script"
# The deadline tests give the quiet wait real seconds, and note when each ends.
[ -f "$H/quiet-real" ] && /bin/sleep "$(cat "$H/quiet-real")"
date +%s >> "$SB/quiet-ends"
case "$step" in
  screen:*) cp "$H/${step#screen:}.txt" "$H/screen.txt" ;;
  slow:*)   cp "$H/${step#slow:}.txt" "$H/screen.txt"; echo 2 > "$H/read-delay" ;;
  turn)     printf 'working\n' > "$H/status" ;;
  flicker)  echo 0 > "$H/flicker" ;;
  request)  # the pane redraws and the session files a handoff request
            cp "$H/redrawn.txt" "$H/screen.txt"
            : > "$STATE/$SID.handoff-request"
            touch -d "@$(( $(date +%s) + 2 ))" "$STATE/$SID.handoff-request" ;;
esac
STUB
  chmod +x "$SB/fakebin/herdr" "$SB/fake-sleep"
  export PATH="$SB/fakebin:$ORIG_PATH" MUX_HERDR="$SB/fakebin/herdr"
  export AUTODEV_SETTLE=0 AUTODEV_POLL=0.01 AUTODEV_PRECHECK=1 \
         AUTODEV_WAIT_IDLE=1 AUTODEV_WAIT_COMPACT=5 AUTODEV_COMPACT_POLL=0.05 \
         AUTODEV_RELOAD_REDRAW_GAP=0 AUTODEV_RELOAD_SETTLE_GAP=0 \
         AUTODEV_PAGE_CMD="$SB/no-send"
  session_new "$SID" 15 "w1:p7G"
  handoff_pointer "$SID"
  printf '%s\n' "$(( $(date +%s) - 600 ))" > "$STATE/$SID.idle"
  touch -d '10 minutes ago' "$STATE/$SID.idle"
  arm
}

script() { printf '%s\n' "$@" > "$SB/herdr/script"; }
assert_true()  { local m=$1; shift; if eval "$*"; then _pass "$m"; else _fail "$m" "expected true: $*"; fi; }
assert_false() { local m=$1; shift; if eval "$*"; then _fail "$m" "expected false: $*"; else _pass "$m"; fi; }
LOG() { cat "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null; }
reload_line() { printf 'Read the handoff at "%s" and continue execution from where it leaves off.' "$(cat "$AUTODEV_HOME/handoffs/.latest.$SID")"; }
cycle() { : > "$STATE/$SID.compact-request"; bash "$BIN/auto-handoff-watch.sh" "$SID" >"$SB/watch.out" 2>&1; }
sweep() { bash "$BIN/auto-handoff-sweep.sh" >"$SB/sweep.out" 2>&1; }
wait_log() {
  local needle=$1 end=$(( $(date +%s) + 15 ))
  until LOG | grep -Fq "$needle"; do
    if [ "$(date +%s)" -ge "$end" ]; then
      _fail "wait for log [$needle]" "timed out after 15s; watcher path was not observed"
      return 1
    fi
    sleep 0.05
  done
}
reload_typed() { grep -Fxc "RUN $(reload_line)" "$SB/typed.log"; }
refusals() { LOG | grep -c 'mux: refused: pane w1:p7G composer is not clear and quiet (changed)'; }

echo "== a redraw just after the compaction: the reload lands in this cycle =="
setup
script screen:redrawn
cycle
assert_eq "the reload was typed once, by this cycle" "$(reload_typed)" 1
assert_contains "the redraw refusal is named" "$(LOG)" "RELOAD refused as a redraw (why=changed)"
assert_contains "the reload landed in-cycle" "$(LOG)" "RELOAD sent in-cycle after 1 redraw tries"
assert_not_contains "nothing is left for the sweep" "$(LOG)" "retry next sweep"
assert_no_file "no reload-pending marker is left" "$STATE/$SID.reload-pending"
assert_contains "the cycle completed" "$(LOG)" "CYCLE COMPLETE (compact-requested, dry=0)"
assert_eq "the guard refused exactly once" "$(refusals)" 1
sandbox_rm

echo "== text typed in the composer still refuses, inside the window =="
setup
script screen:typed
cycle
assert_eq "no reload was typed over the text" "$(reload_typed)" 0
assert_contains "the refusal is typed text" "$(LOG)" "send guard refused why=text"
assert_not_contains "typed text is not retried as a redraw" "$(LOG)" "RELOAD refused as a redraw"
assert_contains "the reload is left for the sweep" "$(LOG)" "retry next sweep"
assert_eq "the marker keeps the reload" "$(cat "$STATE/$SID.reload-pending" 2>/dev/null)" "$(reload_line)"
sandbox_rm

echo "== text typed during the redraw retry refuses too =="
setup
script screen:redrawn screen:typed
cycle
assert_eq "no reload was typed over the text" "$(reload_typed)" 0
assert_contains "the first refusal was a redraw" "$(LOG)" "RELOAD refused as a redraw"
assert_contains "the retry stopped at the typed text" "$(LOG)" "send guard refused why=text"
assert_eq "the marker keeps the reload" "$(cat "$STATE/$SID.reload-pending" 2>/dev/null)" "$(reload_line)"
sandbox_rm

echo "== a turn started in the quiet wait is not a redraw =="
setup
script turn
cycle
assert_eq "no reload was typed into the running turn" "$(reload_typed)" 0
assert_contains "the refusal is turn-started" "$(LOG)" "send guard refused why=turn-started"
assert_not_contains "a started turn is not retried here" "$(LOG)" "RELOAD refused as a redraw"
assert_file "the marker keeps the reload" "$STATE/$SID.reload-pending"
sandbox_rm

echo "== a pane that keeps redrawing: the retry gives up at its limit =="
setup
export AUTODEV_RELOAD_REDRAW_TRIES=6
steps=(); for _ in 1 2 3 4 5 6 7 8 9 10; do steps+=(screen:redrawn screen:pre); done
script "${steps[@]}"
start=$(date +%s)
cycle
took=$(( $(date +%s) - start ))
assert_eq "no reload was typed" "$(reload_typed)" 0
assert_eq "the first send and six retries were each refused" "$(refusals)" 7
assert_contains "the retry names its limit" "$(LOG)" "RELOAD redraw retry gave up after 6 tries"
assert_contains "the reload is left for the sweep" "$(LOG)" "(redraw retry exhausted)): send guard refused why=changed"
assert_eq "the marker keeps the reload" "$(cat "$STATE/$SID.reload-pending" 2>/dev/null)" "$(reload_line)"
assert_true "the cycle ended in bounded time (${took}s)" "[ $took -lt 15 ]"
unset AUTODEV_RELOAD_REDRAW_TRIES
# The sweep path is unchanged: once the pane holds still, a sweep sends it.
: > "$SB/herdr/script"
sweep
wait_log "RELOAD retry sent"
assert_eq "the sweep typed the kept reload" "$(reload_typed)" 1
assert_no_file "the sweep cleared the marker" "$STATE/$SID.reload-pending"
sandbox_rm

# --- the retry's deadline bounds the send, not just the start (r1) -----------
# The guard's quiet wait comes before the keys, so a try that starts just inside
# the deadline used to send well past it. Here the quiet wait and the reads take
# real seconds (RELOAD_SEND_WAIT says how long the quiet wait is), and the first
# refusal ends at the first entry of quiet-ends.
deadline_env() { # $1 = span, $2 = gap, $3 = settle gap, $4 = send wait (= the real quiet wait)
  export AUTODEV_RELOAD_REDRAW_SPAN=$1 AUTODEV_RELOAD_REDRAW_GAP=$2 \
         AUTODEV_RELOAD_SETTLE_GAP=$3 AUTODEV_RELOAD_SEND_WAIT=$4
  printf '%s\n' "$4" > "$SB/herdr/quiet-real"
}
deadline_unset() {
  unset AUTODEV_RELOAD_REDRAW_SPAN AUTODEV_RELOAD_SEND_WAIT
  export AUTODEV_RELOAD_REDRAW_GAP=0 AUTODEV_RELOAD_SETTLE_GAP=0
}
refused_at() { head -n 1 "$SB/quiet-ends"; }
last_run_at() { tail -n 1 "$SB/run-times"; }

echo "== a try whose send would land past the deadline does not start =="
# span 4 s: gap 2 + settle 1 + quiet wait 3 = 6 s, so no try fits.
setup
deadline_env 4 2 1 3
script screen:redrawn
cycle
assert_contains "the first send was refused as a redraw" "$(LOG)" "RELOAD refused as a redraw (why=changed)"
assert_eq "no reload was typed past the deadline" "$(reload_typed)" 0
assert_contains "no try started, and the stop names the deadline" "$(LOG)" \
  "RELOAD redraw retry gave up at the deadline after 0 tries"
assert_contains "the reload is left for the sweep" "$(LOG)" "(redraw retry exhausted)): send guard refused why=changed"
assert_eq "the marker keeps the reload" "$(cat "$STATE/$SID.reload-pending" 2>/dev/null)" "$(reload_line)"
deadline_unset
sandbox_rm

echo "== a try that started in time but ran long does not send =="
# span 6 s: gap 1 + settle 1 + quiet wait 2 = 4 s fits at the start, but each
# screen read now takes 2 s, so the settle check ends near the deadline and the
# check just before the send stops it.
setup
deadline_env 6 1 1 2
script slow:redrawn
cycle
assert_eq "no reload was typed past the deadline" "$(reload_typed)" 0
assert_contains "the try started" "$(LOG)" \
  "RELOAD redraw try 1/6: pane settled, but a send now would land past the 6s deadline — not sending"
assert_not_contains "it never reached the send" "$(LOG)" "pane settled, sending"
assert_contains "the gave-up line names the deadline" "$(LOG)" \
  "RELOAD redraw retry gave up at the deadline after 1 tries"
assert_eq "the marker keeps the reload" "$(cat "$STATE/$SID.reload-pending" 2>/dev/null)" "$(reload_line)"
deadline_unset
sandbox_rm

echo "== a try that fits sends, and its keys land inside the deadline =="
setup
deadline_env 8 1 1 2
script screen:redrawn
cycle
assert_eq "the reload was typed once" "$(reload_typed)" 1
assert_contains "it landed in-cycle" "$(LOG)" "RELOAD sent in-cycle after 1 redraw tries"
lag=$(( $(last_run_at) - $(refused_at) ))
assert_true "its keys landed within 8 s of the refusal (${lag}s)" "[ $lag -le 8 ]"
assert_no_file "no reload-pending marker is left" "$STATE/$SID.reload-pending"
deadline_unset
sandbox_rm

# --- the guard refuses past the deadline, just before the keys (r2) ----------
# The checks above budget only the sleeps. Here each screen read takes 1 s, so
# the guard's own reads carry a send that passed them past the deadline (span
# 8 s, quiet wait 2 s: the keys used to land 2 s late). The guard takes the
# deadline and refuses after its quiet wait. refused_at is the watcher's own
# log stamp of the first refusal, taken just after it set the deadline.
log_epoch() { # $1 = text in the log line; prints the line's stamp as epoch seconds
  local d t
  read -r d t _ < <(LOG | grep -F -m 1 "$1")
  date -d "${d//./-} ${t//./:}" +%s
}
slow_case() { # $1 = span
  setup
  deadline_env "$1" 0 0 2
  script slow:redrawn
  # shellcheck disable=SC2016  # $H is text in the stub, not this shell's
  sed -i 's/echo 2 > "$H\/read-delay"/echo 1 > "$H\/read-delay"/' "$SB/fake-sleep"
  cycle
  refused=$(log_epoch "RELOAD refused as a redraw")
}
echo "== a slow guard past the deadline sends nothing (span 8, reads 1 s) =="
slow_case 8
lag=$(( $(last_run_at) - refused ))
assert_true "no keys landed past the 8 s span (last keys $lag s from the refusal)" "[ $lag -le 8 ]"
assert_eq "no reload was typed" "$(reload_typed)" 0
assert_contains "the guard named the deadline" "$(LOG)" \
  "mux: refused: pane w1:p7G deadline passed during the send guard; not sending"
assert_contains "the retry logged its own line" "$(LOG)" \
  "RELOAD redraw try 1/6: deadline passed during the send guard; not sending"
assert_contains "the gave-up line names the deadline" "$(LOG)" \
  "RELOAD redraw retry gave up at the deadline after 1 tries"
assert_contains "the reload is left for the sweep, as a redraw" "$(LOG)" \
  "(redraw retry exhausted)): send guard refused why=changed"
assert_eq "the marker keeps the reload" "$(cat "$STATE/$SID.reload-pending" 2>/dev/null)" "$(reload_line)"
deadline_unset
sandbox_rm

echo "== a slow guard still in time sends (span 12, reads 1 s) =="
slow_case 12
lag=$(( $(last_run_at) - refused ))
assert_eq "the reload was typed once" "$(reload_typed)" 1
assert_contains "it landed in-cycle" "$(LOG)" "RELOAD sent in-cycle after 1 redraw tries"
assert_true "its keys landed within the 12 s span ($lag s)" "[ $lag -le 12 ]"
assert_not_contains "the guard did not refuse on the deadline" "$(LOG)" "deadline passed during the send guard"
assert_no_file "no reload-pending marker is left" "$STATE/$SID.reload-pending"
deadline_unset
sandbox_rm

echo "== fractional retry knobs do not abort the watcher mid-cycle =="
# Shell arithmetic on 5.5 is a syntax error that kills the watcher after the
# compaction, with the reload neither sent nor saved. Each knob is cut to whole
# seconds (and a non-number takes its default) before any arithmetic.
setup
export AUTODEV_RELOAD_REDRAW_SPAN=5.5 AUTODEV_RELOAD_REDRAW_GAP=0.5 \
       AUTODEV_RELOAD_SETTLE_GAP=0.5 AUTODEV_RELOAD_SEND_WAIT=0.9 AUTODEV_RELOAD_REDRAW_TRIES=x
script screen:redrawn
cycle
assert_eq "the reload was typed once" "$(reload_typed)" 1
assert_contains "it landed in-cycle" "$(LOG)" "RELOAD sent in-cycle after 1 redraw tries"
assert_contains "the span read as 5 whole seconds, tries as the default 6" "$(LOG)" "(up to 6 tries over 5s)"
assert_not_contains "no arithmetic error" "$(cat "$SB/watch.out")" "arithmetic"
unset AUTODEV_RELOAD_REDRAW_TRIES
deadline_unset
sandbox_rm

echo "== a pane that never settles: no send, give up, sweep later =="
setup
script flicker
cycle
assert_eq "no reload was typed" "$(reload_typed)" 0
assert_contains "an unsettled pane is not sent to" "$(LOG)" "RELOAD redraw try 6/6: pane not settled (status=idle)"
assert_eq "only the first send reached the guard" "$(refusals)" 1
assert_contains "the retry gives up" "$(LOG)" "RELOAD redraw retry gave up after 6 tries"
assert_file "the marker keeps the reload" "$STATE/$SID.reload-pending"
sandbox_rm

echo "== a handoff request filed during the wait: re-checked under the lock =="
# The request comes in during the guard's first quiet wait, as the pane redraws:
# the first refusal is a redraw, and the retry must see the request first.
setup
script request
cycle
assert_eq "no reload was typed" "$(reload_typed)" 0
assert_contains "the newer request retires the reload in-cycle" "$(LOG)" \
  "DROP reload-pending: a newer handoff request superseded it (in-cycle redraw retry)"
assert_no_file "the marker is gone" "$STATE/$SID.reload-pending"
assert_file "the new handoff request stays for its own cycle" "$STATE/$SID.handoff-request"
sandbox_rm

echo "== a completed turn that was not the reload keeps the marker (no hook record) =="
# The d79f2c78 shape: a turn starts in the guard's quiet wait (a scheduled
# task), the reload is refused as turn-started, and that turn completes.
setup
: > "$SB/no-hook"
script turn
cycle
assert_contains "the reload was refused as turn-started" "$(LOG)" "why=turn-started"
assert_file "the refused reload is saved" "$STATE/$SID.reload-pending"
printf 'idle\n' > "$SB/herdr/status"
touch -d "@$(( $(date +%s) + 2 ))" "$STATE/$SID.idle"
sweep
wait_log "RELOAD retry sent"
assert_not_contains "no proof, no drop" "$(LOG)" "DROP reload-pending: superseded by completed-turn"
assert_eq "the reload was typed after the other turn" "$(reload_typed)" 1
sandbox_rm

echo "== the same turn with the hook's record: the proof retires it =="
setup
script turn
cycle
assert_contains "the reload was refused as turn-started" "$(LOG)" "why=turn-started"
assert_eq "the real hook recorded the handoff it injected" \
  "$(cat "$STATE/$SID.compact-handoff")" "$(cat "$AUTODEV_HOME/handoffs/.latest.$SID")"
assert_contains "the hook's context names that same handoff" "$(cat "$SB/hook.out")" \
  "continue execution from where it leaves off: $(cat "$AUTODEV_HOME/handoffs/.latest.$SID")"
printf 'idle\n' > "$SB/herdr/status"
touch -d "@$(( $(date +%s) + 2 ))" "$STATE/$SID.idle"
sweep
wait_log "DROP reload-pending: superseded by completed-turn"
assert_eq "the reload is not typed twice" "$(reload_typed)" 0
assert_no_file "the marker is retired" "$STATE/$SID.reload-pending"
sandbox_rm

echo "== a record of another handoff proves nothing =="
setup
script turn
cycle
printf '%s\n' "$AUTODEV_HOME/handoffs/some other handoff.md" > "$STATE/$SID.compact-handoff"
printf 'idle\n' > "$SB/herdr/status"
touch -d "@$(( $(date +%s) + 2 ))" "$STATE/$SID.idle"
sweep
wait_log "RELOAD retry sent"
assert_eq "the reload was typed" "$(reload_typed)" 1
sandbox_rm

echo "== a record older than the compaction proves nothing =="
setup
script turn
cycle
touch -d '1 hour ago' "$STATE/$SID.compact-handoff"
printf 'idle\n' > "$SB/herdr/status"
touch -d "@$(( $(date +%s) + 2 ))" "$STATE/$SID.idle"
sweep
wait_log "RELOAD retry sent"
assert_eq "the reload was typed" "$(reload_typed)" 1
sandbox_rm

# --- a turn that ended before the proof record does not retire it (r2) -------
# The hook stamps .compacted, then writes .compact-handoff; the watcher can save
# the marker between the two writes. A turn that ended in that gap (its .idle
# newer than the marker, older than the record) never got the handoff.
echo "== a turn that ended before the hook's proof record keeps the marker =="
# shellcheck disable=SC1091  # the lib under test, sourced by its runtime path
RLIB() { ( . "$SKILL_DIR/bin/request-lib.sh"; "$@" ); }
retire() { # $1 = state dir, [$2 = sid]; prints the reason, or KEPT
  RLIB reload_marker_retire_reason "$1" "$1/handoffs" "${2:-$SID}" "$1/${2:-$SID}.reload-pending" || echo KEPT
}
timeline() { # $1 = state dir, $2 = idle epoch, [$3 = sid]; comp 1000, marker 1000.5, record 1001
  local d=$1 sid=${3:-$SID} hf="$1/handoffs/h.md" f
  mkdir -p "$d/handoffs"; : > "$hf"
  for f in reload-pending compacted compact-handoff idle; do rm -f "$d/$sid.$f"; done
  RLIB reload_line_for "$hf" > "$d/$sid.reload-pending"; printf '\n' >> "$d/$sid.reload-pending"
  : > "$d/$sid.compacted"; touch -d '@1000' "$d/$sid.compacted"
  touch -d '@1000.5' "$d/$sid.reload-pending"
  printf '%s\n' "$hf" > "$d/$sid.compact-handoff"; touch -d '@1001' "$d/$sid.compact-handoff"
  : > "$d/$sid.idle"; touch -d "@$2" "$d/$sid.idle"
}
sandbox_new
T="$SB/race"
timeline "$T" 1000.8
assert_eq "idle 1000.8 (after the marker, before the record): kept" "$(retire "$T")" KEPT
timeline "$T" 1002
assert_eq "control: idle after the record retires it" "$(retire "$T")" completed-turn
# The same order across the path forms the state dir and its files can take.
T="$SB/a dir with 'quotes' and \"dq\""
timeline "$T" 1000.8
assert_eq "spaces/quotes: idle before the record kept" "$(retire "$T")" KEPT
timeline "$T" 1002
assert_eq "spaces/quotes: idle after the record retires" "$(retire "$T")" completed-turn
T="$SB/race"
# Each form is checked against a timeline that retires without it (the control).
timeline "$T" 1002; rm -f "$T/$SID.compact-handoff"; ln -s "$SB/nowhere" "$T/$SID.compact-handoff"
assert_eq "dangling-symlink record: kept" "$(retire "$T")" KEPT
rm -f "$T/$SID.compact-handoff"; ln -s "$T/$SID.compact-handoff" "$T/$SID.compact-handoff"
assert_eq "symlink-loop record: kept" "$(retire "$T")" KEPT
rm -f "$T/$SID.compact-handoff"; mkdir -p "$SB/rdir"; ln -s "$SB/rdir" "$T/$SID.compact-handoff"
assert_eq "symlink-to-directory record: kept" "$(retire "$T")" KEPT
timeline "$T" 1002; rm -f "$T/$SID.idle"; ln -s "$SB/nowhere" "$T/$SID.idle"
assert_eq "dangling-symlink idle: kept" "$(retire "$T")" KEPT
rm -f "$T/$SID.idle"; mkdir -p "$SB/idir"; touch -d '@1002' "$SB/idir"; ln -s "$SB/idir" "$T/$SID.idle"
assert_eq "symlink-to-directory idle: kept" "$(retire "$T")" KEPT
timeline "$T" 1002
# shellcheck disable=SC2088  # the ~ must stay unexpanded: that is the input form
assert_eq "unexpanded ~ state dir: nothing found, kept" "$(retire '~/no-such-autodev-state')" KEPT
( cd "$SB" && timeline race-rel 1000.8 && retire race-rel ) > "$SB/rel.out"
assert_eq "relative state dir: idle before the record kept" "$(cat "$SB/rel.out")" KEPT
( cd "$SB" && timeline race-rel 1002 && retire race-rel ) > "$SB/rel.out"
assert_eq "relative state dir: idle after the record retires" "$(cat "$SB/rel.out")" completed-turn
timeline "$SB/locked/state" 1002
chmod 000 "$SB/locked"
if [ -r "$SB/locked" ]; then
  _pass "unreadable parent: skipped (running as a user that reads mode 000)"
else
  assert_eq "unreadable parent: kept" "$(retire "$SB/locked/state")" KEPT
fi
chmod 755 "$SB/locked"
T="$SB/glob"
timeline "$T" 1000.8 'nomatch-*'
assert_eq "glob sid, idle before the record: kept" "$(retire "$T" 'nomatch-*')" KEPT
timeline "$T" 1002 'nomatch-*'
assert_eq "glob sid, idle after the record: retires" "$(retire "$T" 'nomatch-*')" completed-turn
sandbox_rm

# --- the reader and the hook against path forms ------------------------------
echo "== reload_handoff_delivered and the hook: path forms =="
LIB() { ( . "$SKILL_DIR/bin/request-lib.sh"; "$@" ); }
hook() { # $1 = sid; runs the real hook from the current directory
  printf '{"session_id":"%s"}' "$1" | bash "$SKILL_DIR/bin/sessionstart-compact.sh"
}
delivered() { LIB reload_handoff_delivered "$STATE" "$SID" "$STATE/$SID.reload-pending"; }
marker_for() { # $1 = handoff path, or empty for the fail-closed line
  if [ -n "$1" ]; then LIB reload_line_for "$1"; else LIB reload_line_none "$AUTODEV_HOME/handoffs"; fi \
    > "$STATE/$SID.reload-pending"
  printf '\n' >> "$STATE/$SID.reload-pending"
}

sandbox_new
# Spaces and quotes in the handoff's name survive the hook and the reader.
hf="$AUTODEV_HOME/handoffs/2026.12.17 10.00.00 a \"quoted\" handoff's name.md"
printf 'x\n' > "$hf"; printf '%s\n' "$hf" > "$AUTODEV_HOME/handoffs/.latest.$SID"
hook "$SID" > "$SB/hook.out"
assert_eq "spaces/quotes: the record holds the exact path" "$(cat "$STATE/$SID.compact-handoff")" "$hf"
assert_false "spaces/quotes: .compacted is not newer than the record" \
  "[ '$STATE/$SID.compacted' -nt '$STATE/$SID.compact-handoff' ]"
marker_for "$hf"
assert_eq "spaces/quotes: the reload line reads back to that path" \
  "$(LIB reload_line_handoff "$(head -n1 "$STATE/$SID.reload-pending")")" "$hf"
assert_true "spaces/quotes: the record proves the marker's handoff" delivered

# A dangling symbolic link, a loop and a link to a directory are no record.
rm -f "$STATE/$SID.compact-handoff"
ln -s "$SB/nowhere" "$STATE/$SID.compact-handoff"
assert_false "dangling symlink record: no proof" delivered
rm -f "$STATE/$SID.compact-handoff"
ln -s "$STATE/$SID.compact-handoff" "$STATE/$SID.compact-handoff"
assert_false "symlink-loop record: no proof" delivered
rm -f "$STATE/$SID.compact-handoff"
mkdir -p "$SB/adir"; ln -s "$SB/adir" "$STATE/$SID.compact-handoff"
assert_false "symlink-to-directory record: no proof" delivered
rm -f "$STATE/$SID.compact-handoff"
# The hook replaces a link left in the record's place with a plain file.
ln -s "$SB/nowhere" "$STATE/$SID.compact-handoff"
hook "$SID" > /dev/null
assert_true "the hook writes a plain record over a dangling link" \
  "[ -f '$STATE/$SID.compact-handoff' ] && [ ! -L '$STATE/$SID.compact-handoff' ]"
assert_no_file "and leaves the link's target alone" "$SB/nowhere"

# An unexpanded ~ in the pointer names no file: the hook and the watcher both
# fall back to the fail-closed text, and the record says so.
# shellcheck disable=SC2088  # the literal, unexpanded ~ is the input under test
printf '%s\n' '~/agents/handoffs/x.md' > "$AUTODEV_HOME/handoffs/.latest.$SID"
hook "$SID" > "$SB/hook.out"
assert_eq "unexpanded ~: the record is empty" "$(cat "$STATE/$SID.compact-handoff")" ""
assert_contains "unexpanded ~: the hook's context fails closed" "$(cat "$SB/hook.out")" "no handoff is registered"
marker_for ""
assert_true "unexpanded ~: fail-closed record matches the fail-closed reload" delivered

# A relative pointer counts as none (I-1473), also where it does resolve, in the
# hook's own directory: the hook, like the watcher, falls back to the fail-closed
# text, and a reload naming the relative path is not proved by the record.
mkdir -p "$SB/cwd/rel"; printf 'x\n' > "$SB/cwd/rel/h.md"
printf '%s\n' 'rel/h.md' > "$AUTODEV_HOME/handoffs/.latest.$SID"
( cd "$SB/cwd" && hook "$SID" > /dev/null )
assert_eq "relative path: the record is empty" "$(cat "$STATE/$SID.compact-handoff")" ""
marker_for ""
assert_true "relative path: the fail-closed reload is proved by it" delivered
marker_for "rel/h.md"
assert_false "relative path: a reload naming the relative path is not" delivered

# A handoffs directory the hook cannot read: the record is empty, so a reload
# naming a real handoff stays owed.
printf '%s\n' "$hf" > "$AUTODEV_HOME/handoffs/.latest.$SID"
chmod 000 "$AUTODEV_HOME/handoffs"
hook "$SID" > /dev/null
chmod 755 "$AUTODEV_HOME/handoffs"
if [ "$(id -u)" = 0 ]; then
  echo "  skip unreadable parent: running as root"
else
  assert_eq "unreadable parent: the record is empty" "$(cat "$STATE/$SID.compact-handoff")" ""
  marker_for "$hf"
  assert_false "unreadable parent: the reload stays owed" delivered
fi

# A malformed marker is never taken as proved.
printf 'something else entirely\n' > "$STATE/$SID.reload-pending"
printf '\n' > "$STATE/$SID.compact-handoff"
assert_false "a malformed marker is not proved by an empty record" delivered

# A session id with a glob that matches nothing is used literally.
hook 'nomatch-*' > /dev/null
assert_file "glob sid: the record is written under its literal name" "$STATE/nomatch-*.compact-handoff"
assert_eq "glob sid: no other record appeared" \
  "$(find "$STATE" -name '*.compact-handoff' | wc -l)" 2
# And a sweep over a state dir whose *.reload-pending glob matches nothing.
rm -f "$STATE"/*.reload-pending
cp "$SKILL_DIR"/bin/*.sh "$SKILL_DIR"/bin/*.py "$BIN"/
bash "$BIN/auto-handoff-sweep.sh" > "$SB/sweep.out" 2>&1
assert_not_contains "empty glob: the sweep retires nothing" "$(LOG)" "DROP reload-pending"
sandbox_rm

# --- a request-lib.sh without the reload functions (r1) -----------------------
# A new watcher beside an older request-lib.sh has no reload line to type. It
# still exits 0 without acting, but now says why in the log, once per run.
echo "== a request-lib.sh without the reload functions: one log line, exit 0 =="
missing_lib_case() { # $1 = label, $2 = expected missing names; runs the watcher as $WATCH from $SB
  local rc
  : > "$STATE/$SID.compact-request"
  ( cd "$SB" && bash "$WATCH" "$SID" >"$SB/watch.out" 2>&1 ); rc=$?
  assert_eq "$1: the watcher exits 0" "$rc" 0
  assert_contains "$1: the log names the missing functions" "$(LOG)" \
    "ERROR request-lib.sh lacks $2 (missing or older lib beside this watcher) — exiting without acting"
  assert_eq "$1: one line per run" "$(LOG | grep -c 'ERROR request-lib.sh lacks')" 1
  assert_eq "$1: nothing was typed" "$(wc -l < "$SB/typed.log")" 0
  assert_file "$1: the request stays for a fixed watcher" "$STATE/$SID.compact-request"
}
setup
WATCH="$BIN/auto-handoff-watch.sh"
# An older lib: request_valid and reload_line_for only.
{ sed -n '/^request_valid()/,/^}/p' "$SKILL_DIR/bin/request-lib.sh"
  sed -n '/^reload_line_for()/,/^}/p' "$SKILL_DIR/bin/request-lib.sh"; } > "$BIN/request-lib.sh"
missing_lib_case "older lib" "reload_line_none pointer_handoff drop_spent_pointer"
sandbox_rm
for form in absent dangling loop dir; do
  setup
  WATCH="$BIN/auto-handoff-watch.sh"
  rm -f "$BIN/request-lib.sh"
  case $form in
    absent)   ;;
    dangling) ln -s "$SB/nowhere" "$BIN/request-lib.sh" ;;
    loop)     ln -s "$BIN/request-lib.sh" "$BIN/request-lib.sh" ;;
    dir)      mkdir -p "$SB/adir"; ln -s "$SB/adir" "$BIN/request-lib.sh" ;;
  esac
  missing_lib_case "lib $form" "reload_line_for reload_line_none pointer_handoff drop_spent_pointer"
  sandbox_rm
done
# A watcher run by a relative path, from a directory with spaces and quotes.
setup
d="$SB/a dir with \"quotes\" and 'apostrophes'"
mkdir -p "$d"; cp -r "$BIN" "$d/bin"; rm -f "$d/bin/request-lib.sh"
WATCH="${d#"$SB"/}/bin/auto-handoff-watch.sh"
missing_lib_case "relative path with spaces/quotes" "reload_line_for reload_line_none pointer_handoff drop_spent_pointer"
sandbox_rm

# --- replay: the Grants seat on 2026-12-17 -------------------------------------
# The scrubbed log excerpt (fixtures/reload-redraw-replay.log) is the real
# sequence: compaction completed, then 30 s later the reload refused with
# why=changed and left for the sweep, which sent it 2 min later. Replay its
# refusal through the new code: the screen changes once in the guard's first
# quiet wait, as the excerpt's why=changed says it did, then holds.
echo "== replay: the Grants seat's refused reload =="
REPLAY="$FX/reload-redraw-replay.log"
assert_contains "the excerpt has the compaction" "$(cat "$REPLAY")" "compaction completed"
why=$(sed -n 's/.*send guard refused why=\([a-z-]*\).*/\1/p' "$REPLAY" | head -n 1)
assert_eq "the excerpt's refusal was a redraw" "$why" changed
setup
script screen:redrawn
cycle
assert_eq "replay: the reload lands in-cycle" "$(reload_typed)" 1
assert_not_contains "replay: no sweep is needed" "$(LOG)" "retry next sweep"
printf '  --- decision trace (new code) ---\n'
LOG | grep -E 'TRIGGER|SENT|compaction completed|RELOAD|DEFER|DROP|CYCLE|refused' |
  sed -e "s|$AUTODEV_HOME|<home>|g" -e 's/^[0-9.]* [0-9.]* /  /' -e "s/$SID/<sid>/g"
sandbox_rm

# --- tmux: the same redraw retry, through the two-command send ----------------
# tmux has no agent status, so "settled" is two equal reads; the retry's send
# stages the literal and checks the composer again before Enter, as any send.
# The fake tmux shows the same screen file as the fake herdr; an Enter is
# logged as RUN <input>, so reload_typed counts it the same way. Once the
# compaction is in (r3), a screen read takes stage-delay real seconds while a
# literal is staged.
enable_tmux() {
  rm -f "$STATE/$SID.herdr-pane"
  printf '%%7\n' > "$STATE/$SID.tmux-pane"
  printf '%s\n' "$SID" > "$STATE/.paneowner-tmux-_7"
  : > "$SB/tmux-input.txt"
  cat > "$SB/fakebin/tmux" <<'STUB'
#!/usr/bin/env bash
H="$SB/herdr"
case "${1:-}" in
  list-panes) printf '%%7\n' ;;
  capture-pane)
    [ -f "$H/stage-delay" ] && [ -f "$H/postcompact" ] && [ -s "$SB/tmux-input.txt" ] &&
      /bin/sleep "$(cat "$H/stage-delay")"
    # Staged input shows in the composer, as Claude Code draws it.
    INPUT=$(cat "$SB/tmux-input.txt" 2>/dev/null) awk '
      /^❯[[:space:]]*$/ && ENVIRON["INPUT"] != "" { print "❯ " ENVIRON["INPUT"]; next }
      { print }' "$H/screen.txt" ;;
  send-keys)
    if [ "${4:-}" = -l ]; then
      printf '%s' "$5" >> "$SB/tmux-input.txt"
      printf 'TEXT %s\n' "$5" >> "$SB/tmux-keys.log"
    else
      printf 'KEY %s\n' "$4" >> "$SB/tmux-keys.log"
      if [ "$4" = Enter ]; then
        input=$(cat "$SB/tmux-input.txt" 2>/dev/null || true)
        printf 'RUN %s\n' "$input" >> "$SB/typed.log"
        date +%s >> "$SB/run-times"
        : > "$SB/tmux-input.txt"
        if [ "$input" = /compact ]; then
          sleep 1.1
          printf '{"session_id":"%s"}' "$SID" | bash "$SB/bin/sessionstart-compact.sh" > "$SB/hook.out"
          : > "$H/postcompact"
        fi
      fi
    fi ;;
  display-message) case "$*" in *pane_in_mode*) echo 0 ;; esac ;;
  *) echo "fake tmux: unhandled [$*]" >&2; exit 64 ;;
esac
STUB
  chmod +x "$SB/fakebin/tmux"
}
echo "== tmux: a redraw just after the compaction lands in this cycle =="
setup
enable_tmux
script screen:redrawn
cycle
assert_eq "tmux: the reload was submitted once" "$(reload_typed)" 1
assert_contains "tmux: the redraw refusal is named" "$(LOG)" "RELOAD refused as a redraw (why=changed)"
assert_contains "tmux: the reload landed in-cycle" "$(LOG)" "RELOAD sent in-cycle after 1 redraw tries"
assert_no_file "tmux: no reload-pending marker is left" "$STATE/$SID.reload-pending"
assert_no_file "tmux: no staged-input lock is left" "$STATE/$SID.reload-attempt"
sandbox_rm

# tmux reads the screen twice between the literal and Enter (a dialog check,
# then the settle and the composer check), and neither read is bounded. Here
# each takes 3 s, so Enter would land past a 5 s span that the check before
# the literal passed. The check just before Enter refuses and sends no key;
# the watcher saves the staged state, which locks every session send until the
# pane is inspected.
tmux_case() { # $1 = seconds each read takes while a literal is staged (0 = none)
  setup
  enable_tmux
  export AUTODEV_RELOAD_REDRAW_SPAN=5 AUTODEV_RELOAD_SEND_WAIT=0
  [ "$1" = 0 ] || printf '%s\n' "$1" > "$SB/herdr/stage-delay"
  script screen:redrawn
  cycle
  refused=$(log_epoch "RELOAD refused as a redraw")
}
echo "== tmux: reads after the literal run past the deadline; Enter is not sent =="
tmux_case 3
assert_eq "no reload was submitted" "$(reload_typed)" 0
assert_eq "the reload literal was staged once, and no key followed it" \
  "$(grep -c . "$SB/tmux-keys.log") $(tail -n 1 "$SB/tmux-keys.log")" "3 TEXT $(reload_line)"
assert_eq "the literal stays in the input line" "$(cat "$SB/tmux-input.txt")" "$(reload_line)"
assert_contains "the guard refused just before Enter" "$(LOG)" \
  "mux: refused: pane %7 deadline passed before Enter; text left staged"
assert_contains "the retry logged its own line" "$(LOG)" \
  "RELOAD redraw try 1/6: deadline passed before Enter; text left staged"
assert_eq "the staged state is saved" "$(cat "$STATE/$SID.reload-attempt" 2>/dev/null)" staged
assert_contains "every session send is locked" "$(LOG)" \
  "TMUX input may contain staged text; every session send is locked pending inspection"
assert_contains "the gave-up line names the deadline" "$(LOG)" \
  "RELOAD redraw retry gave up at the deadline after 1 tries"
assert_eq "the marker keeps the reload" "$(cat "$STATE/$SID.reload-pending" 2>/dev/null)" "$(reload_line)"
deadline_unset
sandbox_rm

echo "== tmux control: no delay after the literal; Enter goes in time =="
tmux_case 0
assert_eq "the reload was submitted once" "$(reload_typed)" 1
assert_contains "it landed in-cycle" "$(LOG)" "RELOAD sent in-cycle after 1 redraw tries"
lag=$(( $(last_run_at) - refused ))
assert_true "its Enter landed within the 5 s span ($lag s)" "[ $lag -le 5 ]"
assert_not_contains "no deadline refusal" "$(LOG)" "deadline passed"
assert_no_file "no staged state is left" "$STATE/$SID.reload-attempt"
assert_no_file "no reload-pending marker is left" "$STATE/$SID.reload-pending"
deadline_unset
sandbox_rm

finish
