#!/usr/bin/env bash
# I-970: no tool types into a pane whose input line holds text, or where a key
# arrived seconds ago.
#
# A watcher typed /handoff into a seat while the owner had unsent text on its
# input line; the half-written message went out with /handoff appended. The
# send guard checked only for an open dialog and a running turn. These cases run
# the REAL mux-lib.sh and limit-banner.py against a fake herdr (and a fake tmux)
# that serve fixture screens and log what they are asked to type. The quiet wait
# runs on the harness's fake clock (MUX_SLEEP in lib.sh): every wait is recorded
# in $SB/mux-sleeps, and $SB/on-sleep, when present, runs at each wait so a test
# can model a key arriving during it.
# shellcheck disable=SC2034  # MUX/PANE/MUX_SESSION are read by the sourced library

. "$(dirname "$0")/lib.sh"

SID=sess-a
FX="$SKILL_DIR/test/fixtures/panes"
ORIG_PATH=$PATH
export AUTODEV_POLL=0.01

setup() { # $1 = runtime (claude | codex)
  sandbox_new
  mkdir -p "$SB/herdr" "$SB/fakebin"
  : > "$SB/typed.log"
  : > "$SB/mux-sleeps"
  printf '0\n' > "$SB/herdr/offset"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$SB/mux-sleeps"\n[ ! -x "$SB/on-sleep" ] || "$SB/on-sleep"\n' \
    > "$SB/fake-sleep"
  chmod +x "$SB/fake-sleep"
  cat > "$SB/fakebin/herdr" <<'STUB'
#!/usr/bin/env bash
H="$SB/herdr"
case "${1:-} ${2:-}" in
  "pane get")
      focused=""
      [ -f "$H/focused" ] && focused=",\"focused\":$(cat "$H/focused")"
      printf '{"result":{"pane":{"pane_id":"%s","agent_status":"%s","agent_session":{"value":"sess-a"},"scroll":{"offset_from_bottom":%s}%s}}}\n' \
        "$3" "$(cat "$H/status" 2>/dev/null || echo idle)" "$(cat "$H/offset")" "$focused" ;;
  "pane read") [ -f "$H/screen.txt" ] || exit 1; cat "$H/screen.txt" ;;
  "pane run") printf 'RUN %s\n' "$4" >> "$SB/typed.log" ;;
  "pane send-text") printf 'TEXT %s\n' "$4" >> "$SB/typed.log" ;;
  "pane send-keys") printf 'KEY %s\n' "$4" >> "$SB/typed.log" ;;
  *) exit 64 ;;
esac
STUB
  # tmux: staged literals collect in tmux-input.txt and show in the composer
  # row, as Claude Code draws them; Enter submits and clears them.
  cat > "$SB/fakebin/tmux" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  capture-pane)
      INPUT=$(cat "$SB/tmux-input.txt" 2>/dev/null) awk '
        /^❯[[:space:]]*$/ && ENVIRON["INPUT"] != "" { print "❯ " ENVIRON["INPUT"]; next }
        { print }' "$SB/herdr/screen.txt" ;;
  display-message) case "$*" in *pane_in_mode*) echo 0 ;; esac ;;
  send-keys)
      if [ "${4:-}" = -l ]; then
        printf '%s' "$5" >> "$SB/tmux-input.txt"
        printf 'TEXT %s\n' "$5" >> "$SB/typed.log"
      else
        printf 'KEY %s\n' "$4" >> "$SB/typed.log"
        [ "$4" != Enter ] || : > "$SB/tmux-input.txt"
      fi ;;
  *) exit 64 ;;
esac
STUB
  chmod +x "$SB/fakebin/herdr" "$SB/fakebin/tmux"
  : > "$SB/tmux-input.txt"
  export PATH="$SB/fakebin:$ORIG_PATH" MUX_HERDR="$SB/fakebin/herdr" MUX_SLEEP="$SB/fake-sleep"
  session_new "$SID" 40 w1:pX
  printf '%s\n' "${1:-claude}" > "$STATE/$SID.runtime"
}

screen() { cp "$FX/$1.txt" "$SB/herdr/screen.txt"; }
typed() { cat "$SB/typed.log"; }
# Change the screen at the next wait: a key that arrives during the quiet wait.
screen_at_wait() {
  cp "$FX/$1.txt" "$SB/herdr/later.txt"
  printf '#!/usr/bin/env bash\ncp "$SB/herdr/later.txt" "$SB/herdr/screen.txt"\n' > "$SB/on-sleep"
  chmod +x "$SB/on-sleep"
}
# Run one sender against the fake pane in a subshell; print "rc reason".
send() { # $1 = mux, then the sender and its arguments
  local mux=$1; shift
  ( . "$BIN/mux-lib.sh"
    if [ "$mux" = herdr ]; then mux_init "$SID"; else MUX=tmux PANE=%7 MUX_SESSION=$SID; fi
    "$@" 2>/dev/null; rc=$?
    printf '%s %s staged=%s\n' "$rc" "${MUX_REFUSAL_REASON:-}" "${MUX_LINE_STAGED:-0}" )
}

echo "== G1: a composer holding text refuses; /handoff is not typed =="
for case in "claude composer-typed" "codex codex-typed" "claude composer-typed-titled"; do
  set -- $case
  setup "$1"; screen "$2"
  out=$(send herdr mux_send_line /handoff)
  assert_eq "$1: half a sentence in the composer refuses /handoff" "${out%% *}" 3
  assert_contains "$1: the refusal names the composer" "$out" composer-busy
  assert_eq "$1: nothing typed" "$(typed)" ""
  out=$(send herdr mux_stage_text nudge)
  assert_eq "$1: staging over the text refuses too" "${out%% *}" 3
  out=$(send herdr mux_send_key Enter)
  assert_eq "$1: a bare Enter (it would send the person's text) refuses" "${out%% *}" 3
  assert_eq "$1: still nothing typed" "$(typed)" ""
  out=$(send herdr mux_send_key --own-prompt Enter)
  assert_eq "$1: --own-prompt keeps its exemption" "${out%% *}" 0
  sandbox_rm
done

# The watcher end to end, as at the incident: a seat over its threshold with
# unsent text defers like a dialog, types nothing, and pages nobody.
setup claude; screen composer-typed; arm
AUTODEV_SETTLE=0 AUTODEV_PRECHECK=1 bash "$BIN/auto-handoff-watch.sh" "$SID" >/dev/null 2>&1
assert_eq "watcher: nothing typed over the owner's text" "$(typed)" ""
assert_contains "watcher: logs the composer deferral" \
  "$(cat "$AUTODEV_HOME/logs/auto-handoff.log")" "DEFER composer-busy (refused [/handoff])"
# .deferred arms the sweeper's 30-min stuck page; the person is at this seat.
: > "$STATE/$SID.deferred"
AUTODEV_SETTLE=0 AUTODEV_PRECHECK=1 bash "$BIN/auto-handoff-watch.sh" "$SID" >/dev/null 2>&1
assert_no_file "watcher: a composer deferral does not arm the stuck page" "$STATE/$SID.deferred"
assert_no_file "watcher: no covered-pane record (nothing pages)" "$STATE/$SID.covered"
assert_no_file "watcher: no unreachable flag" "$STATE/$SID.unreachable"
sandbox_rm

echo "== G2: a composer that changes between the two reads refuses =="
# A renamed seat draws its title inside the upper rule; Codex can split a
# right-aligned notice off its footer. Both are still a clear composer.
for case in "claude composer-clear-a composer-typed" "codex codex-idle codex-typed" \
            "claude composer-clear-titled composer-typed-titled" \
            "codex codex-idle-notice codex-typed" \
            "claude composer-clear-goal composer-typed-goal" \
            "claude composer-clear-goal-shell composer-typed-goal-shell"; do
  set -- $case
  setup "$1"; screen "$2"; screen_at_wait "$3"
  out=$(send herdr mux_send_line /handoff)
  assert_eq "$1: a key during the quiet wait refuses" "${out%% *}" 3
  assert_contains "$1: the refusal names the composer" "$out" composer-busy
  assert_eq "$1: nothing typed" "$(typed)" ""
  sandbox_rm
  setup "$1"; screen "$2"
  out=$(send herdr mux_send_line /handoff)
  assert_eq "$1: empty and the same in both reads sends" "${out%% *}" 0
  assert_eq "$1: exactly the line is typed" "$(typed)" "RUN /handoff"
  sandbox_rm
done
# The rows under the composer are in the compared region: a mode key
# (shift+tab) changes only them.
setup claude; screen composer-clear-a
sed 's/auto mode on/plan mode on/' "$FX/composer-clear-a.txt" > "$SB/herdr/later.txt"
printf '#!/usr/bin/env bash\ncp "$SB/herdr/later.txt" "$SB/herdr/screen.txt"\n' > "$SB/on-sleep"; chmod +x "$SB/on-sleep"
out=$(send herdr mux_send_line /handoff)
assert_eq "claude: a mode key during the wait refuses" "${out%% *}" 3
assert_eq "claude: mode key, nothing typed" "$(typed)" ""
sandbox_rm
# The person types and submits a message inside the wait: the composer is
# empty again at the second read, but a turn now runs. That Enter was a key.
setup claude; screen composer-clear-a
printf '#!/usr/bin/env bash\necho working > "$SB/herdr/status"\n' > "$SB/on-sleep"; chmod +x "$SB/on-sleep"
out=$(send herdr mux_send_line /handoff)
assert_eq "claude: a turn started during the wait refuses" "${out%% *}" 3
assert_contains "claude: that is a composer refusal" "$out" composer-busy
assert_eq "claude: turn started, nothing typed" "$(typed)" ""
sandbox_rm

echo "== G3: every pane waits 30 s between the two reads =="
for f in true false missing; do
  setup claude; screen composer-clear-a
  [ "$f" = missing ] || printf '%s\n' "$f" > "$SB/herdr/focused"
  send herdr mux_send_line /handoff >/dev/null
  assert_eq "focused=$f: one wait of 30 s" "$(cat "$SB/mux-sleeps")" 30
  sandbox_rm
done
setup claude; screen composer-clear-a; printf 'true\n' > "$SB/herdr/focused"
out=$(send tmux mux_send_line /handoff)
assert_eq "tmux: the send lands" "${out%% *}" 0
# One quiet window covers the text and Enter: between them is one read after
# the settle, not a second 30 s wait (I-970 r2).
assert_eq "tmux: 30 s before the text, then only the 1 s settle before Enter" \
  "$(paste -sd' ' "$SB/mux-sleeps")" "30 1"
assert_eq "tmux: the text, then Enter" "$(typed)" "$(printf 'TEXT /handoff\nKEY Enter')"
sandbox_rm

echo "== G4: a screen the classifier cannot read refuses =="
for case in "claude composer-unknown-layout" "codex codex-unknown-placeholder" "claude login-screen"; do
  set -- $case
  setup "$1"; screen "$2"
  out=$(send herdr mux_send_line /handoff)
  assert_eq "$1/$2: refuses" "${out%% *}" 3
  assert_eq "$1/$2: nothing typed" "$(typed)" ""
  sandbox_rm
done
setup codex; screen codex-idle; printf '3\n' > "$SB/herdr/offset"
out=$(send herdr mux_send_line /handoff)
assert_eq "a scrolled pane refuses" "${out%% *}" 3
assert_contains "a scrolled pane is a composer refusal" "$out" composer-busy
sandbox_rm
setup codex
out=$(send herdr mux_send_line /handoff)
assert_eq "an unreadable pane refuses" "${out%% *}" 3
sandbox_rm

echo "== G5: tmux, the composer fills between the text and Enter =="
setup claude; screen composer-clear-a
# The person types during the settle after our literal is staged.
printf '#!/usr/bin/env bash\n[ "$(wc -l < "$SB/mux-sleeps")" = 2 ] && printf " and more" >> "$SB/tmux-input.txt"\nexit 0\n' > "$SB/on-sleep"
chmod +x "$SB/on-sleep"
out=$(send tmux mux_send_line /handoff)
assert_eq "tmux: Enter refused" "${out%% *}" 3
assert_contains "tmux: refusal names the composer" "$out" composer-busy
assert_contains "tmux: the text is recorded as staged" "$out" staged=1
assert_eq "tmux: no Enter sent" "$(typed)" "TEXT /handoff"
sandbox_rm
# A key during the quiet window, before the text: nothing is staged at all.
setup claude; screen composer-clear-a
printf '#!/usr/bin/env bash\n[ "$(wc -l < "$SB/mux-sleeps")" = 1 ] && printf "x" >> "$SB/tmux-input.txt"\nexit 0\n' > "$SB/on-sleep"
chmod +x "$SB/on-sleep"
out=$(send tmux mux_send_line /handoff)
assert_eq "tmux: a key in the quiet window refuses the text" "${out%% *}" 3
assert_contains "tmux: nothing staged" "$out" staged=0
assert_eq "tmux: nothing typed" "$(typed)" ""
sandbox_rm

echo "== stage then Enter (the PM nudge): the composer must hold exactly our text =="
setup claude; screen composer-clear-a
out=$( ( . "$BIN/mux-lib.sh"; MUX=tmux PANE=%7 MUX_SESSION=$SID
         mux_stage_text "wrap it up" 2>/dev/null; a=$?
         mux_send_key Enter 2>/dev/null; printf '%s %s' "$a" "$?" ) )
assert_eq "our own staged text is not the person's: Enter goes" "$out" "0 0"
assert_eq "stage then Enter at once: one quiet window, then the settle" \
  "$(paste -sd' ' "$SB/mux-sleeps")" "30 1"
sandbox_rm
# An Enter long after its stage is not part of the pair: the full guard runs,
# with our text expected in the composer.
setup claude; screen composer-clear-a
printf '#!/usr/bin/env bash\ncat "$SB/now"\n' > "$SB/clock"; chmod +x "$SB/clock"; echo 1000 > "$SB/now"
out=$( ( . "$BIN/mux-lib.sh"; MUX=tmux PANE=%7 MUX_SESSION=$SID MUX_CLOCK="$SB/clock"
         mux_stage_text "wrap it up" 2>/dev/null; a=$?
         echo 1100 > "$SB/now"
         mux_send_key Enter 2>/dev/null; printf '%s %s' "$a" "$?" ) )
assert_eq "a late Enter after our stage still goes" "$out" "0 0"
assert_eq "a late Enter waits a full quiet window" "$(paste -sd' ' "$SB/mux-sleeps")" "30 30"
sandbox_rm
setup claude; screen composer-clear-a
out=$( ( . "$BIN/mux-lib.sh"; MUX=tmux PANE=%7 MUX_SESSION=$SID
         mux_stage_text "wrap it up" 2>/dev/null; a=$?
         printf ' and mine' >> "$SB/tmux-input.txt"
         mux_send_key Enter 2>/dev/null; printf '%s %s' "$a" "$?" ) )
assert_eq "staged text plus the person's refuses Enter" "$out" "0 3"
sandbox_rm

echo "== G6: a send deferred for 10 min leaves the seat one lane notice =="
# The clock is $SB/now (MUX_CLOCK); session-send is faked by AUTODEV_LANE_CMD,
# which logs each call to lane.log and answers QUEUED (75).
g6_setup() {
  setup claude; screen composer-typed
  printf '#!/usr/bin/env bash\ncat "$SB/now"\n' > "$SB/clock"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$SB/lane.log"\nexit 75\n' > "$SB/fake-lane"
  chmod +x "$SB/clock" "$SB/fake-lane"
  : > "$SB/lane.log"
  export MUX_CLOCK="$SB/clock" AUTODEV_LANE_CMD="$SB/fake-lane" MUX_SENDER=auto-handoff-watch
}
tick() { # $1 = epoch; one watcher tick that tries to type /handoff
  printf '%s\n' "$1" > "$SB/now"
  send herdr mux_send_line /handoff
}
notices() { grep -c . "$SB/lane.log"; }
g6_setup
for t in 1000 1180 1360 1540; do tick "$t" >/dev/null; done
assert_eq "9 min of refusals: no notice" "$(notices)" 0
out=$(tick 1600)
assert_eq "the tick at 10 min still refuses" "${out%% *}" 3
assert_eq "10 min of refusals: exactly one notice" "$(notices)" 1
for t in 1780 1960 2140; do tick "$t" >/dev/null; done
assert_eq "later refusals of the same send: still one notice" "$(notices)" 1
note=$(cat "$SB/lane.log")
assert_contains "the notice goes to the seat's own pane" "$note" "--to w1:pX"
assert_contains "it names the tool" "$note" "--from autodev-auto-handoff-watch"
assert_contains "it names the command" "$note" "[/handoff]"
assert_contains "it names the refusal reason" "$note" "composer-busy (text)"
assert_eq "nothing was typed into the pane" "$(typed)" ""
# The send goes through, then defers again: the count starts at 0.
assert_file "the count is kept per pane and tool" "$STATE/composer-defer/w1_pX.sess-a.auto-handoff-watch"
screen composer-clear-a
out=$(tick 2200)
assert_eq "the clear composer takes the send" "${out%% *}" 0
assert_no_file "a send that goes through clears the count" \
  "$STATE/composer-defer/w1_pX.sess-a.auto-handoff-watch"
screen composer-typed
for t in 2300 2480 2660 2840; do tick "$t" >/dev/null; done
assert_eq "after a send, 9 min of refusals: no new notice" "$(notices)" 1
tick 2900 >/dev/null
assert_eq "after a send, 10 min of refusals: one new notice" "$(notices)" 2
sandbox_rm
# A tool that stopped trying for longer than a tick gap was not refused on
# each tick: its count starts again.
g6_setup
tick 1000 >/dev/null; tick 1500 >/dev/null; tick 1700 >/dev/null
assert_eq "a gap over 7 min restarts the count" "$(notices)" 0
sandbox_rm
# Two tools waiting on the same seat each get their own count and notice.
g6_setup
for t in 1000 1300 1600; do tick "$t" >/dev/null; MUX_SENDER=pm-nudge-sweep tick "$t" >/dev/null; done
assert_eq "two tools, one notice each" "$(notices)" 2
sandbox_rm
# A dialog refusal is not counted: the covered-pane alert owns that case.
g6_setup; screen permission-bash
for t in 1000 1300 1600; do tick "$t" >/dev/null; done
assert_eq "dialog refusals leave no notice" "$(notices)" 0
sandbox_rm
# Under tmux there is no lane inbox: no session-send call, and no pane send.
g6_setup
for t in 1000 1300 1600; do printf '%s\n' "$t" > "$SB/now"; send tmux mux_send_line /handoff >/dev/null; done
assert_eq "tmux: no session-send call" "$(notices)" 0
assert_eq "tmux: nothing typed" "$(typed)" ""
sandbox_rm
unset MUX_CLOCK MUX_SENDER

echo "== G9: a multiline draft that reads like a footer row is still a draft =="
# The draft's first line is empty and its second reads "50% context left", just
# above the real footer. Unchanged across the wait, it must still refuse.
for case in "codex codex-draft-footer" "codex codex-old-footer-draft" \
            "claude composer-draft-footer" "any codex-draft-footer" "any composer-draft-footer"; do
  set -- $case
  setup "$1"; screen "$2"
  out=$(send herdr mux_send_line /handoff)
  assert_eq "$1/$2: the draft refuses /handoff" "${out%% *}" 3
  assert_contains "$1/$2: the refusal names the composer" "$out" composer-busy
  assert_eq "$1/$2: nothing typed" "$(typed)" ""
  sandbox_rm
done
# The same footers under an empty composer still read as clear.
for case in "codex codex-idle" "codex codex-old-footer" "codex codex-idle-notice"; do
  set -- $case
  setup "$1"; screen "$2"
  out=$(send herdr mux_send_line /handoff)
  assert_eq "$1/$2: an empty composer over this footer sends" "${out%% *}" 0
  sandbox_rm
done

echo "== V3: with the composer check removed, G1 and G4 fail =="
# Prove the gates catch the defect: patch the guard out of a sandbox copy and
# watch the same screens get typed at.
for case in "claude composer-typed" "codex codex-unknown-placeholder"; do
  set -- $case
  setup "$1"; screen "$2"
  sed -i 's/^_mux_refuse_composer_busy(){.*/&\n  return 0/' "$BIN/mux-lib.sh"
  grep -q '^  return 0$' "$BIN/mux-lib.sh" || _fail "V3: the patch did not apply" ""
  out=$(send herdr mux_send_line /handoff)
  assert_eq "V3 $1/$2: without the check, /handoff is typed" "$(typed)" "RUN /handoff"
  sandbox_rm
done

finish
