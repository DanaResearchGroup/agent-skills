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
      # A slow pane takes real seconds to read once a literal is staged.
      [ -f "$SB/stage-delay" ] && [ -s "$SB/tmux-input.txt" ] && /bin/sleep "$(cat "$SB/stage-delay")"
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
  later_at_wait
}
later_at_wait() { # the screen becomes $SB/herdr/later.txt at the next wait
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

echo "== G5b: tmux, the deadline passes between the text and Enter (I-1090 r3) =="
# The two reads after the literal are not bounded. Each takes 3 s here, so
# Enter would land past a deadline of now + 4 that the check before the literal
# passed. The check just before Enter refuses on the real clock and leaves the
# literal staged; no key at all follows (no Enter, no C-u).
send_by() { # $1 = mux, $2 = deadline; prints "rc reason staged=N", stderr to $SB/err
  ( . "$BIN/mux-lib.sh"
    if [ "$1" = herdr ]; then mux_init "$SID"; else MUX=tmux PANE=%7 MUX_SESSION=$SID; fi
    MUX_SEND_DEADLINE=$2 mux_send_line /handoff 2>"$SB/err"; rc=$?
    printf '%s %s staged=%s\n' "$rc" "${MUX_REFUSAL_REASON:-}" "${MUX_LINE_STAGED:-0}" )
}
setup claude; screen composer-clear-a; echo 3 > "$SB/stage-delay"
start=$(date +%s)
out=$(send_by tmux $(( start + 4 )))
assert_eq "tmux slow: the send refuses on the deadline" "$out" "3 deadline staged=1"
assert_eq "tmux slow: the text, and no key after it" "$(typed)" "TEXT /handoff"
assert_eq "tmux slow: the literal stays in the input line" "$(cat "$SB/tmux-input.txt")" /handoff
assert_contains "tmux slow: the refusal has its own line" "$(cat "$SB/err")" \
  "mux: refused: pane %7 deadline passed before Enter; text left staged"
assert_not_contains "tmux slow: the check before the literal passed" "$(cat "$SB/err")" \
  "deadline passed during the send guard"
sandbox_rm
# Control: the same deadline with no delay. Enter goes and the send lands.
setup claude; screen composer-clear-a
out=$(send_by tmux $(( $(date +%s) + 4 )))
assert_eq "tmux in time: the send lands" "$out" "0  staged=1"
assert_eq "tmux in time: the text, then Enter" "$(typed)" "$(printf 'TEXT /handoff\nKEY Enter')"
assert_not_contains "tmux in time: no deadline refusal" "$(cat "$SB/err")" deadline
sandbox_rm
# herdr types the line in one command after the guard: no late check, unchanged.
setup claude; screen composer-clear-a
out=$(send_by herdr $(( $(date +%s) + 4 )))
assert_eq "herdr: the send lands" "$out" "0  staged=0"
assert_eq "herdr: one run of the line" "$(typed)" "RUN /handoff"
assert_not_contains "herdr: no deadline refusal" "$(cat "$SB/err")" deadline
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

echo "== G10: the real screens of seats refused after #155 (I-1046) =="
# Claude Code draws a no-break space (U+00A0) after the prompt glyph, and herdr
# returns it as drawn. The guard read it as typed whitespace, so every empty
# composer refused as text and seven seats never got /compact. The fixtures
# are those seats' screens, with the conversation above the composer replaced
# by filler. Each must send; its typed twin (a draft on that prompt row) must
# refuse. composer-live-goal-notice came from the first-use run of the fix: the
# same seat later drew its "new task?" notice and its /goal marker joined by
# " · " on one split-off row, which the refusal log named as a status-row.
LIVE="composer-live-qs-notice composer-live-notice composer-live-goal composer-live-shell
      composer-live-titled composer-live-goal-notice composer-live-credits"
lb() { python3 "$SKILL_DIR/bin/limit-banner.py" --composer-clear "$@" >/dev/null 2>&1; echo $?; }
lb_err() { { python3 "$SKILL_DIR/bin/limit-banner.py" --composer-clear "$@" >/dev/null; } 2>&1; }  # stderr only
twin() { # $1 = fixture, $2 = what follows "❯" and its U+00A0 on the prompt row
  DRAFT=$2 python3 -c '
import os, sys
s = open(sys.argv[1], encoding="utf-8").read()
row = "\n\u276f\u00a0\n"
i = s.rindex(row)
sys.stdout.write(s[:i] + "\n\u276f\u00a0" + os.environ["DRAFT"] + "\n" + s[i + len(row):])' "$FX/$1.txt"
}
DRAFT="half a sentence the owner has not sent yet"
NBSP=$'\xc2\xa0'   # U+00A0, as UTF-8 bytes
# The words a status-row refusal ends on (limit-banner.py's CLASS_WORDS).
SR_WORDS="the composer itself may be empty: an unknown status row is the likely cause"
for fx in $LIVE; do
  # twin finds the prompt row: with no draft it gives back the screen byte for
  # byte, so a refusal below is the draft's, never an unbuilt (empty) screen.
  assert_eq "$fx: the twin is built on its prompt row" \
    "$(twin "$fx" "" | cmp -s - "$FX/$fx.txt"; echo $?)" 0
  assert_eq "$fx: the real screen reads empty" "$(lb --region --exact-spaces < "$FX/$fx.txt")" 0
  assert_eq "$fx: its typed twin refuses" "$(twin "$fx" "$DRAFT" | lb --region --exact-spaces)" 1
  setup claude; screen "$fx"
  out=$(send herdr mux_send_line /handoff)
  assert_eq "$fx: the empty composer takes /handoff" "${out%% *}" 0
  assert_eq "$fx: exactly the line is typed" "$(typed)" "RUN /handoff"
  sandbox_rm
  setup claude; twin "$fx" "$DRAFT" > "$SB/herdr/screen.txt"
  out=$(send herdr mux_send_line /handoff)
  assert_eq "$fx twin: the draft refuses /handoff" "${out%% *}" 3
  assert_contains "$fx twin: the refusal names the composer" "$out" composer-busy
  assert_eq "$fx twin: nothing typed" "$(typed)" ""
  sandbox_rm
  setup claude; screen "$fx"; twin "$fx" "$DRAFT" > "$SB/herdr/later.txt"; later_at_wait
  out=$(send herdr mux_send_line /handoff)
  assert_eq "$fx: a draft typed during the quiet wait refuses" "${out%% *}" 3
  assert_eq "$fx: typed in the wait, nothing typed" "$(typed)" ""
  sandbox_rm
done
# The one U+00A0 after the glyph is chrome; whitespace typed after it is not.
fx=composer-live-qs-notice
assert_eq "a typed U+00A0 after the drawn one refuses" \
  "$(twin $fx "$NBSP" | lb --exact-spaces)" 1
assert_eq "a typed space after the drawn U+00A0 refuses (herdr read)" \
  "$(twin $fx ' ' | lb --exact-spaces)" 1
assert_eq "a typed tab after the drawn U+00A0 refuses" "$(twin $fx $'\t' | lb --exact-spaces)" 1
assert_eq "no --exact-spaces (tmux keeps padding): trailing spaces still read empty" \
  "$(twin $fx '   ' | lb)" 0
assert_eq "no --exact-spaces: a typed U+00A0 still refuses" "$(twin $fx "$NBSP" | lb)" 1
assert_eq "expect: our staged text on the U+00A0 row reads as ours" \
  "$(twin $fx /compact | lb --exact-spaces --expect /compact)" 0
assert_eq "expect: our text plus typed spaces refuses" \
  "$(twin $fx '/compact  ' | lb --exact-spaces --expect /compact)" 1
assert_eq "a U+00A0 anywhere but right after the glyph refuses" \
  "$(twin $fx "draft$NBSP" | lb --exact-spaces --expect draft)" 1

echo "== G11: a refusal names the class of what it read as text, never the text =="
assert_eq "an empty composer writes nothing to stderr" \
  "$(lb_err --region --exact-spaces < "$FX/composer-live-goal.txt")" ""
err=$(twin composer-live-goal "$DRAFT" | lb_err --region --exact-spaces)
assert_eq "a draft: class box-text and the draft's length" "$err" \
  "composer-clear: refused class=box-text len=${#DRAFT}: text in the composer (length ${#DRAFT})"
err=$({ cat "$FX/composer-clear-a.txt"; printf '%s\n' 'auto mode on arbitrary draft'; } |
  lb_err --region --exact-spaces)
assert_eq "an unknown row under the box: class status-row and its length" "$err" \
  "composer-clear: refused class=status-row len=28: a row under the composer that is not a known status row (length 28); the composer itself may be empty: an unknown status row is the likely cause"
assert_eq "whitespace typed alone: class box-space" \
  "$(twin composer-live-goal "$NBSP" | lb_err --exact-spaces)" \
  "composer-clear: refused class=box-space len=3: blank text in the composer (length 3)"
assert_eq "no composer box at all: class no-box" "$(lb_err < "$FX/login-screen.txt")" \
  "composer-clear: refused class=no-box len=0: no composer found (length 0)"
assert_eq "codex, a draft: class box-text" \
  "$(lb_err --harness codex --exact-spaces < "$FX/codex-typed.txt" | sed 's/ len=.*//')" \
  "composer-clear: refused class=box-text"
# The watcher's DEFER line and mux's refusal line carry the class, not the text.
setup claude; screen composer-typed; arm
AUTODEV_SETTLE=0 AUTODEV_PRECHECK=1 bash "$BIN/auto-handoff-watch.sh" "$SID" >/dev/null 2>&1
wlog=$(cat "$AUTODEV_HOME/logs/auto-handoff.log")
assert_contains "watcher: the DEFER line names the class" "$wlog" \
  "DEFER composer-busy (refused [/handoff]): send guard refused why=text class=box-text len="
assert_contains "watcher: mux's refusal line names the class" "$wlog" \
  "composer is not clear and quiet (text) class=box-text len="
assert_not_contains "watcher: the draft itself is not logged" "$wlog" "half a sentence"
sandbox_rm
# A refusal's class does not outlive it: a later refusal of another kind (the
# composer changed in the wait, both reads empty) carries no class, in the same
# shell.
setup claude; screen composer-typed
sed 's/auto mode on/plan mode on/' "$FX/composer-clear-a.txt" > "$SB/herdr/later.txt"
# shellcheck disable=SC1091  # the library under test, sourced as send() does
out=$( ( . "$BIN/mux-lib.sh"; mux_init "$SID"
         mux_send_line /handoff 2>/dev/null; a="$? $MUX_COMPOSER_WHY [$MUX_COMPOSER_CLASS]"
         screen composer-clear-a; later_at_wait
         mux_send_line /handoff 2>/dev/null
         printf '%s / %s' "$a" "$? $MUX_COMPOSER_WHY [$MUX_COMPOSER_CLASS]" ) )
assert_eq "a draft, then a change in the wait: the second refusal has no class" \
  "$out" "3 text [class=box-text len=42] / 3 changed []"
assert_eq "neither send typed anything" "$(typed)" ""
sandbox_rm

echo "== G12: #155's status shapes hold only their own shape (P2, P3) =="
# Prose before or after the /goal marker or the shells mode row is a row the guard
# has not seen. Beside a known row it does not matter (I-1485), so each such row
# stands alone under the box here: it proves nothing, and the box refuses.
# Widening the standalone /goal pattern to "◎ /goal .*" turns the first case red.
alone() { # the screen on stdin with one row under its box: the piece that holds $1
  T=$1 python3 -c '
import os, re, sys
rows = sys.stdin.read().splitlines()
low = max(i for i, r in enumerate(rows) if r.startswith("───"))
pieces = [p for r in rows[low + 1:] for p in re.split(r"\s{24,}", r) if os.environ["T"] in p]
print("\n".join(rows[:low + 1] + ["  " + pieces[0].strip()]))'
}
SR="composer-clear: refused class=status-row"
cls() { lb_err --region --exact-spaces "$@" | sed 's/ len=.*//'; }   # the refusal, without its length
goal_row() { # $1 = sed expression on the status row of composer-clear-goal
  sed "s|$1|" "$FX/composer-clear-goal.txt"
}
for case in '◎ /goal active (5d)$|◎ /goal active (5d) and some prose' \
            '◎ /goal active (5d)$|some prose ◎ /goal active (5d)' \
            '\[primary\] *◎|[primary] and some prose ◎' \
            '◎ /goal active (5d)$|◎ /goal active (5d)  and more' ; do
  assert_eq "prose with the /goal marker refuses: ${case#*|}" \
    "$(goal_row "$case" | alone "${case##*[|\]]}" | cls)" "$SR"
done
shell_row() { sed "s|$1|" "$FX/composer-clear-goal-shell.txt"; }
for case in '↓ to manage$|↓ to manage and some prose' \
            '⏵⏵ auto mode on · 1 shell|some prose ⏵⏵ auto mode on · 1 shell' \
            '· 1 shell ·|· 1 shell and prose ·'; do
  assert_eq "prose with the shells mode row refuses: ${case#*|}" \
    "$(shell_row "$case" | alone "${case#*|}" | cls)" "$SR"
done
assert_eq "control: a known row alone under the box reads empty" \
  "$(goal_row 'x|x' | alone '◎ /goal' | lb --exact-spaces)" 0
assert_eq "control: the /goal fixture reads empty" "$(lb --exact-spaces < "$FX/composer-clear-goal.txt")" 0
assert_eq "control: the shells fixture reads empty" \
  "$(lb --exact-spaces < "$FX/composer-clear-goal-shell.txt")" 0
# Pad spaces before the marker: 23 keep it on the status row, 24 split it off
# (GLUE_SPACES). Each width reads empty, and its typed twin refuses.
for pad in 1 23 24; do
  sp=$(printf '%*s' "$pad" '')
  assert_eq "pad $pad before the /goal marker: empty composer reads empty" \
    "$(goal_row "\[primary\] *◎|[primary]$sp◎" | lb --exact-spaces)" 0
  assert_eq "pad $pad before the /goal marker: the typed twin refuses" \
    "$(goal_row "\[primary\] *◎|[primary]$sp◎" | sed 's/^❯$/❯ half a sentence/' | lb --exact-spaces)" 1
done
# The notice and the marker joined on one split-off row (composer-live-goal-notice)
# hold only that shape: prose on either side, or in the joint, refuses.
gn="$FX/composer-live-goal-notice.txt"
for case in 'tokens · ◎|tokens and prose · ◎' '(5d)$|(5d) and prose' \
            'new task?|some prose new task?' 'tokens · ◎|tokens · · ◎'; do
  assert_eq "prose with the joined notice and /goal marker refuses: ${case#*|}" \
    "$(sed "s|$case|" "$gn" | alone "${case#*|}" | cls)" "$SR"
done
assert_eq "the joined notice alone, without the marker, still reads empty" \
  "$(sed 's| · ◎ /goal active (5d)$||' "$gn" | lb --exact-spaces)" 0

echo "== G13: Claude's \"Now using usage credits\" notice is a status segment (I-1061) =="
# On usage credits Claude Code draws the notice right-aligned on the status row.
# No pattern knew it, so every seat refused /compact as composer-busy
# (class=status-row len=23). composer-live-credits is a real seat's bottom rows,
# masked as the other composer-live screens are (fixtures/panes/README.md); the
# notice is split off by its padding there (G10 runs its empty and typed reads).
cr="$FX/composer-live-credits.txt"
NOTICE="Now using usage credits"
assert_eq "the credits screen writes no refusal" \
  "$(lb_err --region --harness claude --exact-spaces < "$cr")" ""
assert_eq "a draft of the notice's words refuses as box text" \
  "$(twin composer-live-credits "$NOTICE" | lb_err --region --harness claude --exact-spaces)" \
  "composer-clear: refused class=box-text len=${#NOTICE}: text in the composer (length ${#NOTICE})"
# An unknown word of the same length, or a near miss, in the notice's place, alone
# under the box (alone, G12).
for word in "xxxxxxxxxxxxxxxxxxxxxxx" "Now using usage dollars" "now using usage credits" \
            "Now using usage credits!" "Now  using usage credits" "Now using usage credits and prose" \
            "some prose Now using usage credits"; do
  assert_eq "an unknown status segment refuses: $word" \
    "$(sed "s|$NOTICE\$|$word|" "$cr" | alone "$word" | lb_err --region --harness claude --exact-spaces)" \
    "composer-clear: refused class=status-row len=${#word}: a row under the composer that is not a known status row (length ${#word}); $SR_WORDS"
done
# Pad spaces before the notice: under 24 keep it glued to the status line, the
# way the /goal marker sits (I-495). Each width reads empty; its twin refuses.
for pad in 1 23 24; do
  sp=$(printf '%*s' "$pad" '')
  glued=$(sed "s|\[!primary\] *$NOTICE\$|[!primary]$sp$NOTICE|" "$cr")
  assert_contains "pad $pad: the notice is placed" "$glued" "[!primary]$sp$NOTICE"
  assert_eq "pad $pad before the notice: empty composer reads empty" \
    "$(printf '%s' "$glued" | lb --region --harness claude --exact-spaces)" 0
  assert_eq "pad $pad before the notice: prose glued after it refuses" \
    "$(printf '%s' "$glued" | sed "s|$NOTICE\$|$NOTICE and prose|" | alone "and prose" |
       cls --harness claude)" "$SR"
done
# Beside the /goal marker, joined by " · " as the "new task?" notice is
# (I-1046): split off or glued, it reads empty; prose in the joint refuses.
GOALM="◎ /goal active (5d)"
for pad in 3 30; do
  sp=$(printf '%*s' "$pad" '')
  assert_eq "pad $pad: the notice with the /goal marker reads empty" \
    "$(sed "s|\[!primary\] *$NOTICE\$|[!primary]$sp$NOTICE · $GOALM|" "$cr" |
       lb --region --harness claude --exact-spaces)" 0
  assert_eq "pad $pad: prose between the notice and the marker refuses" \
    "$(sed "s|\[!primary\] *$NOTICE\$|[!primary]$sp$NOTICE · prose · $GOALM|" "$cr" |
       alone "· prose ·" | cls --harness claude)" "$SR"
done

echo "== G14: a raw model id in the status row's model place is a status row =="
# cc-statusline.sh prints the harness's display name for the model, and the
# raw id when the harness has none for a new model. The status line took only
# capitalised words there, so every send to a seat on a new model refused as
# typed text, though its composer was empty.
lg="$FX/composer-live-goal.txt"
gl="$FX/composer-clear-goal.txt"
with_id() { # $1 = fixture, $2 = the model text that takes the display name's place
  sed -E "s/(⟩  )Opus( 5\.5)? /\1$(printf '%s' "$2" | sed 's/[][\/&]/\\&/g') /" "$1"
}
for id in 'claude-opus-5-6[1m]' 'claude-opus-5-6'; do
  assert_contains "$id: the id takes the model's place" "$(with_id "$lg" "$id")" "⟩  $id 420.6k"
  assert_eq "$id: an empty composer reads empty" \
    "$(with_id "$lg" "$id" | lb --region --exact-spaces)" 0
  setup claude; with_id "$lg" "$id" > "$SB/herdr/screen.txt"
  out=$(send herdr mux_send_line /handoff)
  assert_eq "$id: the empty composer takes /handoff" "${out%% *}" 0
  assert_eq "$id: exactly the line is typed" "$(typed)" "RUN /handoff"
  sandbox_rm
  # The /goal marker at the right end: 23 pad spaces keep it on the row, 24
  # split it off (GLUE_SPACES).
  for pad in 1 23 24; do
    sp=$(printf '%*s' "$pad" '')
    row=$(with_id "$gl" "$id" | sed "s|\[primary\] *◎|[primary]$sp◎|")
    assert_contains "$id, pad $pad: the screen is built" "$row" "⟩  $id 210.4k"
    assert_eq "$id, pad $pad before the /goal marker: empty composer reads empty" \
      "$(printf '%s\n' "$row" | lb --region --exact-spaces)" 0
    assert_eq "$id, pad $pad before the /goal marker: the typed twin refuses" \
      "$(printf '%s\n' "$row" | sed 's/^❯$/❯ half a sentence/' | lb --region --exact-spaces)" 1
  done
  # A draft in the composer over such a status row still refuses as text.
  assert_eq "$id: a draft over it refuses as box text" \
    "$(with_id "$lg" "$id" | sed $'s/^❯ $/❯ half a sentence/' |
       lb_err --region --exact-spaces | sed 's/ len=.*//')" "composer-clear: refused class=box-text"
done
# A person's text on a row at column 0 under the box, which holds the id.
under=$(tail -n 2 "$FX/composer-clear-a.txt" | head -n 1)   # its status row
for row in "see claude-opus-5-6 for this" "claude-opus-5-6" "claude-opus-5-6 210.4k"; do
  assert_eq "a typed row under the box refuses: $row" \
    "$({ cat "$FX/composer-clear-a.txt"; printf '%s\n' "$row"; } | cls)" "$SR"
done
# A row that starts like the status line and goes on in prose is no status row.
for row in "${under/Opus/claude-opus-5-6} and then some prose" \
           "${under/Opus 210.4k (21.0%)/claude-opus-5-6 is the one I want}" \
           "${under/Opus/claude-opus-5-6 and prose}"; do
  assert_eq "such a row alone under the box refuses: $row" \
    "$({ cat "$FX/composer-clear-a.txt"; printf '%s\n' "$row"; } | alone "$row" | cls)" "$SR"
done
assert_eq "control: composer-clear-a's status row with the id reads empty" \
  "$(with_id "$FX/composer-clear-a.txt" claude-opus-5-6 | lb --region --exact-spaces)" 0
# Upper-case and spaced variants of the id are not its shape.
for id in 'Claude-Opus-5-6' 'claude-Opus-5-6' 'CLAUDE-OPUS-5-6' 'claude opus 5 6' 'claude-opus 5-6' \
          'claude-opus-5-6 [1m]' 'claude-opus-5-6[1m][1m]' 'claude-opus-5-6[1M]' 'claude-' \
          'claude-opus_5_6'; do
  assert_contains "$id: the variant is placed" "$(with_id "$lg" "$id")" "⟩  $id 420.6k"
  assert_eq "a variant of the id refuses, its row alone under the box: $id" \
    "$(with_id "$lg" "$id" | alone "⟩  $id 420.6k" | cls)" "$SR"
done
# The id is bounded (I-1198): a letter after "claude-", and at most 64
# characters without its bracket suffix.
id64="claude-$(printf 'a%.0s' $(seq 57))"; id65="${id64}a"
assert_eq "the 64-character id is 64 characters" "${#id64}" 64
for id in "$id64" "${id64}[1m]"; do
  assert_eq "an id of 64 characters reads empty: ${id:60}" \
    "$(with_id "$lg" "$id" | lb --region --exact-spaces)" 0
done
for id in "$id65" "${id65}[1m]" 'claude-5-6' 'claude-.opus-5-6' 'claude--opus-5-6'; do
  assert_contains "$id: the bad id is placed" "$(with_id "$lg" "$id")" "⟩  $id 420.6k"
  assert_eq "a bad id refuses, its row alone under the box: $id" \
    "$(with_id "$lg" "$id" | alone "⟩  $id 420.6k" | cls)" "$SR"
done

echo "== G16: every background-work label of the harness is a status row (I-1198) =="
# Claude Code 2.1.332 draws "⏵⏵ auto mode on · 2 background tasks · ↓ to manage"
# under an empty composer; the guard knew only "N shells" there, so an idle seat
# with background work was never handed off. bg_row puts a row in the place of
# composer-clear-goal-shell's own background-work row.
BG_FROM='⏵⏵ auto mode on · 1 shell · ↓ to manage$'
bg_row() { sed "s|$BG_FROM|$1|" "$FX/composer-clear-goal-shell.txt"; }
A='⏵⏵ auto mode on · '
M=' · ↓ to manage'
BG_OK=("${A}1 shell$M" "${A}2 shells$M" "${A}10 shells$M" "${A}1 monitor$M" "${A}3 monitors$M"
       "${A}1 shell, 1 monitor$M" "${A}2 shells, 12 monitors$M"
       "${A}1 background agent$M" "${A}2 background agents$M"
       "${A}1 background task$M" "${A}2 background tasks$M"
       "${A}1 scheduled task$M" "${A}3 scheduled tasks$M" "${A}1 team$M" "${A}2 teams$M"
       "${A}1 background dynamic workflow$M" "${A}2 background dynamic workflows$M"
       "${A}1 Artifact comment monitor$M" "${A}2 Artifact comment monitors$M"
       "${A}1 MCP task$M" "${A}2 MCP tasks$M" "${A}1 MCP task · needs your input$M"
       "${A}◇ 1 cloud session$M" "${A}◇ 2 cloud sessions$M"
       "${A}◇ 1 cloud dynamic workflow$M" "${A}◇ 2 cloud dynamic workflows$M"
       "${A}◆ ultraplan ready$M" "${A}◆ ultraplan ready · ↓ to view$M"
       "${A}◇ ultraplan needs your input · ↓ to view$M" "${A}◇ ultraplan$M"
       "${A}dreaming$M" "${A}auto-mode scan$M" "${A}saving memories$M"
       "${A}1 background agent · ↓ to resume subagent"
       "⏸ manual mode on · 2 background tasks$M" "⏸ plan mode on · 2 background tasks$M"
       "⏵⏵ accept edits on · 2 background tasks$M" "⏵⏵ bypass permissions on · 2 background tasks$M"
       "⏵⏵ don't ask on · 2 background tasks$M")
for row in "${BG_OK[@]}"; do
  assert_contains "the row is placed: $row" "$(bg_row "$row")" "  $row"
  assert_eq "an empty composer over it reads empty: $row" "$(bg_row "$row" | lb --exact-spaces)" 0
  assert_eq "a draft over it refuses: $row" \
    "$(bg_row "$row" | sed 's/^❯$/❯ half a sentence/' | lb --exact-spaces)" 1
done
# Through the send guard, as the watcher sends: the incident's row takes /handoff.
setup claude; bg_row "${A}2 background tasks$M" > "$SB/herdr/screen.txt"
out=$(send herdr mux_send_line /handoff)
assert_eq "the incident's row: the empty composer takes /handoff" "${out%% *}" 0
assert_eq "the incident's row: exactly the line is typed" "$(typed)" "RUN /handoff"
sandbox_rm
# Still refused: the row typed in the composer, a word more, words the harness
# never draws, a count and a noun that disagree, a slash command beside it, a
# working session's hint, and a hint that belongs to another label.
row="${A}2 background tasks$M"
assert_eq "the row typed in the composer refuses" \
  "$(bg_row "${A}1 shell$M" | sed "s|^❯\$|❯ $row|" | lb_err --exact-spaces | sed 's/ len=.*//')" \
  "composer-clear: refused class=box-text"
for row in "${A}2 background tasks$M please" "${A}2 background tasks please$M" \
           "${A}2 background widgets$M" "${A}3 things to do$M" "${A}2 shell$M" "${A}1 shells$M" \
           "${A}1 background tasks$M" "${A}2 background task$M" "${A}0 shells$M" \
           "${A}01 shells$M" "${A}1 shell, 2 monitor$M" "${A}1 monitor, 1 shell$M" \
           "/compact ${A}2 background tasks$M" "${A}2 background tasks$M /compact" \
           "${A}2 background tasks · esc to interrupt$M" "${A}2 background tasks · esc to interrupt" \
           "${A}2 background tasks" "${A}2 background tasks · ↓ to view$M" \
           "${A}2 background tasks · needs your input · needs your input$M" \
           "${A}ultraplan ready$M" "${A}◇ ultraplan ready$M" "${A}1 cloud session$M" \
           "${A}◆ 1 cloud session$M" "⏵⏵ some mode on · 2 background tasks$M" \
           "${A}2 background tasks · ↓ to stop"; do
  assert_contains "the row is placed: $row" "$(bg_row "$row")" "  $row"
  assert_eq "an unknown row alone under the box refuses as a status row: $row" \
    "$(bg_row "$row" | alone "  $row" | cls)" "$SR"
done

echo "== G18: the footer's pull-request segment is part of the mode row (I-1204) =="
# Claude Code 2.1.332 draws "⏵⏵ auto mode on · PR #123 · 4 shells · ↓ to manage"
# on a branch with an open pull request; the guard knew nothing between the mode
# and the label, so an idle seat there was never handed off. C is the plain
# mode row, N the same row on a pane too narrow for its key hint.
C='⏵⏵ auto mode on (shift+tab to cycle)'
N='⏵⏵ auto mode on'
PR_OK=("${A}PR #123 · 4 shells$M" "${A}PR #7 · 1 background task$M" "${A}MR !45 · 2 shells$M"
       "${A}gh auth login for PR status · 1 shell$M" "${A}install gh for PR status · 1 shell$M"
       "${A}PR #123 · 1 MCP task · needs your input$M" "${A}PR #123 · ◆ ultraplan ready · ↓ to view$M"
       "${A}PR #123 · 1 background agent · ↓ to resume subagent"
       "${A}← for agents · PR #123 · 4 shells$M" "${A}← 2 agents · 4 shells$M"
       "⏸ plan mode on · PR #123 · 4 shells$M"
       "$C · PR #123" "$C · MR !45" "$C · gh auth login for PR status" "$C · install gh for PR status"
       "$C · PR #123 · ← for agents" "$C · ← for agents · PR #123" "$N · PR #123"
       "$N · PR #123 · ← for agents" "$N · ← for agents · PR #123"
       "$C · ← for agents" "$C · ← 1 agent" "$C · ← 2 agents" "$C · ← 42 agents" "$C · ← 99+ agents"
       "$C · ← 1 done" "$C · ← 12 done" "$C · ← 99+ done")
for row in "${PR_OK[@]}"; do
  assert_contains "the row is placed: $row" "$(bg_row "$row")" "  $row"
  assert_eq "an empty composer over it reads empty: $row" "$(bg_row "$row" | lb --exact-spaces)" 0
  assert_eq "a draft over it refuses: $row" \
    "$(bg_row "$row" | sed 's/^❯$/❯ half a sentence/' | lb_err --exact-spaces | sed 's/ len=.*//')" \
    "composer-clear: refused class=box-text"
  assert_eq "the row typed in the composer refuses: $row" \
    "$(bg_row "$row" | sed "s|^❯\$|❯ $row|" | lb_err --exact-spaces | sed 's/ len=.*//')" \
    "composer-clear: refused class=box-text"
done
# Through the send guard, as the watcher sends: the incident's row takes /handoff.
setup claude; bg_row "${A}PR #123 · 4 shells$M" > "$SB/herdr/screen.txt"
out=$(send herdr mux_send_line /handoff)
assert_eq "the pull-request row: the empty composer takes /handoff" "${out%% *}" 0
assert_eq "the pull-request row: exactly the line is typed" "$(typed)" "RUN /handoff"
sandbox_rm
# Still refused: a segment alone, a badge with no number or a bad one, two
# badges, a segment where the program does not draw it, a word or a slash
# command beside the row, a working session's hint, other words as a segment.
P="${A}PR #123 · 4 shells$M"
for row in "PR #123" "MR !45" "← for agents" "gh auth login for PR status" \
           "${A}PR # · 4 shells$M" "${A}PR #12a · 4 shells$M" "${A}PR 123 · 4 shells$M" \
           "${A}PR #0 · 4 shells$M" "${A}PR #012 · 4 shells$M" "${A}pr #123 · 4 shells$M" \
           "${A}PR !123 · 4 shells$M" "${A}MR #45 · 4 shells$M" \
           "${A}PR #123 · PR #124 · 4 shells$M" "${A}PR #123 · MR !45 · 4 shells$M" \
           "${A}PR #123 · gh auth login for PR status · 4 shells$M" \
           "${A}4 shells · PR #123$M" "${A}4 shells$M · PR #123" "PR #123 · $P" \
           "${A}PR #123 · ← for agents · 4 shells$M" "${A}PR #123 4 shells$M" "${A}PR #123$M" \
           "${A}PR #123 · 4 shells" "$P please" "please $P" "${A}PR #123 please · 4 shells$M" \
           "${A}see PR #123 · 4 shells$M" "${A}fix the test · 4 shells$M" \
           "/compact $P" "$P /compact" "${A}PR #123 · /compact · 4 shells$M" \
           "${A}PR #123 · 4 shells · esc to interrupt$M" "${A}PR #123 · esc to interrupt" \
           "$C · PR #" "$C · PR #12a" "$C · PR 123" "$C · PR #123 · PR #124" "$C · PR #123 please" \
           "$C · PR #123 · esc to interrupt" "$C · PR #123 /compact" "/compact $C · PR #123" \
           "$C · PR #123 · fix the test" "PR #123 · $C" "$N PR #123" "$N" \
           "$C · ← for agents · PR #123 · ← for agents" "$C · ← for agents · ← 2 agents" \
           "$C · PR #123 · 4 shells$M" "$C · ← 0 agents" "$C · ← 1 agents" "$C · ← 2 agent" \
           "$C · ← 100 agents" "$C · ← 0 done" "$C · ← 100 done" "$C · ← done" \
           "$N · ← for agents" "⏵⏵ some mode on · PR #123 · 4 shells$M"; do
  assert_contains "the row is placed: $row" "$(bg_row "$row")" "  $row"
  assert_eq "an unknown row alone under the box refuses as a status row: $row" \
    "$(bg_row "$row" | alone "  $row" | cls)" "$SR"
done

echo "== G17: Claude's context notices at the right end of the status row (I-1198) =="
# "58% context used" was read live at the right end of the status row of an idle
# seat and refused as a row of typed text. cn_row puts a notice where
# composer-live-credits has its credits notice, after $2 pad spaces: under 24
# glue it to the status line, 24 or more split it off (GLUE_SPACES).
cn_row() { sed "s|\[!primary\] *$NOTICE\$|[!primary]$2$1|" "$cr"; }
GOALM="◎ /goal active (5d)"
CN_OK=("58% context used" "0% context used" "100% context used"
       "58% context used · /model opus[1m]" "58% context used · /model sonnet[1m]"
       "12% until auto-compact" "100% until auto-compact" "12% until auto-compact · /model opus[1m]"
       "auto-compact next" "auto-compact next · /model sonnet[1m]"
       "Context low (8% remaining)" "Context low (8% remaining) · /compact to free up space"
       "Context low (8% remaining) · /model opus[1m]" "58% context used · $GOALM"
       "Context low (8% remaining) · /compact to free up space · $GOALM"
       "~50k uncached · /clear to start fresh" "~526k uncached · /clear to start fresh"
       "~1052k uncached · /clear to start fresh")
for n in "${CN_OK[@]}"; do
  for pad in 1 23 30; do
    sp=$(printf '%*s' "$pad" '')
    assert_contains "pad $pad: the notice is placed: $n" "$(cn_row "$n" "$sp")" "[!primary]$sp$n"
    assert_eq "pad $pad: an empty composer reads empty: $n" \
      "$(cn_row "$n" "$sp" | lb --region --harness claude --exact-spaces)" 0
    assert_eq "pad $pad: a draft over it refuses: $n" \
      "$(cn_row "$n" "$sp" | sed $'s/^❯ $/❯ half a sentence/' |
         lb_err --region --harness claude --exact-spaces | sed 's/ len=.*//')" \
      "composer-clear: refused class=box-text"
  done
done
n="58% context used"
assert_eq "the notice typed in the composer refuses as box text" \
  "$(twin composer-live-credits "$n" | lb_err --region --harness claude --exact-spaces |
     sed 's/ len=.*//')" "composer-clear: refused class=box-text"
# Still refused, glued and split off: a percent over 100 or without "%", a
# decimal, other words after the " · ", prose beside the notice, and the
# uncached notice in a form the harness does not draw (the inferred
# "526.4k uncached" has no "~" and a decimal; under 50k it is not drawn).
for n in "101% context used" "58 context used" "58.5% context used" "058% context used" \
         "58% context used · /model haiku[1m]" "58% context used · please" \
         "58% context used · /compact to free up space" "58% context used and prose" \
         "some prose 58% context used" "0% until auto-compact" "101% until auto-compact" \
         "auto-compact next · /compact to free up space" "auto-compact now" \
         "Context low (101% remaining)" "Context low (8%) remaining" "Context low (8 remaining)" \
         "Context low (8% remaining) · /clear" "Context low (8% remaining) · prose" \
         "526.4k uncached · /clear to start fresh" "~526.4k uncached · /clear to start fresh" \
         "~49k uncached · /clear to start fresh" "~526k uncached" \
         "~526k uncached · /compact to free up space" "~526k uncached · /clear to start fresh · $GOALM" \
         "58% context used · prose · $GOALM" "/compact 58% context used"; do
  for pad in 1 30; do
    sp=$(printf '%*s' "$pad" '')
    assert_contains "pad $pad: the row is placed: $n" "$(cn_row "$n" "$sp")" "[!primary]$sp$n"
    assert_eq "pad $pad: an unknown notice, its row alone, refuses as a status row: $n" \
      "$(cn_row "$n" "$sp" | alone "$n" | cls --harness claude)" "$SR"
  done
done

echo "== G19: a rule glued to the indented row after it is still the box's rule (I-1208) =="
# herdr's unwrapped read glued the box's lower rule to the status row, which is
# indented by three spaces. The rule was not split off, so the guard found no box
# and the seat was never served. gs prints a screen of these rows; its rows are
# built here, on a pane 220 columns wide.
RL=$(printf '─%.0s' $(seq 220)); DR=$(printf '─%.0s' $(seq 40))   # the box's rule, a draft's rule
TL="$(printf '─%.0s' $(seq 210)) my-seat ─"                       # a titled upper rule
PR="❯$NBSP"
SL='   🔴 AUTO-HANDOFF: ARMED  ⟨cc:0a1b2c3d⟩  claude-opus-5-6[1m] 0 (0.0%)  demo@master* [!primary]'
MR='  ⏵⏵ auto mode on (shift+tab to cycle)'
RN="$(printf '%*s' 60 '')◎ /goal active (5d)"                     # a right-aligned notice
gs() { printf '%s\n' "● Done." "" "$@"; }
# The verdict on the screen of rows $@: "clear", or the class of the refusal.
gv() { gs "$@" | python3 "${GUARD:-$SKILL_DIR/bin/limit-banner.py}" --composer-clear --region \
         --harness "${GH:-claude}" --exact-spaces 2>&1 >/dev/null |
         sed 's/.*class=\([a-z-]*\) .*/\1/' | grep . || echo clear; }
assert_eq "control: the screen with its line breaks" "$(gv "$RL" "$PR" "$RL" "$SL" "$MR")" clear
assert_eq "lower rule + status row" "$(gv "$RL" "$PR" "$RL$SL" "$MR")" clear
assert_eq "lower rule + status row with a right-aligned notice" "$(gv "$RL" "$PR" "$RL$SL$RN" "$MR")" clear
assert_eq "lower rule + mode row, no status row between" "$(gv "$RL" "$PR" "$RL$MR")" clear
assert_eq "upper rule + prompt, lower rule + status row" "$(gv "$RL$PR" "$RL$SL" "$MR")" clear
assert_eq "titled upper rule, lower rule + status row" "$(gv "$TL" "$PR" "$RL$SL" "$MR")" clear
assert_eq "upper rule + an indented prompt" "$(gv "$RL  $PR" "$RL$SL" "$MR")" clear
assert_eq "titled upper rule + prompt" "$(gv "$TL$PR" "$RL" "$SL" "$MR")" clear
assert_eq "a rule and text in the conversation above" "$(gv "$DR   text" "$RL" "$PR" "$RL$SL" "$MR")" clear
assert_eq "codex: a glued rule in the conversation above" \
  "$(GH=codex gv "$RL   text" "" "› Ask Codex to do anything" "" \
     "  model-x high · ~/Code/demo · Context 18% used · thread" "  ← for agents · ? for shortcuts")" clear
# Through the send guard, which wants the session's own tag on the screen.
OWN="$RL${SL/0a1b2c3d/$SID}"
setup claude; gs "$RL" "$PR" "$OWN" "$MR" > "$SB/herdr/screen.txt"
out=$(send herdr mux_send_line /handoff)
assert_eq "the glued screen's empty composer takes /handoff" "${out%% *}" 0
assert_eq "the glued screen: exactly the line is typed" "$(typed)" "RUN /handoff"
sandbox_rm
setup claude; gs "$RL" "${PR}draft" "$OWN" "$MR" > "$SB/herdr/screen.txt"
out=$(send herdr mux_send_line /handoff)
assert_eq "a draft on the glued screen refuses /handoff" "${out%% *}" 3
assert_contains "a draft on the glued screen: the refusal names the composer" "$out" composer-busy
assert_eq "a draft on the glued screen: nothing typed" "$(typed)" ""
sandbox_rm
# The second joint: the status row or its right-aligned notice, glued to the
# mode row. NM is what the guard sees of it once the padding is split off.
SN="$SL$(printf '%*s' 99 '')◎ /goal active (13d)"
NM="◎ /goal active (13d)  $MR"
jv() { gv "$RL" "$PR" "$RL" "  $1"; }   # an empty box over row $1 alone
assert_eq "notice + mode row" "$(gv "$RL" "$PR" "$RL" "$SN  $MR")" clear
assert_eq "both joints on one screen" "$(gv "$RL" "$PR" "$RL$SN  $MR")" clear
assert_eq "status row + mode row, no notice" "$(gv "$RL" "$PR" "$RL" "$SL  $MR")" clear
assert_eq "status row + mode row, both joints" "$(gv "$RL" "$PR" "$RL$SL$MR")" clear
assert_eq "status row with a near notice + mode row" "$(gv "$RL" "$PR" "$RL$SL   ${NM}")" clear
assert_eq "notice + mode row with background work" \
  "$(jv "$GOALM  ⏵⏵ auto mode on · 2 background tasks · ↓ to manage")" clear
assert_eq "both joints: a draft" "$(gv "$RL" "${PR}draft" "$RL$SN  $MR")" box-text
assert_eq "both joints: a draft of spaces" "$(gv "$RL" "$PR   " "$RL$SN  $MR")" box-space
assert_eq "the joined row typed in the input line" "$(gv "$RL" "$PR$NM" "$RL$SN  $MR")" box-text
assert_eq "the joined row typed on a later input row" \
  "$(gv "$RL" "$PR" "  $NM" "$RL$SN  $MR")" box-text
for row in "$GOALM  word  $MR" "$GOALM word$MR" "some unknown notice  $MR" "$GOALM  ⏵⏵ some mode on" \
           "$GOALM  $MR and prose" "$GOALM  $MR  $MR" "${MR#  }  $MR" "$GOALM${MR#  }" "$GOALM ${MR#  }" \
           "$GOALM"$'\t'"${MR#  }" "$GOALM$NBSP$NBSP${MR#  }" "${MR#  }  $GOALM" "$GOALM  $GOALM" \
           "$GOALM  $MR · esc to interrupt" "$GOALM  ⏵⏵ auto mode on · esc to interrupt" "❯ $GOALM  $MR"; do
  assert_eq "a joined row that is not notice, indent, mode row: $row" "$(jv "$row")" status-row
done
setup claude; gs "$RL" "$PR" "$RL${SN/0a1b2c3d/$SID}  $MR" > "$SB/herdr/screen.txt"
out=$(send herdr mux_send_line /handoff)
assert_eq "both joints: the empty composer takes /handoff" "${out%% *}" 0
assert_eq "both joints: exactly the line is typed" "$(typed)" "RUN /handoff"
sandbox_rm
# Still refused over the glued screen, each with its class.
assert_eq "a one-word draft" "$(gv "$RL" "${PR}draft" "$RL$SL" "$MR")" box-text
assert_eq "a draft of spaces alone" "$(gv "$RL" "$PR   " "$RL$SL" "$MR")" box-space
assert_eq "a draft of a tab alone" "$(gv "$RL" "$PR"$'\t' "$RL$SL" "$MR")" box-space
assert_eq "a draft of a newline alone" "$(gv "$RL" "$PR" "  " "$RL$SL" "$MR")" box-space
assert_eq "an unknown row glued to the rule, alone" "$(gv "$RL" "$PR" "$RL   some words")" status-row
assert_eq "an unknown row glued to the rule, over the mode row" \
  "$(gv "$RL" "$PR" "$RL   some words" "$MR")" clear
assert_eq "an open dialog under a glued rule" \
  "$(gv "$RL Bash command" "   make demo" " Do you want to proceed?" " ❯ 1. Yes" "   2. No" " Esc to cancel")" no-box
assert_eq "a menu inside the box" "$(gv "$RL" " ❯ 1. Yes" "   2. No" "$RL$SL" "$MR")" no-box
assert_eq "a draft after a glued titled rule" "$(gv "$TL${PR}draft" "$RL$SL" "$MR")" box-text
assert_eq "a draft that ends in a rule and a glyph, after a glued titled rule" \
  "$(gv "$TL${PR}draft ─❯ " "$RL$SL" "$MR")" box-text
assert_eq "a draft under a rule in the conversation" \
  "$(gv "$DR   text" "$RL" "${PR}draft" "$RL$SL" "$MR")" box-text
# A draft that holds a long rule, spaces and a copy of the status row.
assert_eq "that draft on the first input row" "$(gv "$RL" "$PR$DR$SL" "$RL$SL" "$MR")" box-text
assert_eq "that draft on the first row, no lower rule" "$(gv "$RL" "$PR$DR$SL" "$SL" "$MR")" no-box
assert_eq "that draft on a later row" "$(gv "$RL" "${PR}draft" "  $DR$SL" "$RL$SL" "$MR")" box-text
assert_eq "that draft under an empty first row" "$(gv "$RL" "$PR" "  $DR$SL" "$RL$SL" "$MR")" box-text
assert_eq "that draft under an empty first row, no lower rule" \
  "$(gv "$RL" "$PR" "  $DR$SL" "$SL" "$MR")" no-box
assert_eq "that draft under an empty first row, the lower rule cut off" \
  "$(gv "$RL" "$PR" "  $DR$SL" "──────────$SL" "$MR")" no-box
# A draft row of a rule and a prompt glyph is not the box's upper rule.
assert_eq "a draft row: rule, glyph" "$(gv "$RL" "${PR}draft" "  $DR❯" "$RL$SL" "$MR")" box-text
assert_eq "a draft row: rule, spaces, glyph" "$(gv "$RL" "${PR}draft" "  $DR  ❯" "$RL$SL" "$MR")" box-text
assert_eq "the same at column 0" "$(gv "$RL" "${PR}draft" "$DR  ❯" "$RL$SL" "$MR")" box-text
assert_eq "a draft row: titled rule, glyph" "$(gv "$RL" "${PR}draft" "  $DR x ─❯" "$RL$SL" "$MR")" box-text
PADDED="  x$(printf '%*s' 30 '')$DR x ─❯"
assert_eq "a draft row: text, a pad, titled rule, glyph" \
  "$(gv "$RL" "${PR}draft" "$PADDED" "$RL$SL" "$MR")" box-text
# Only plain spaces are the row's indent; and with no lower rule there is no box.
for gap in $'\t' $'\xe3\x80\x80' "$NBSP" $' \t '; do
  assert_eq "other whitespace between the rule and the row: $(printf '%s' "$gap" | od -An -tx1)" \
    "$(gv "$RL" "$PR" "$RL$gap${SL#   }" "$MR")" no-box
done
# A draft's own rule row and "❯" row read as an empty box inside the real one.
assert_eq "draft rows: a rule, a glyph" "$(gv "$RL" "${PR}draft" "  $DR" "  ❯" "$RL$SL" "$MR")" box-text
assert_eq "the same, with the screen's line breaks" \
  "$(gv "$RL" "${PR}draft" "  $DR" "  ❯" "$RL" "$SL" "$MR")" box-text
assert_eq "the same, two rules, under a titled rule" \
  "$(gv "$TL${PR}draft" "  $DR" "  more" "  $DR❯" "$RL$SL" "$MR")" box-text
assert_eq "the same, a status row's copy under the draft's first rule" \
  "$(gv "$RL" "${PR}draft" "  $DR" "$SL" "  $DR❯" "$RL$SL" "$MR")" box-text
assert_eq "draft rows: text run into a rule, a glyph" \
  "$(gv "$RL" "${PR}draft" "  bar$DR" "  ❯" "$RL$SL" "$MR")" box-text
# The search for the real upper rule stops at an older box and at the talk.
assert_eq "an older box just above, then the empty box" \
  "$(gv "$RL" "${PR}old" "$RL$SL" "$MR" "$RL" "$PR" "$RL$SL" "$MR")" clear
assert_eq "an earlier prompt under a rule, a reply, then the empty box" \
  "$(gv "$RL" "❯ earlier" "● Reply." "$RL" "$PR" "$RL$SL" "$MR")" clear
assert_eq "an earlier command under a rule, its result, then the empty box" \
  "$(gv "$RL" "❯ /demo" "  ⎿  Result." "$RL" "$PR" "$RL$SL" "$MR")" clear
# A draft's rule is no lower edge where the real one is missing.
assert_eq "a draft row that is a rule, no lower rule" "$(gv "$RL" "$PR" "  $DR" "$SL" "$MR")" no-box
assert_eq "a draft row: text, a pad, a rule, a status row; no lower rule" \
  "$(gv "$RL" "$PR" "${PADDED% x ─❯}$SL" "$SL" "$MR")" no-box
assert_eq "no lower rule at all" "$(gv "$RL" "$PR" "$SL" "$MR")" no-box
assert_eq "text, spaces, then the upper rule on one row" "$(gv "text  $RL" "$PR" "$RL" "$SL" "$MR")" no-box
assert_eq "the prompt, a space, then the lower rule on one row" "$(gv "$RL" "❯ $RL" "$SL" "$MR")" no-box

echo "== G20: an edge of the box is a rule at column 0 (I-1208) =="
# The harness (2.1.332, drawn on a private terminal 24, 80 and 200 columns wide)
# puts every row of a draft at column 2 or more: a typed or pasted newline, a
# wrapped line, a tab, wide characters. It wraps a line 2 columns before the
# pane's edge, so no row of a draft fills the pane and glues to the next.
xr() { local i; for i in $(seq "$1"); do printf '  x%s\n' "$i"; done; }   # $1 draft rows
mapfile -t X11 < <(xr 11); mapfile -t X12 < <(xr 12); mapfile -t X13 < <(xr 13); mapfile -t X30 < <(xr 30)
# The six forms of a draft with a rule and a lone "❯" of its own.
assert_eq "draft: a result mark, a rule, a glyph" \
  "$(gv "$RL" "${PR}hello" "  ⎿  out" "  $DR" "  ❯" "$RL" "$SL" "$MR")" box-text
assert_eq "the same, the rows under the box glued" \
  "$(gv "$RL" "${PR}hello" "  ⎿" "  $DR" "  ❯" "$RL$SN  $MR")" box-text
assert_eq "draft: a pasted bullet and result, a rule, a glyph" \
  "$(gv "$RL" "${PR}look:" "  ● Bash(ls)" "    ⎿  a" "  $DR" "  ❯" "$RL" "$SL" "$MR")" box-text
assert_eq "draft: 11 rows, a rule, a glyph" \
  "$(gv "$RL" "${PR}a" "${X11[@]}" "  $DR" "  ❯" "$RL" "$SL" "$MR")" no-box
assert_eq "draft: 13 rows, a rule, a glyph" \
  "$(gv "$RL" "${PR}a" "${X13[@]}" "  $DR" "  ❯" "$RL" "$SL" "$MR")" no-box
assert_eq "draft: a rule at column 0, a status row's copy, an indented rule, a glyph" \
  "$(gv "$RL" "${PR}hello" "$RL" "$SL" "  $DR" "  ❯" "$RL" "$SL" "$MR")" no-box
# More forms of a draft.
for n in 12 13 30; do
  declare -n X="X$n"
  assert_eq "draft: $n rows, no rule" "$(gv "$RL" "${PR}a" "${X[@]}" "$RL" "$SL" "$MR")" no-box
done
assert_eq "draft: 12 rows, a titled indented rule, a glyph" \
  "$(gv "$RL" "${PR}a" "${X12[@]}" "  $DR my-seat ─" "  ❯" "$RL$SL" "$MR")" no-box
assert_eq "draft: 12 rows, an indented rule and a glyph on one row" \
  "$(gv "$RL" "${PR}a" "${X12[@]}" "  $DR❯" "$RL$SL" "$MR")" no-box
assert_eq "draft: 12 rows, a titled indented rule and a glyph on one row" \
  "$(gv "$RL" "${PR}a" "${X12[@]}" "  $DR my-seat ─❯" "$RL$SL" "$MR")" no-box
assert_eq "draft: 12 rows, text, a pad and a rule on one row, a glyph" \
  "$(gv "$RL" "${PR}a" "${X12[@]}" "${PADDED% x ─❯}" "  ❯" "$RL$SL" "$MR")" no-box
assert_eq "a long draft scrolled in its box, a rule, a glyph" \
  "$(gv "─── ↑ 32 more $DR" "  q1" "  $DR" "  ❯" "$RL" "$SL" "$MR")" no-box
assert_eq "shell mode: a rule, a glyph" "$(gv "$RL" "! echo hi" "  $DR" "  ❯" "$RL" "$SL" "$MR")" no-box
assert_eq "an indented rule is no upper edge" "$(gv "  $RL" "$PR" "$RL" "$SL" "$MR")" no-box
assert_eq "a padded prompt row, a rule that is not at column 0" \
  "$(gv "$RL" "$PR$(printf '%*s' 30 '')$DR" "$SL" "$MR")" no-box
# A draft's own rule at column 0, which the harness does not draw: refused.
assert_eq "draft: a rule at column 0, a glyph" \
  "$(gv "$RL" "${PR}draft" "$RL" "❯" "$RL" "$SL" "$MR")" box-text
assert_eq "the same under a result mark" \
  "$(gv "$RL" "${PR}draft" "  ⎿  out" "$RL" "❯" "$RL" "$SL" "$MR")" box-text
# Empty boxes: a row of the conversation, or the padded prompt row, that fills
# the pane and is glued to the rule after it; a box quoted in a reply.
FULL="  $(printf 'w%.0s' $(seq 218))"
assert_eq "a full row glued to the upper rule" "$(gv "$FULL$RL" "$PR" "$RL$SL" "$MR")" clear
assert_eq "a full row of wide characters glued to the upper rule" \
  "$(gv "  $(printf '漢%.0s' $(seq 109))$RL" "$PR" "$RL$SL" "$MR")" clear
assert_eq "the padded prompt row glued to the lower rule (a read that keeps padding)" \
  "$(gs "$RL" "$PR$(printf '%*s' 218 '')$RL" "$SL" "$MR" | lb)" 0
assert_eq "a box quoted in a reply, then the empty box" \
  "$(gv "  $DR" "  ❯ quoted" "  $DR" "$RL" "$PR" "$RL$SL" "$MR")" clear
assert_eq "an earlier command and its result, no rule above" \
  "$(gv "❯ /demo" "  ⎿  Result." "$RL" "$PR" "$RL$SL" "$MR")" clear

echo "== G21: a rule glued to a row whose width is not sure (I-1208) =="
# A terminal draws each of these signs in two columns, but one code point at a
# time they count as one, three or four. The harness (2.1.332) counts two as well,
# and wraps a draft 4 columns before the pane's edge: a pasted or typed run of
# rule signs, one, two and three panes long, on panes of 24 to 269 columns, is
# never drawn as a run of more than the pane's width less 4.
SIGNS=("⚠️" "✔️" "❤️" "👩‍💻" "1️⃣" "👍🏽")
sp() { printf '%*s' "$1" ''; }                                  # $1 spaces
rep() { local i; for i in $(seq "$2"); do printf '%s' "$1"; done; }   # $1, $2 times
for s in "${SIGNS[@]}"; do
  ROW="  $s built$(sp 210)"                                     # a row padded to the pane's edge
  TS="$(rep ─ 210) $s seat ─"                                   # a titled rule that holds the sign
  assert_eq "$s in the row over the upper rule, split" "$(gv "$ROW" "$RL" "$PR" "$RL$SL" "$MR")" clear
  assert_eq "$s in the row over the upper rule, glued" "$(gv "$ROW$RL" "$PR" "$RL$SL" "$MR")" clear
  assert_eq "$s in the same row, the prompt glued too" "$(gv "$ROW$RL$PR" "$RL$SL" "$MR")" clear
  assert_eq "a full row of $s glued to the upper rule" \
    "$(gv "  $(rep "$s" 109)$RL" "$PR" "$RL$SL" "$MR")" clear
  assert_eq "$s in the row glued to a titled rule" "$(gv "$ROW$TL" "$PR" "$RL$SL" "$MR")" clear
  assert_eq "$s in the title, the rule split" "$(gv "$TS" "$PR" "$RL$SL" "$MR")" clear
  assert_eq "$s in the title, the rule glued to the prompt" "$(gv "$TS$PR" "$RL$SL" "$MR")" clear
  assert_eq "$s in the title, the rule glued to a plain row" \
    "$(gv "  built$(sp 213)$TS" "$PR" "$RL$SL" "$MR")" clear
  assert_eq "$s in the title and in the row glued to it" "$(gv "$ROW$TS" "$PR" "$RL$SL" "$MR")" clear
  assert_eq "$s in a row glued to a reply's bullet, under an earlier prompt" \
    "$(gv "$RL" "❯ earlier" "$ROW● Reply." "$RL" "$PR" "$RL$SL" "$MR")" clear
  assert_eq "$s in the row over a glued box, in a read that keeps padding" \
    "$(gs "$ROW$RL$PR$(sp 218)$RL" "$SL" "$MR" | lb)" 0
  # Drafts: the row over the lower rule is the prompt row.
  assert_eq "draft: $s in a full row glued to the lower rule" \
    "$(gv "$RL" "$PR$s built$(sp 210)$RL" "$SL" "$MR")" box-text
  assert_eq "draft: a full row of $s glued to the lower rule" \
    "$(gv "$RL" "$PR$(rep "$s" 109)$RL" "$SL" "$MR")" box-text
  assert_eq "draft: $s, a pad and a rule on one row, a glyph" \
    "$(gv "$RL" "${PR}a" "${X12[@]}" "  $(rep "$s" 40)$(sp 30)$DR" "  ❯" "$RL$SL" "$MR")" no-box
  assert_eq "draft: $s, a pad and a rule titled with it on one row, a glyph" \
    "$(gv "$RL" "${PR}a" "${X12[@]}" "  $(rep "$s" 25)$(sp 30)$(rep ─ 20) $(rep "$s" 50) ─" "  ❯" \
       "$RL$SL" "$MR")" no-box
  assert_eq "a long draft scrolled in its box: that row, glued to the upper rule" \
    "$(gv "$RL  x$(sp 30)$(rep ─ 20) $(rep "$s" 70) ─" "  ❯" "$RL$SL" "$MR")" no-box
done
# A draft row of signs that take no column of their own, which count for nothing.
for s in $'\u1161' $'\u0915\u094d\u0937' $'\u0915\u093e' $'a\u00ad' $'\U1F3FD'; do
  assert_eq "draft: $(printf '%s' "$s" | od -An -tx1), a pad, a titled rule on one row, a glyph" \
    "$(gv "$RL" "${PR}a" "${X12[@]}" "  $(rep "$s" 60)$(sp 24)$(rep ─ 20) $(rep "👍🏽" 40) ─" "  ❯" \
       "$RL$SL" "$MR")" no-box
done
# A box quoted in a reply, its short rule glued to a full row, is no edge.
assert_eq "a quoted box glued to a full row, then the empty box" \
  "$(gv "  built$(sp 213)  $DR" "  ❯ quoted" "  $DR" "$RL" "$PR" "$RL$SL" "$MR")" clear
assert_eq "the same, the full row with a sign" \
  "$(gv "  ⚠️ built$(sp 210)  $DR" "  ❯ quoted" "  $DR" "$RL" "$PR" "$RL$SL" "$MR")" clear
# The upper rule run into the draft's first row on the screen, which ends in a rule
# sign: together they read as one titled rule.
UP="─── ↑ 32 more $(rep ─ 206)"                                  # the upper rule of a scrolled box
for s in "" "${SIGNS[@]}"; do
  TS="$(rep ─ 210) ${s:-xx} seat ─"
  for d in "$DR" "x ─" "$s ${DR}x $DR"; do
    assert_eq "draft: the upper rule run into a row, a glyph: $s ${d:0:3}" \
      "$(gv "$UP  $d" "  ❯" "$RL$SL" "$MR")" no-box
    assert_eq "the same, a full row before the rule: $s ${d:0:3}" \
      "$(gv "  $s$(sp 218)$UP  $d" "  ❯" "$RL$SL" "$MR")" no-box
    assert_eq "draft: a titled rule run into its first row, a glyph: $s ${d:0:3}" \
      "$(gv "  $s$(sp 218)$TS$PR$d" "  ❯" "$RL$SL" "$MR")" no-box
  done
  assert_eq "shell mode: a titled rule run into its first row, a glyph: $s" \
    "$(gv "  $s$(sp 218)$TS! $DR" "  ❯" "$RL$SL" "$MR")" no-box
done
# A reply's row of rule signs that fills the pane, run into the upper rule.
TS="$(rep ─ 210) ⚠️ seat ─"
assert_eq "an indented row of rule signs glued to the upper rule" \
  "$(gv "  $(rep ─ 218)$RL" "$PR" "$RL$SL" "$MR")" clear
assert_eq "the same row glued to a titled rule" \
  "$(gv "  $(rep ─ 218)$TS" "$PR" "$RL$SL" "$MR")" clear
assert_eq "two such rows, text at the end, glued to a titled rule" \
  "$(gv "  $(rep ─ 218)  $(rep ─ 100) x ⚠️$(sp 15)$(rep ─ 97)$TS" "$PR" "$RL$SL" "$MR")" clear
assert_eq "rows that start and end in rule signs glued to the upper rule and the prompt" \
  "$(gv "  $(rep ─ 218)  $(rep ─ 100)a$(sp 14)⚠️x$(sp 20)$(rep ─ 80)$RL$PR" "$RL$SL" "$MR")" clear

echo "== G22: an earlier command on more than one row; a title with a rule sign (I-1208) =="
# An earlier command's result mark stands under its last row. The harness draws a
# plain space after an earlier prompt's glyph and a no-break space after the live one.
BOX=("$RL" "$PR" "$RL$SL" "$MR")
DBOX=("$RL" "${PR}draft" "$RL$SL" "$MR")
C2=("❯ /demo write the text and then" "  file it" "  ⎿  Done")
C3=("❯ /demo a" "  b" "  c" "  ⎿  Done" "     more")
C4=("❯ /demo a" "  b" "  c" "  d" "  ⎿  Done")
for up in "$RL" "$TL"; do
  t=plain; [ "$up" = "$RL" ] || t=titled
  for n in 2 3 4; do
    declare -n CMD="C$n"
    assert_eq "a command on $n rows under a $t rule, then the empty box" \
      "$(gv "$up" "${CMD[@]}" "${BOX[@]}")" clear
    assert_eq "a command on $n rows under a $t rule, then a draft" \
      "$(gv "$up" "${CMD[@]}" "${DBOX[@]}")" box-text
    assert_eq "draft: a rule at column 0, a command on $n rows, a rule, a glyph; $t upper rule" \
      "$(gv "$up" "${PR}draft" "$RL" "${CMD[@]}" "$RL" "❯" "$RL$SL" "$MR")" box-text
    assert_eq "the same, indented" \
      "$(gv "$up" "${PR}draft" "  $DR" "${CMD[@]/#/  }" "  $DR" "  ❯" "$RL$SL" "$MR")" box-text
    assert_eq "the same at column 0, a plain space after the live glyph" \
      "$(gv "$up" "❯ draft" "$RL" "${CMD[@]}" "$RL" "❯" "$RL$SL" "$MR")" box-text
  done
  assert_eq "two commands on more rows under a $t rule, then the empty box" \
    "$(gv "$up" "${C2[@]}" "$up" "${C3[@]}" "${BOX[@]}")" clear
  # Its rows are those of a draft with a plain space after the glyph: refused.
  assert_eq "an earlier prompt that is no command, a result, a command under a $t rule, then a box" \
    "$(gv "$up" "❯ earlier" "  ⎿  Interrupted" "$up" "${C2[@]}" "${BOX[@]}")" box-text
done
# An earlier command with no result. Its rule and rows are those of a draft that ends
# in a rule and a glyph, so in range the empty box refuses. A bullet under it, no rule
# over it, or 11 rows and more, and the box is served. Main answers the same.
N3=("❯ /demo a" "  b" "  c"); N5=("${N3[@]}" "  d" "  e"); N12=("❯ /demo a" "${X11[@]}")
for up in "$RL" "$TL"; do
  t=plain; [ "$up" = "$RL" ] || t=titled
  for n in 3 5 12; do
    declare -n CMD="N$n"
    want=box-text; [ "$n" -lt 11 ] || want=clear
    assert_eq "a command on $n rows, no result, under a $t rule, then the empty box" \
      "$(gv "$up" "${CMD[@]}" "${BOX[@]}")" "$want"
    assert_eq "the same, then a draft" "$(gv "$up" "${CMD[@]}" "${DBOX[@]}")" box-text
    assert_eq "the same with a bullet under it, then the empty box" \
      "$(gv "$up" "${CMD[@]}" "● Reply." "${BOX[@]}")" clear
    assert_eq "the same with a bullet under it, then a draft" \
      "$(gv "$up" "${CMD[@]}" "● Reply." "${DBOX[@]}")" box-text
  done
  # Main serves this one: it stops at the result mark, which a draft can hold too.
  assert_eq "a command with no result, one with a result, under a $t rule, then the empty box" \
    "$(gv "$up" "${N3[@]}" "$up" "${C2[@]}" "${BOX[@]}")" box-text
done
assert_eq "a command on 3 rows, no result, no rule over it, then the empty box" \
  "$(gv "${N3[@]}" "${BOX[@]}")" clear
assert_eq "the same, then a draft" "$(gv "${N3[@]}" "${DBOX[@]}")" box-text
assert_eq "draft: a command on two rows and a result, a rule, a glyph" \
  "$(gv "$RL" "$PR/demo a" "  b" "  ⎿  out" "$RL" "❯" "$RL$SL" "$MR")" box-text
assert_eq "draft: a result mark, a rule, a command with its result, a rule, a glyph" \
  "$(gv "$RL" "${PR}draft" "  ⎿  out" "$RL" "${C2[@]}" "$RL" "❯" "$RL$SL" "$MR")" box-text
assert_eq "draft: a command with no result of its own over a command with one" \
  "$(gv "$RL" "❯ /demo" "$RL" "${C2[@]}" "$RL" "❯" "$RL$SL" "$MR")" box-text
assert_eq "draft: 30 rows, a rule, a command with its result, a rule, a glyph" \
  "$(gv "$RL" "${PR}a" "${X30[@]}" "$RL" "${C2[@]}" "$RL" "❯" "$RL$SL" "$MR")" box-text
assert_eq "shell mode: a rule, a command with its result, a rule, a glyph" \
  "$(gv "$RL" "! echo hi" "$RL" "${C2[@]}" "$RL" "❯" "$RL$SL" "$MR")" no-box
# A titled rule takes one pane, so a rule sign in the title stands before its edge.
IND="  $(rep ─ 218)"                                             # a reply's row of rule signs
for name in "a ─  b" "x ─! y"; do
  TJ="$(rep ─ $((217 - ${#name}))) $name ─"
  assert_eq "title [$name]: one pane wide" "${#TJ}" 220
  assert_eq "title [$name]" "$(gv "$TJ" "$PR" "$RL" "$SL" "$MR")" clear
  assert_eq "title [$name], a draft" "$(gv "$TJ" "${PR}draft" "$RL" "$SL" "$MR")" box-text
  assert_eq "title [$name], glued to a full row" "$(gv "  built$(sp 213)$TJ" "$PR" "$RL$SL" "$MR")" clear
  assert_eq "title [$name], glued to a row of rule signs" "$(gv "$IND$TJ" "$PR" "$RL$SL" "$MR")" clear
  assert_eq "title [$name], over a command on two rows" "$(gv "$TJ" "${C2[@]}" "${BOX[@]}")" clear
  assert_eq "title [$name], run into a draft's prompt row, a glyph" \
    "$(gv "$TJ${PR}x ─" "  ❯" "$RL$SL" "$MR")" box-text
  for row in "  $DR" "! x ─"; do
    assert_eq "title [$name], run into a draft's row, a glyph: ${row:0:4}" \
      "$(gv "$TJ$row" "  ❯" "$RL$SL" "$MR")" no-box
    assert_eq "the same after a full row: ${row:0:4}" \
      "$(gv "  built$(sp 213)$TJ$row" "  ❯" "$RL$SL" "$MR")" no-box
  done
  # The live limit banner is read above the same box.
  LB=$(rep ─ $((57 - ${#name})))
  banner() { # $1 = the input row; the live banner's screen under that title
    awk -v up="$LB $name ─" -v row="$1" '/^─/ && !n++ { print up; next } /^❯/ { print row; next } { print }' \
      "$FX/limit-live.txt"
  }
  assert_eq "title [$name]: the live banner is seen" \
    "$(banner "$PR" | python3 "$SKILL_DIR/bin/limit-banner.py" --now "$(date -d '2026-11-17 06:40' +%s)" --live-only)" live
  assert_eq "title [$name], the banner's screen with a draft: refused as text" \
    "$(banner "${PR}draft" | lb_err --exact-spaces | sed 's/ len=.*//')" "composer-clear: refused class=box-text"
done
assert_eq "a title with a rule sign before a prompt glyph, glued to a full row" \
  "$(gv "  built$(sp 213)$(rep ─ 211) a ─❯ b ─" "$PR" "$RL$SL" "$MR")" clear
assert_eq "a short rule run into a rule, a glyph: no title, for it fills no pane" \
  "$(gv "$DR  $DR" "  ❯" "$RL$SL" "$MR")" no-box
# An empty last column that the read does not show: the row before is no pane wide.
assert_eq "draft: the upper rule run into a row, after a full row of wide characters" \
  "$(gv "  x$(rep 漢 108)  built$(sp 213)$UP  $DR" "  ❯" "$RL$SL" "$MR")" no-box
assert_eq "two full rows of rule signs over a command are no edge" \
  "$(gv "$IND$IND" "$RL" "${C2[@]}" "${BOX[@]}")" clear

echo "== G23: the box decides, not the rows under it (I-1485) =="
# While background agents run, Claude Code 2.1.332 draws a list of them under the
# mode row. No row of it is known, so the seat was refused for over an hour. Now an
# empty box with a known row first or second under it is the live composer, and the
# other rows matter only when they can be another composer or a dialog.
WK='  ⏵⏵ auto mode on · 2 background tasks · esc to interrupt · ↓ to manage'   # not a known row
agents() { # $1 = how many agents run, $2 = the seconds on the clock; a window of 5, as drawn
  local i
  [ "$1" -gt 0 ] || return 0
  printf '\n  ● main\n'
  for i in $(seq "$(( $1 < 5 ? $1 : 5 ))"); do
    printf '  ◯ helper-%s  Read the notes%s%ss · ↓ %s.5k tokens\n' "$i" "$(sp 120)" "${2:-6}" "$(( ${2:-6} + i ))"
  done
  [ "$1" -le 5 ] || printf ' ↓ %s more\n' "$(( $1 - 5 ))"
}
# The verdict on a box that holds the rows $2..., over the rows of the array named $1.
under() { local -n rows_=$1; gv "$RL" "${@:2}" "$RL" "${rows_[@]}"; }
# An empty box is clear, and each kind of draft in it refuses with its class.
box_cases() { # $1 = what stands under the box, $2 = the name of the array of its rows
  assert_eq "$1: an empty composer" "$(under "$2" "$PR")" clear
  assert_eq "$1: a draft of one letter" "$(under "$2" "${PR}x")" box-text
  assert_eq "$1: a draft of two rows" "$(under "$2" "${PR}one" "  two")" box-text
  assert_eq "$1: a draft of a blank row" "$(under "$2" "$PR" "  ")" box-space
  assert_eq "$1: a draft of a tab" "$(under "$2" "$PR"$'\t')" box-space
}
for n in 0 1 5 12; do
  mapfile -t U < <(printf '%s\n' "$SL$RN" "$WK"; agents "$n")
  box_cases "$n agents" U
done
mapfile -t U < <(printf '%s\n' "$SL" "$MR" "  ● main"; for i in $(seq 12); do
  printf '  ◯ helper-%s  Read the notes%s6s · ↓ 35.5k tokens\n' "$i" "$(sp 120)"; done)
box_cases "12 agent rows with no window" U
mapfile -t U < <(printf '%s\n' "$SL" "$MR"; for i in $(seq 40); do printf '  row %s\n' "$i"; done)
assert_eq "more rows than the harness can draw there: no box" "$(under U "$PR")" no-box
# One unknown row of each length the refusal log held, first, between and last.
WORDS=$(printf 'amber birch cedar dunes %.0s' $(seq 7))
for n in 50 55 6 117 59 16 39 103 60 102 58 118 116 100 70 140 108; do
  row="  ${WORDS:0:$((n - 1))}z"
  assert_eq "the row holds $n characters" "$(( ${#row} - 2 ))" "$n"
  U=("$SL" "$row" "$MR"); box_cases "an unknown row of $n characters" U
  assert_eq "a row of $n characters over the mode row alone" "$(gv "$RL" "$PR" "$RL" "$row" "$MR")" clear
  assert_eq "a row of $n characters last" "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$row")" clear
done
# The proof is a known row, first or second under the box.
assert_eq "no row under the box" "$(gv "$RL" "$PR" "$RL")" status-row
assert_eq "no row under the box: its length is 0" "$(gs "$RL" "$PR" "$RL" | lb_err | sed 's/:  *a row.*//')" \
  "composer-clear: refused class=status-row len=0"
mapfile -t U < <(agents 2)
assert_eq "an old box with an agent list under it and no status row" "$(under U "$PR")" status-row
assert_eq "the refusal names the first unknown row's length" \
  "$(gs "$RL" "$PR" "$RL" "${U[@]}" | lb_err | sed 's/.*\(len=[0-9]*\):.*/\1/')" len=6
assert_eq "a known row only third" "$(gv "$RL" "$PR" "$RL" "  one" "  two" "$MR")" status-row
# A row that can be another composer, a dialog or another agent's view.
for row in "  ◯ ❯ helper" "❯ ● main" "  ❯ ◯ helper  Read" "  › Ask" "  a word › Ask" "❯ draft" \
           "   1. Go on" "   2. No" "  10. Other" "  ◯ main" "  ◯ main                          ↑ 2 more" \
           "  $DR" "  ──── seat ─" "  a ─── b" "● Done." "later output" $'\tword' "$NBSP word" "  Esc to cancel" \
           "  Enter to select · ↑/↓ to navigate" "  enter to confirm" "  Tab to amend" \
           "  Press Enter to continue" "  Go on? (y/n)" "  Go on? [Y/n]" \
           "  search prompts: fix the" "  no matching prompt: fix the" "  Pasting…" "  Press Ctrl-C again to exit" \
           "  Press Ctrl-C again to detach (session keeps running)" "  listening…" "  keep holding…" \
           "  -- VISUAL LINE -- ⏵⏵ auto mode on" "  ⏵⏵ auto mode on · 2 background tasks · enter to view tasks" \
           "  ↑/↓ to select · enter to view · x to stop" "  ⏵⏵ auto mode on · draft stashed"; do
  assert_eq "a row that can be a composer or a dialog, last: $row" \
    "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$row")" status-row
  assert_eq "the same between the known rows: $row" \
    "$(gv "$RL" "$PR" "$RL" "$SL" "$row" "$MR")" status-row
done
assert_eq "a rule at column 0 under the box" "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$RL")" no-box
assert_eq "a short rule at column 0 under the box" "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$DR")" no-box
assert_eq "a row at column 0, glued to a padded row before it" \
  "$(gv "$RL" "$PR" "$RL" "$SL$(sp $((219 - ${#SL})))later output" "$MR")" status-row
assert_eq "control: the right end of such a row" \
  "$(gv "$RL" "$PR" "$RL" "$SL$(sp 60)later output" "$MR")" clear
assert_eq "a dialog with numbered options under an old box" \
  "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "" " Do you want to proceed?" "   1. Go on" "   2. Stop")" status-row
assert_eq "a dialog with its rule and cursor under an old box" \
  "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$RL" " Bash command" " ❯ 1. Yes" "   2. No" " Esc to cancel")" no-box
# A narrow pane wraps such words over two rows, or three.
for pair in "search|prompts: fix the" "no matching|prompt: fix the" "no|matching prompt: fix the" \
            "↑/↓ to select · enter to|view · x to stop" "Enter|to confirm" "Enter to|select · ↑/↓ to navigate" \
            "Esc to|cancel" "Tab|to amend" "Press Enter to|continue" "Press Ctrl-C|again to exit now" \
            "Press Ctrl-C again to|detach (session keeps running)" "keep|holding…" "--|VISUAL LINE --" \
            "⏵⏵ auto mode on · draft|stashed"; do
  assert_eq "wrapped words, last: $pair" \
    "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "  ${pair%|*}" "  ${pair#*|}")" status-row
  assert_eq "wrapped words with a known row between: $pair" \
    "$(gv "$RL" "$PR" "$RL" "$SL" "  ${pair%|*}" "$MR" "  ${pair#*|}")" status-row
done
assert_eq "words wrapped over three rows" \
  "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "  Press Enter" "  to" "  continue")" status-row
assert_eq "wrapped words: the length is that of the row where they start" \
  "$(gs "$RL" "$PR" "$RL" "$SL" "$MR" "  other words" "  search" "  prompts: x" | lb_err | sed 's/.*\(len=[0-9]*\):.*/\1/')" len=6
assert_eq "control: two rows whose joint makes none of the words" \
  "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "  search" "  the notes" "  to enter")" clear
# A whole copy of the screen: in a tool's output, in a draft, in the conversation.
mapfile -t COPY < <(printf '%s\n' "$RL" "$PR" "$RL" "$SL$RN" "$WK"; agents 2)
assert_eq "a copy in a tool's output, the real composer holds a draft" \
  "$(gv "● Bash(cat screen)" "  ⎿  ${COPY[0]}" "${COPY[@]/#/     }" "" "$RL" "${PR}draft" "$RL" "$SL" "$MR")" box-text
assert_eq "a copy in a tool's output, the real composer is empty" \
  "$(gv "● Bash(cat screen)" "  ⎿  ${COPY[0]}" "${COPY[@]/#/     }" "" "$RL" "$PR" "$RL" "$SL" "$MR")" clear
assert_eq "a copy in a tool's output, a dialog hides the composer" \
  "$(gv "● Bash(cat screen)" "  ⎿  ${COPY[0]}" "${COPY[@]/#/     }" "" "$RL" " Bash command" " ❯ 1. Yes" "   2. No")" no-box
assert_eq "a copy in a draft" "$(gv "$RL" "${PR}see" "${COPY[@]/#/  }" "$RL" "$SL" "$MR")" box-text
assert_eq "a copy in a draft, its first row empty" "$(gv "$RL" "$PR" "${COPY[@]/#/  }" "$RL" "$SL" "$MR")" box-text
assert_eq "a short copy in a draft" "$(gv "$RL" "${PR}see" "  $DR" "  ❯" "  $DR" "  $MR" "$RL" "$SL" "$MR")" box-text
assert_eq "an older box with an agent list, a reply, then a draft" \
  "$(gv "${COPY[@]}" "● Reply." "$RL" "${PR}draft" "$RL" "$SL" "$MR")" box-text
assert_eq "an older box with an agent list, a reply, no composer" "$(gv "${COPY[@]}" "● Reply.")" status-row
# limit-banner.py's words of a dialog are mux-lib.sh's.
assert_eq "each word of MUX_AWAIT_FOOTER_RE is in the reader's pattern" "$(
  # shellcheck disable=SC1091
  re=$(. "$SKILL_DIR/bin/mux-lib.sh"; printf '%s' "$MUX_AWAIT_FOOTER_RE")
  python3 -B -c '
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
src = re.search(r"^FOREIGN_WORDS = .*?\)\"\)$", src, re.M | re.S).group(0)
words = sys.argv[2].split("|")
print(len(words) > 5, [w for w in words if w not in src])' "$SKILL_DIR/bin/limit-banner.py" "$re")" "True []"

# Through the send guard, two reads 30 s apart.
seat() { gs "$RL" "$1" "$RL" "${SL/0a1b2c3d/$SID}$RN" "$WK"; agents "${@:2}"; }   # $1 prompt row, then agents' arguments
two_reads() { # $1 = the second screen's file content; prints the send's answer, then what was typed
  setup claude; seat "$PR" 2 6 > "$SB/herdr/screen.txt"
  printf '%s\n' "$1" > "$SB/herdr/later.txt"; later_at_wait
  out=$(send herdr mux_send_line /handoff)
  printf '%s|%s' "${out%% *}" "$(typed)"
  sandbox_rm
}
assert_eq "two reads, the same screen: the send goes" "$(two_reads "$(seat "$PR" 2 6)")" "0|RUN /handoff"
assert_eq "two reads, another clock and other token counts: the send goes" \
  "$(two_reads "$(seat "$PR" 2 36)")" "0|RUN /handoff"
assert_eq "two reads, one agent ended: the send goes" "$(two_reads "$(seat "$PR" 1 36)")" "0|RUN /handoff"
assert_eq "two reads, all agents ended: the send goes" "$(two_reads "$(seat "$PR" 0)")" "0|RUN /handoff"
assert_eq "two reads, a letter typed between them: refused" "$(two_reads "$(seat "${PR}x" 2 36)")" "3|"
assert_eq "two reads, a blank row typed between them: refused" \
  "$(two_reads "$(seat "$PR"$'\n  ' 2 36)")" "3|"
assert_eq "two reads, the cursor in the agent list at the second: refused" \
  "$(two_reads "$(seat "$PR" 2 36 | sed 's/^  ● main/❯ ● main/')")" "3|"
assert_eq "two reads, a mode key with a known mode row: refused" "$(
  setup claude; seat "$PR" 2 6 | sed 's/ · esc to interrupt//' > "$SB/herdr/screen.txt"
  sed 's/auto mode on/plan mode on/' "$SB/herdr/screen.txt" > "$SB/herdr/later.txt"; later_at_wait
  out=$(send herdr mux_send_line /handoff); printf '%s|%s' "${out%% *}" "$(typed)"; sandbox_rm)" "3|"
assert_eq "two reads, a mode key with an unknown mode row: refused" \
  "$(two_reads "$(seat "$PR" 2 36 | sed 's/auto mode on/plan mode on/')")" "3|"
assert_eq "two reads, a mode key that leaves no mode in the unknown row: refused" \
  "$(two_reads "$(seat "$PR" 2 36 | sed 's/⏵⏵ auto mode on · //')")" "3|"
assert_eq "two reads, a vim key with an unknown mode row: refused" \
  "$(two_reads "$(seat "$PR" 2 36 | sed 's/⏵⏵ auto mode on/-- INSERT -- &/')")" "3|"
assert_eq "two reads, another count of tasks in the unknown mode row: the send goes" \
  "$(two_reads "$(seat "$PR" 2 36 | sed 's/2 background tasks/1 background task/')")" "0|RUN /handoff"
# The mode row glued to a status row that a notice fills to the pane's edge: 220
# columns, of which the red sign takes two.
region() { gs "$RL" "$PR" "$RL" "$@" | python3 "$SKILL_DIR/bin/limit-banner.py" --composer-clear --region --exact-spaces 2>&1; }
FULL="$SL$(sp $(( 219 - ${#SL} - ${#GOALM} )))$GOALM"
a=$(region "$FULL$WK" "  ● main"); b=$(region "$FULL${WK/auto/plan}" "  ● main")
assert_contains "a glued unknown mode row: its mode is in the region" "$a" "⏵⏵ auto mode on"
assert_contains "and the other mode at the second read" "$b" "⏵⏵ plan mode on"
assert_not_contains "but not the rest of that row" "$a" "background tasks"
a=$(region "$SL" "$MR" "  ◯ helper  Read the notes$(sp 60)6s · ↓ 7.5k tokens")
assert_eq "a third row is not in the region" "$a" "$(region "$SL" "$MR")"
region_glued() { gs "$RL" "$PR" "$RL$SL" "$@" | python3 "$SKILL_DIR/bin/limit-banner.py" --composer-clear --region --exact-spaces 2>&1; }
assert_eq "nor with the status row glued to the lower rule" "$(region_glued "$WK" "  ● main")" "$(region_glued "$WK")"
assert_contains "whose mode row is in it" "$(region_glued "$WK" "  ● main")" "⏵⏵ auto mode on"
assert_eq "nor with a status row indented by 5" "$(region "  $SL" "$WK" "  ● main")" "$(region "  $SL" "$WK")"
a=$(region "$MR" "  ◯ helper  Read the notes$(sp 60)6s · ↓ 7.5k tokens")
assert_not_contains "a second row gives no clock" "$a" "6s"
# A word in an unknown row reaches no output, clear or refused.
MK=quartzfinch
out=$(gs "$RL" "$PR" "$RL" "$SL" "$MR" "  ◯ helper  $MK" | python3 "$SKILL_DIR/bin/limit-banner.py" \
      --composer-clear --region --exact-spaces 2>&1); rc=$?
assert_eq "an agent row with a marker word: clear" "$rc" 0
assert_not_contains "the region does not hold the word" "$out" "$MK"
out=$(gs "$RL" "$PR" "$RL" "  ◯ helper  $MK" | python3 "$SKILL_DIR/bin/limit-banner.py" \
      --composer-clear --region --exact-spaces 2>&1); rc=$?
assert_eq "the same with no known row: refused" "$rc" 1
assert_not_contains "the refusal does not hold the word" "$out" "$MK"

echo "== G24: a row glued to the end of a full row is a row (I-1485) =="
# The unwrapped read joins two rows when the first one fills the pane. "◯ main", a
# numbered option and text at column 0 were looked for only at the start of the
# string, so behind a full mode row each of them passed.
fill() { # $1 cut, or filled with words, to $3 - $2 columns, then $2 blanks: a full row of a pane $3 wide
  local r="$1 $WORDS$WORDS"
  printf '%sz%*s' "${r:0:$(( $3 - $2 - 1 ))}" "$2" ''
}
# The reader itself on made-up screens, many in one process. $1 names what it prints:
#   glued  one line for each row in front and each marker behind it: the panes and
#          counts of blanks at which the reader accepts the screen
#   sweep  over all screens made of the parts: how many it accepts with another agent
#          in view, and how many with a proof it refuses with none in view
#   wraps  one line for each text that starts with a wide sign, behind a row that
#          leaves one column of the pane: the panes at which the reader accepts it
#   terminal  row_starts against a model terminal (G25)
screens() {
  python3 -B - "${GUARD:-$SKILL_DIR/bin/limit-banner.py}" "$1" <<'PY'
import importlib.util
import itertools
import math
import random
import sys
import time
spec = importlib.util.spec_from_file_location("limit_banner", sys.argv[1])
lb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lb)
WORDS = " amber birch cedar dunes" * 12
KNOWN, MODE = "  Context: 87.4k / 200k", "  ⏵⏵ auto mode on (shift+tab to cycle)"
WORK = "  ⏵⏵ auto mode on · 2 background tasks · esc to interrupt · ↓ to manage"


def clear(width, rows):
    rule = "─" * width
    lines, heads, segs, idx = lb.raw_rows("\n".join(["● Done.", "", rule, "❯ ", rule] + rows))
    return lb.composer(lines, heads, "claude", None, segs, idx, True)[0] is not None


def fill(row, blanks, width):
    return (row + WORDS)[:width - blanks - 1] + "z" + " " * blanks


def glued():
    fronts = {
        "the mode row": lambda b, w, m: [KNOWN, fill("  ⏵⏵ auto mode on ·", b, w) + m],
        "the status row": lambda b, w, m: [fill("  Context:", b, w) + m, MODE],
        "another unknown row": lambda b, w, m: [KNOWN, MODE, fill("  other", b, w) + m],
    }
    for (front, rows), marker in itertools.product(
            fronts.items(), ("  ◯ main", "   1. Go on", "Do you want to go on?", "● Done.")):
        passed = ["%d/%d" % (w, b) for w in (60, 80, 130) for b in (0, 1, 9, 21, 22, 40)
                  if clear(w, rows(b, w, marker))]
        print("%s, then [%s]: accepted at [%s]" % (front, marker.strip(), " ".join(passed)))


def sweep():
    away = refused = served = 0
    for status, second, mode, who, blanks, width in itertools.product(
            (KNOWN, "  a status row"), ([], ["  0/200k · run /context for categories"], ["  a note"]),
            (MODE, WORK), ("●", "◯", None), (None, 0, 1, 9, 21, 22, 40), (60, 80, 100, 130, 220)):
        main = ["  %s main" % who] if who else []
        if blanks is None:
            rows = [status] + second + [mode[:width], ""] + main
        else:
            rows = [status] + second + ["".join([fill(mode, blanks, width)] + main)]
        ok, proof = clear(width, rows), any(lb.claude_status_row(r) for r in rows[:2])
        served += ok
        away += ok and who == "◯"
        refused += not ok and proof and who != "◯"
    print("served some: %s; another agent in view, accepted: %d; none in view, refused: %d"
          % (served > 0, away, refused))


def wraps():
    for tail in "漢output", "漢 1. Go on", "漢   1. Go on", "⚠️output", "⚠️   1. Go on":
        passed = [str(w) for w in (60, 80, 130)
                  if clear(w, [KNOWN, MODE, "  " + "x" * (w - 5) + "  " + tail])]
        print("[%s]: accepted at [%s]" % (tail, " ".join(passed)))


def signs(steps, pick, whole):
    """(index, columns) of each sign, when the code point i takes pick[i] columns. With
    `whole`, a code point that can only widen the sign before it is a part of it."""
    out = []
    for i, w in enumerate(pick):
        if whole and steps[i] == (0, 1) and out:
            out[-1] = out[-1][0], min(2, out[-1][1] + w)
        elif w:
            out.append((i, w))
    return out


def starts(drawn, width):
    """(index, whether it is a wide sign that wrapped) of each sign at column 0 of a
    terminal: a sign that does not fit in what is left of the row starts the next one."""
    col = 0
    for i, w in drawn:
        if col + w > width:
            yield i, col < width
            col = 0
        col += w


def terminal():
    """Random rows on small panes, each doubtful code point with each count of columns
    that widths() allows (all the ways when they are few, else some of them)."""
    rnd, begin = random.Random(1485), time.process_time()
    parts = ["x", "x", " ", "漢", "\u26a0\ufe0f", "\U0001f44d\U0001f3fd", "\U0001f469\u200d\U0001f4bb", "e\u0301"]
    seen = wrapped = missed = 0
    first = None
    for width in (12, 23, 60):
        for _ in range(900):
            text = "".join(rnd.choices(parts, k=rnd.randint(width // 2, 3 * width)))
            w = list(lb.widths(text))
            steps = [(b[0] - a[0], b[1] - a[1]) for a, b in zip(w, w[1:])]
            ways = [range(lo, hi + 1) for lo, hi in steps]
            if math.prod(map(len, ways)) <= 12:
                picks = list(itertools.product(*ways))
            else:
                picks = [[way[0] for way in ways], [way[-1] for way in ways]]
                picks += [[rnd.choice(way) for way in ways] for _ in range(6)]
            found = lb.row_starts(text, width)
            for pick, whole in itertools.product(picks, (False, True)):
                for edge, (i, wrap) in enumerate(starts(signs(steps, pick, whole), width), 1):
                    seen += 1
                    wrapped += wrap
                    if edge >= len(found) or i not in found[edge]:
                        missed += 1
                        first = first or (width, edge, i, text)
    print("%d true starts, %d of them wrapped wide signs, %.1f s" % (
        seen, wrapped, time.process_time() - begin))
    print("enough: %s %s; missed: %d; in time: %s" % (
        seen >= 20000, wrapped >= 50, missed, time.process_time() - begin < 10))
    if first:
        print("the first one missed: %r" % (first,))


{"glued": glued, "sweep": sweep, "wraps": wraps, "terminal": terminal}[sys.argv[2]]()
PY
}
GLUED=$(screens glued)
assert_eq "all the glued forms were read" "$(grep -c 'accepted at' <<< "$GLUED")" 12
while IFS= read -r line; do
  assert_contains "glued behind ${line%%: accepted*}: refused at each width and count of blanks" \
    "$line" "accepted at []"
done <<< "$GLUED"
assert_eq "screens made of the parts" "$(screens sweep)" \
  "served some: True; another agent in view, accepted: 0; none in view, refused: 0"
# "◯ main" behind a known row, whose blanks make the pane's width.
for b in 0 9 21; do
  K='  Context: 87.4k / 200k'; w=$(( ${#K} + b ))
  assert_eq "◯ main glued behind a known row and $b blanks" \
    "$(gv "$(rep ─ "$w")" "$PR" "$(rep ─ "$w")" "$K$(sp "$b")  ◯ main" "$MR")" status-row
done
assert_eq "◯ main where no row can start" "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "  one word ◯ main")" status-row
assert_eq "control: a number and a point where no row can start" \
  "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "  a word, step 2. of it")" clear
# A doubt about the columns: a wide sign, after which a terminal can leave the last
# column empty, or signs that terminals count differently.
SHORT=$(fill "  漢 other" 0 218); WIDE=$(fill "  漢 other" 0 219)   # 219 and 220 columns
VARY=$(fill "  ⚠️⚠️ other" 0 220)                                   # 218 to 220 columns
for front in "$SHORT" "$WIDE" "$VARY"; do
  for m in "   1. Go on" "1. Go on" "● Done." "later output"; do
    assert_eq "a doubt, ${front:2:2}, ${#front} characters: [$m] glued behind" \
      "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$front$m")" status-row
  done
  assert_eq "a doubt, ${front:2:2}, ${#front} characters: an agent's row glued behind" \
    "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$front  ◯ helper  Read")" clear
  assert_eq "a doubt, ${front:2:2}, ${#front} characters: the list's last row glued behind" \
    "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$front ↓ 3 more")" clear
done
# The full row ends in padding: two of its blanks look like the harness's indent.
# Each of its two signs takes 2 columns or 4, so it fills the pane at 222 characters or
# at 218 (220 stands between).
for n in 218 220 222; do
  PADVARY=$(fill "  👩‍💻👩‍💻 other" 5 "$n")
  for m in "● Done." "Do you want to go on?" "   1. Go on"; do
    assert_eq "a doubt, $n characters, the last five blank: [$m] glued behind" \
      "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$PADVARY$m")" status-row
  done
  for m in "  ◯ helper  Read" "  ● main" " ↓ 3 more" "$WK"; do
    assert_eq "a doubt, $n characters, the last five blank: the harness's own [${m# }]" \
      "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$PADVARY$m")" clear
  done
done
FARDOUBT="  ⚠️⚠️ built$(sp 209)later output"   # its last part starts at column 219 to 221
assert_eq "a doubt: a row at column 0 behind long padding" \
  "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$FARDOUBT")" status-row
# Agents' rows fill the pane with the clock at its right end, so the whole list is one
# raw row, and the doubt grows with each sign in it.
AG="  ◯ helper  ⚠️ Read 漢"
AG="$AG$(sp $(( 201 - ${#AG} )))6s · ↓ 7.5k tokens"
assert_eq "five agents' rows glued, with signs of a doubtful width" \
  "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "  ● main$(sp 212)$AG$AG$AG$AG$AG ↓ 3 more")" clear
# The words of a dialog, wrapped, their two rows glued with the padding between.
WRAP="$(fill "  other" 0 208) Esc to$(sp 5)  cancel"
assert_eq "wrapped words glued with their padding" "$(gv "$RL" "$PR" "$RL" "$SL" "$MR" "$WRAP")" status-row

# Two reads through the send guard. $1 and $2 are files with the two screens.
reads() {
  setup claude; cp "$1" "$SB/herdr/screen.txt"; cp "$2" "$SB/herdr/later.txt"; later_at_wait
  out=$(send herdr mux_send_line /handoff)
  printf '%s|%s' "${out%% *}" "$(typed)"
  sandbox_rm
}
# $1 = the circle on the main row, glued behind a mode row that fills the pane
glued_seat() { gs "$RL" "$PR" "$RL" "${SL/0a1b2c3d/$SID}" "$(fill "$WK" 9 220)  $1 main"; }
assert_eq "two reads, ● main glued behind the mode row: the send goes" \
  "$(reads <(glued_seat ●) <(glued_seat ●))" "0|RUN /handoff"
assert_eq "two reads, ● main then ◯ main glued behind the mode row: refused" \
  "$(reads <(glued_seat ●) <(glued_seat ◯))" "3|"
# A status line of two rows (cc-statusline.sh's context bar): the mode row is third.
three() { # $1 = the second status row, $2 = the mode, $3 = the clock
  gs "$RL" "$PR" "$RL" "${SL/0a1b2c3d/$SID}" "$1" "${WK/auto/$2}"; agents 2 "$3"
}
for second in "   0/200k · run /context for categories" "   a note of the owner"; do
  assert_eq "the mode row third under [${second#   }]: another mode is a change" \
    "$(reads <(three "$second" auto 6) <(three "$second" plan 6))" "3|"
  assert_eq "the mode row third under [${second#   }]: another clock is none" \
    "$(reads <(three "$second" auto 6) <(three "$second" auto 36))" "0|RUN /handoff"
done

echo "== G25: a wide sign that wraps starts a row; the mode row under two notices (I-1485) =="
# A sign of two columns that meets the last column of a row wraps, and stands at column 0
# itself. row_starts named only the index after it, so the row passed.
WRAPS=$(screens wraps)
assert_eq "all the wrapped forms were read" "$(grep -c 'accepted at' <<< "$WRAPS")" 5
while IFS= read -r line; do
  assert_contains "a wide sign that wraps, ${line%%: accepted*}: refused at each width" "$line" "accepted at []"
done <<< "$WRAPS"
# The class, not the case: each true start of a model terminal is among the candidates
# of its edge.
TERMINAL=$(screens terminal)
echo "  the model terminal: ${TERMINAL%%$'\n'*}"
assert_eq "the model terminal: no start of a row is missed" "$(sed 1d <<< "$TERMINAL")" \
  "enough: True True; missed: 0; in time: True"
# Two unknown notices, then an unknown mode row: it is the third unknown row.
UM='  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt'
noticed() { # $1 = the mode row, $2 = the clock, $3 = a third notice
  gs "$RL" "$PR" "$RL" "${SL/0a1b2c3d/$SID}" "  notice one" "  notice two" ${3:+"$3"} "$1"; agents 2 "$2"
}
assert_eq "the mode row under two notices: another mode is a change" \
  "$(reads <(noticed "$UM" 6) <(noticed "${UM/auto/plan}" 6))" "3|"
assert_eq "the mode row under two notices: no mode any more is a change" \
  "$(reads <(noticed "$UM" 6) <(noticed "  esc to interrupt" 6))" "3|"
assert_eq "the mode row under two notices: another clock is none" \
  "$(reads <(noticed "$UM" 6) <(noticed "$UM" 36))" "0|RUN /handoff"
assert_eq "the mode row under two notices: a vim key is a change" \
  "$(reads <(noticed "  -- INSERT -- ${UM#  }" 6) <(noticed "  -- NORMAL -- ${UM#  }" 6))" "3|"
assert_eq "the mode row under three notices: another mode is a change" \
  "$(reads <(noticed "$UM" 6 "  notice three") <(noticed "${UM/auto/plan}" 6 "  notice three"))" "3|"
assert_eq "a third notice that is no mode row is not compared" \
  "$(reads <(noticed "$UM" 6 "  notice 6s") <(noticed "$UM" 6 "  notice 7s"))" "0|RUN /handoff"

echo "== G15: a refusal says what it saw in words, with its length, never the text =="
MK=zebracorn   # a marker word placed in the text; it must reach no output
row="auto mode on $MK draft"
err=$({ cat "$FX/composer-clear-a.txt"; printf '%s\n' "$row"; } | lb_err --region --exact-spaces)
assert_eq "status-row: the class in words, with its length" "$err" \
  "composer-clear: refused class=status-row len=${#row}: a row under the composer that is not a known status row (length ${#row}); $SR_WORDS"
d="$MK draft words"
err=$(twin composer-live-goal "$d" | lb_err --region --exact-spaces)
assert_eq "box-text: the class in words, with its length" "$err" \
  "composer-clear: refused class=box-text len=${#d}: text in the composer (length ${#d})"
# A tab inside our expected text: the text matches, the tab is whitespace typed.
err=$(twin composer-live-goal "$MK"$'\tx' | lb_err --region --exact-spaces --expect "$MK x")
assert_eq "box-space: the class in words, with its length" "$err" \
  "composer-clear: refused class=box-space len=13: blank text in the composer (length 13)"
err=$({ cat "$FX/login-screen.txt"; printf '%s\n' "$MK on the screen"; } | lb_err)
assert_eq "no-box: the class in words" "$err" \
  "composer-clear: refused class=no-box len=0: no composer found (length 0)"
# Through mux-lib: its refusal line, the watcher's DEFER line and the lane notice.
mux_err() { # $1 = sender call; stderr of one send against the fake pane
  # shellcheck disable=SC1091  # the library under test, sourced as send() does
  { ( . "$BIN/mux-lib.sh"; mux_init "$SID"; eval "$1" ) >/dev/null; } 2>&1
}
setup claude
{ cat "$FX/composer-clear-a.txt"; printf '%s\n' "$row"; } > "$SB/herdr/screen.txt"
err=$(mux_err 'mux_send_line /handoff')
assert_contains "mux, status-row: the refusal keeps composer-busy's words and why" "$err" \
  "composer is not clear and quiet (text) class=status-row len=${#row}"
assert_contains "mux, status-row: it says the row is not a known status row" "$err" \
  "a row under the composer that is not a known status row (length ${#row}); $SR_WORDS"
assert_not_contains "mux, status-row: never the text" "$err" "$MK"
arm
AUTODEV_SETTLE=0 AUTODEV_PRECHECK=1 bash "$BIN/auto-handoff-watch.sh" "$SID" >/dev/null 2>&1
wlog=$(cat "$AUTODEV_HOME/logs/auto-handoff.log")
assert_contains "watcher, status-row: the DEFER line keeps why=text and the class" "$wlog" \
  "DEFER composer-busy (refused [/handoff]): send guard refused why=text class=status-row len=${#row}"
assert_contains "watcher, status-row: the DEFER line says it in words" "$wlog" \
  "class=status-row len=${#row} (a row under the composer that is not a known status row (length ${#row}); $SR_WORDS) pct="
assert_not_contains "watcher, status-row: never the text" "$wlog" "$MK"
assert_eq "watcher, status-row: nothing typed" "$(typed)" ""
sandbox_rm
setup claude; twin composer-live-goal "$d" > "$SB/herdr/screen.txt"
err=$(mux_err 'mux_send_line /handoff')
assert_contains "mux, box-text: words and length" "$err" \
  "(text) class=box-text len=${#d}: text in the composer (length ${#d})"
assert_not_contains "mux, box-text: never the text" "$err" "$MK"
sandbox_rm
setup claude; twin composer-live-goal "$MK"$'\tx' > "$SB/herdr/screen.txt"
err=$(mux_err "_mux_refuse_composer_changed '$MK x'")
assert_contains "mux, box-space: words and length" "$err" \
  "(text) class=box-space len=13: blank text in the composer (length 13)"
assert_not_contains "mux, box-space: never the text" "$err" "$MK"
sandbox_rm
setup claude; sed "s/> something/> $MK something/" "$FX/composer-unknown-layout.txt" > "$SB/herdr/screen.txt"
assert_contains "no-box: the marker is on the screen" "$(cat "$SB/herdr/screen.txt")" "$MK"
err=$(mux_err 'mux_send_line /handoff')
assert_contains "mux, no-box: words" "$err" "(text) class=no-box len=0: no composer found (length 0)"
assert_not_contains "mux, no-box: never the text" "$err" "$MK"
sandbox_rm
# The lane notices, the seat's and its owner's, after 10 min of status-row refusals.
g6_setup
{ cat "$FX/composer-clear-a.txt"; printf '%s\n' "$row"; } > "$SB/herdr/screen.txt"
mkdir -p "$SB/owner/.pm" "$SB/owner/.git"
printf '{"persona":"method"}\n' > "$SB/owner/.pm/config.json"
printf '%s\n' "$SB/owner" > "$STATE/$SID.workdir"
for t in 1000 1300 1600; do tick "$t" >/dev/null; done
note=$(cat "$SB/lane.log")
assert_eq "status-row notices: the seat's and its owner's" "$(notices)" 2
assert_contains "the notice keeps composer-busy (text)" "$note" "composer-busy (text): a row under"
assert_eq "both notices say it in words, with its length" \
  "$(grep -c "a row under the composer that is not a known status row (length ${#row}); $SR_WORDS" "$SB/lane.log")" 2
assert_not_contains "the notices never carry the text" "$note" "$MK"
sandbox_rm
unset MUX_CLOCK MUX_SENDER AUTODEV_LANE_CMD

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

echo "== V4: without the raw-id alternative, G14's first two cases fail =="
# Patch the model-id alternative out of a sandbox copy of limit-banner.py: the
# empty composer under a raw id refuses again, on the row and with /goal.
setup claude
sed -i 's/|" + _MODEL_ID + r")/)/' "$BIN/limit-banner.py"
grep -q '_MODEL_ID + r")' "$BIN/limit-banner.py" && _fail "V4: the patch did not apply" ""
for id in 'claude-opus-5-6[1m]' 'claude-opus-5-6'; do
  assert_eq "V4 $id: the empty composer over that row alone refuses as a status row" \
    "$(with_id "$lg" "$id" | alone "⟩  $id" |
       python3 "$BIN/limit-banner.py" --composer-clear --region --exact-spaces 2>&1 |
       sed 's/ len=.*//')" "$SR"
  for pad in 1 24; do
    sp=$(printf '%*s' "$pad" '')
    assert_eq "V4 $id, pad $pad: with the /goal marker it refuses" \
      "$(with_id "$gl" "$id" | sed "s|\[primary\] *◎|[primary]$sp◎|" | alone "⟩  $id" |
         python3 "$BIN/limit-banner.py" --composer-clear --exact-spaces 2>&1 | sed 's/ len=.*//')" "$SR"
  done
done
with_id "$lg" claude-opus-5-6 | alone "⟩  claude-opus-5-6" > "$SB/herdr/screen.txt"
out=$(send herdr mux_send_line /handoff)
assert_eq "V4: the send to the empty composer refuses" "${out%% *}" 3
assert_eq "V4: nothing typed" "$(typed)" ""
sandbox_rm

echo "== V5: without each new alternative, a G16 or G14 case fails =="
# Take one alternative out of a sandbox copy of limit-banner.py at a time: the
# row G16 reads as empty refuses again, or the id G14 refuses reads as empty.
setup claude
V5_SED=('s/ + r"(?:, " + _count("monitor") + r")?",/,/'
        '/^    _count("monitor"),$/d' '/^    _count("background agent"),$/d'
        '/^    _count("background task"),$/d' '/^    _count("scheduled task"),$/d'
        '/^    _count("team"),$/d' '/^    _count("background dynamic workflow"),$/d'
        '/^    _count("Artifact comment monitor"),$/d' '/^    _count("MCP task"),$/d'
        '/^    r"◇ " + _count("cloud session"),$/d'
        '/^    r"◇ " + _count("cloud dynamic workflow"),$/d'
        '/^    r"dreaming",$/d' '/^    r"auto-mode scan",$/d' '/^    r"saving memories",$/d'
        's/◆ ultraplan ready|//' 's/◇ ultraplan needs your input|//' 's/|◇ ultraplan)/)/'
        's/(?: · ↓ to view)?//' 's/^_NEEDS_INPUT = .*/_NEEDS_INPUT = r""/'
        's/|resume subagent//' "s/|don't ask//" 's/|manual mode//')
V5_ROW=("${A}1 shell, 1 monitor$M" "${A}3 monitors$M" "${A}1 background agent$M"
        "${A}2 background tasks$M" "${A}1 scheduled task$M" "${A}2 teams$M"
        "${A}1 background dynamic workflow$M" "${A}2 Artifact comment monitors$M"
        "${A}1 MCP task$M" "${A}◇ 2 cloud sessions$M" "${A}◇ 1 cloud dynamic workflow$M"
        "${A}dreaming$M" "${A}auto-mode scan$M" "${A}saving memories$M"
        "${A}◆ ultraplan ready$M" "${A}◇ ultraplan needs your input · ↓ to view$M"
        "${A}◇ ultraplan$M" "${A}◆ ultraplan ready · ↓ to view$M"
        "${A}1 MCP task · needs your input$M" "${A}1 background agent · ↓ to resume subagent"
        "⏵⏵ don't ask on · 2 background tasks$M" "⏸ manual mode on · 2 background tasks$M")
assert_eq "V5: one row per patch" "${#V5_ROW[@]}" "${#V5_SED[@]}"
for i in "${!V5_SED[@]}"; do
  cp "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py"
  sed -i "${V5_SED[$i]}" "$BIN/limit-banner.py"
  cmp -s "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py" &&
    _fail "V5: the patch did not apply: ${V5_SED[$i]}" ""
  # The class, not the exit code: a patch that broke the file would exit 1 too.
  assert_eq "V5 without [${V5_SED[$i]}]: the row refuses: ${V5_ROW[$i]}" \
    "$(bg_row "${V5_ROW[$i]}" | alone "  ${V5_ROW[$i]}" |
       python3 "$BIN/limit-banner.py" --composer-clear --exact-spaces 2>&1 >/dev/null | sed 's/ len=.*//')" "$SR"
done
# The pull-request segment and the agents hint (G18): each alternative, each place.
PR_SED=('/^    r"PR #/d' '/^    r"MR !/d' '/^    r"gh auth login/d' '/^    r"install gh/d'
        '/^    r"for agents",$/d' '/^    r"1 agent",$/d' 's/\[2-9\]|\[1-9\]\\d|99\\+) agents/99\\+) agents/'
        's/|99\\+) agents/) agents/' 's/|99\\+) done/) done/' '/) done",$/d'
        '/^    r"(?:" + _AGENTS + r" · )?"$/d' '/^    r"(?:" + _PR_SEG + r" · )?"$/d'
        '/_CYCLE + r")?(?: · " + _AGENTS + r")? · " + _PR_SEG,$/d'
        's/)?(?: · " + _AGENTS + r")? · " + _PR_SEG,/)? · " + _PR_SEG,/'
        '/ + _PR_SEG + r" · " + _AGENTS,$/d'
        's/r"(?:" + _CYCLE + r")?(?: · "/_CYCLE + r"(?: · "/'
        's/r"(?:" + _CYCLE + r")? · " + _PR_SEG + r" · "/_CYCLE + r" · " + _PR_SEG + r" · "/')
PR_ROW=("${A}PR #123 · 4 shells$M" "$C · MR !45" "$C · gh auth login for PR status"
        "$C · install gh for PR status" "$C · ← for agents" "$C · ← 1 agent" "$C · ← 42 agents"
        "$C · ← 99+ agents" "$C · ← 99+ done" "$C · ← 1 done" "${A}← 2 agents · 4 shells$M"
        "${A}PR #123 · 4 shells$M" "$C · PR #123" "$C · ← for agents · PR #123"
        "$C · PR #123 · ← for agents" "$N · PR #123" "$N · PR #123 · ← for agents")
assert_eq "V5: one pull-request row per patch" "${#PR_ROW[@]}" "${#PR_SED[@]}"
for i in "${!PR_SED[@]}"; do
  cp "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py"
  sed -i "${PR_SED[$i]}" "$BIN/limit-banner.py"
  cmp -s "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py" &&
    _fail "V5: the patch did not apply: ${PR_SED[$i]}" ""
  assert_eq "V5 without [${PR_SED[$i]}]: the row refuses: ${PR_ROW[$i]}" \
    "$(bg_row "${PR_ROW[$i]}" | alone "  ${PR_ROW[$i]}" |
       python3 "$BIN/limit-banner.py" --composer-clear --exact-spaces 2>&1 >/dev/null | sed 's/ len=.*//')" "$SR"
done
# The context notices (G17): each alternative, glued (pad 1) or split off (pad 30).
CN_SED=('/^    _PCT + r" context used",$/d' '/until auto-compact",$/d' '/^    r"auto-compact next",$/d'
        's/^_MODEL_HINT = .*/_MODEL_HINT = r""/' 's/ + r"|" + _CONTEXT_LOW + r")"/ + r")"/'
        's/|\/compact to free up space//' 's/^_GOAL_JOINT = .*/_GOAL_JOINT = r""/'
        's/ + r"|" + _UNCACHED//' 's/ + r"|" + _CONTEXT_NOTICE + r"))?")/ + r"))?")/'
        '/^    _CONTEXT_NOTICE,$/d')
CN_PAD=(30 30 30 30 30 30 30 30 1 30)
CN_ROW=("58% context used" "12% until auto-compact" "auto-compact next"
        "58% context used · /model opus[1m]" "Context low (8% remaining)"
        "Context low (8% remaining) · /compact to free up space" "58% context used · $GOALM"
        "~526k uncached · /clear to start fresh" "58% context used" "58% context used")
assert_eq "V5: one notice and one pad per patch" "${#CN_ROW[@]} ${#CN_PAD[@]}" \
  "${#CN_SED[@]} ${#CN_SED[@]}"
for i in "${!CN_SED[@]}"; do
  cp "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py"
  sed -i "${CN_SED[$i]}" "$BIN/limit-banner.py"
  cmp -s "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py" &&
    _fail "V5: the patch did not apply: ${CN_SED[$i]}" ""
  sp=$(printf '%*s' "${CN_PAD[$i]}" '')
  assert_eq "V5 without [${CN_SED[$i]}]: pad ${CN_PAD[$i]}, the notice refuses: ${CN_ROW[$i]}" \
    "$(cn_row "${CN_ROW[$i]}" "$sp" | alone "${CN_ROW[$i]}" |
       python3 "$BIN/limit-banner.py" --composer-clear --region --harness claude --exact-spaces \
       2>&1 >/dev/null | sed 's/ len=.*//')" "$SR"
done
# The id's bounds: the first letter, and the length.
for case in 's/claude-\[a-z\]\[a-z0-9.-\]/claude-[a-z0-9.-][a-z0-9.-]/|claude-5-6' \
            's/{0,56}/*/|'"$id65"; do
  cp "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py"
  sed -i "${case%%|*}" "$BIN/limit-banner.py"
  cmp -s "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py" &&
    _fail "V5: the patch did not apply: ${case%%|*}" ""
  assert_eq "V5 without [${case%%|*}]: the bad id reads empty" \
    "$(with_id "$lg" "${case#*|}" | alone "⟩  ${case#*|}" |
       python3 "$BIN/limit-banner.py" --composer-clear --region --exact-spaces >/dev/null 2>&1; echo $?)" 0
done
sandbox_rm

echo "== V6: without each part of the glued-rule split, a G19 case fails =="
setup claude
v6() { # $1 = sed patch, $2 = the verdict it gives, then the rows
  cp "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py"
  sed -i "$1" "$BIN/limit-banner.py"
  cmp -s "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py" && _fail "V6: the patch did not apply: $1" ""
  assert_eq "V6 with [$1]" "$(GUARD="$BIN/limit-banner.py" gv "${@:3}")" "$2"
}
NO_INDENT='s/ or INDENT_RULE.match(part)//'
v6 "$NO_INDENT" no-box "$RL" "$PR" "$RL$SL" "$MR"
v6 "$NO_INDENT" no-box "$RL" "$PR" "$RL$SL$RN" "$MR"
v6 "$NO_INDENT" no-box "$RL" "$PR" "$RL$MR"
v6 's/TITLE_PROMPT.match(part) or //' no-box "$TL$PR" "$RL" "$SL" "$MR"
v6 's/ \.\*?─)(?=❯/ .*─)(?=❯/' no-box "$TL${PR}draft ─❯ " "$RL$SL" "$MR"
v6 's/(?!\.\*─\\s\*\$)//' no-box "$TL" "$PR" "$RL" "$SL" "$MR"
v6 's/if not m and i == 0:/if not m:/' box-text \
  "$RL" "$PR" "  x$(printf '%*s' 37 '')$DR$SL" "$SL" "$MR"
v6 's/^                    hi = k$/                    return k, lo/' clear \
  "$RL" "${PR}draft" "$RL" "❯" "$RL" "$SL" "$MR"
v6 's/if hi is not None and TALK.match(lines\[k\]) and .*/if False:/' box-text \
  "$RL" "❯ earlier" "● Reply." "$RL" "$PR" "$RL$SL" "$MR"
v6 's/^TALK = .*/TALK = re.compile(r"[●·✢✳✶✻✽]\\s|\\s*⎿")/' clear \
  "$RL" "${PR}draft" "  ⎿  out" "$RL" "❯" "$RL" "$SL" "$MR"
v6 's/if (hi is not None and COMMAND.match(first)$/if (False/' box-text \
  "$RL" "❯ /demo" "  ⎿  Result." "$RL" "$PR" "$RL$SL" "$MR"
v6 's/if (hi is not None and COMMAND.match(first)$/if (hi is not None/' clear \
  "$RL" "${PR}draft" "  ⎿  out" "$RL" "❯" "$RL" "$SL" "$MR"
v6 's/lines\[k + 2:below\]/lines[k + 2:k + 3]/' box-text "$RL" "${C2[@]}" "${BOX[@]}"
v6 's/^            below = k$/            pass/' clear \
  "$RL" "❯ /demo" "$RL" "${C2[@]}" "$RL" "❯" "$RL$SL" "$MR"
v6 's/^COMMAND = .*/COMMAND = re.compile(r"❯\\s\/\\S")/' clear \
  "$RL" "$PR/demo a" "  b" "  ⎿  out" "$RL" "❯" "$RL$SL" "$MR"
v6 's/ - MAX_COMPOSER and not passed:/ - MAX_COMPOSER:/' clear \
  "$RL" "${PR}a" "${X30[@]}" "$RL" "${C2[@]}" "$RL" "❯" "$RL$SL" "$MR"
v6 's/elif passed:/elif False:/' clear \
  "$RL" "! echo hi" "$RL" "${C2[@]}" "$RL" "❯" "$RL$SL" "$MR"
v6 's/elif claude_status_row(first):/elif False:/' box-text \
  "$RL" "${PR}old" "$RL$SL" "$MR" "$RL" "$PR" "$RL$SL" "$MR"
v6 's/if not head and row\[0\] == "─":/if not head:/' clear \
  "$RL" "${PR}a" "${X11[@]}" "  $DR" "  ❯" "$RL" "$SL" "$MR"
v6 's/if not head and row\[0\] == "─":/if row[0] == "─":/' clear \
  "$RL" "${PR}a" "${X12[@]}" "${PADDED% x ─❯}" "  ❯" "$RL$SL" "$MR"
v6 's/for m in RULE_DRAFT.finditer(text, len(head)):/for m in []:/' clear \
  "  built$(sp 213)$UP  $DR" "  ❯" "$RL$SL" "$MR"
v6 's/return not RULE_DRAFT.search(row) or 0 in .*/return True/' clear "$DR  $DR" "  ❯" "$RL$SL" "$MR"
v6 's/^        starts = pane_rule_starts(.*/        starts = [0]/' no-box \
  "$(rep ─ 211) a ─  b ─" "$PR" "$RL$SL" "$MR"
v6 's/if any(may_start_row(text\[:start\], width) for start in starts):/if any(True for _ in starts):/' no-box \
  "$IND$(rep ─ 211) a ─  b ─" "$PR" "$RL$SL" "$MR"
v6 's/return columns(head) != (len(head), len(head)) or /return /' clear \
  "  x$(rep 漢 108)  built$(sp 213)$UP  $DR" "  ❯" "$RL$SL" "$MR"
v6 's/^RULE_DRAFT = .*/RULE_DRAFT = re.compile(r"─(?:[❯!]\\s)")/' clear "$UP  $DR" "  ❯" "$RL$SL" "$MR"
v6 's/^RULE_DRAFT = .*/RULE_DRAFT = re.compile(r"─(?:!\\s|\\s\\s)")/' clear \
  "  built$(sp 213)$TS${PR}──" "  ❯" "$RL$SL" "$MR"
v6 's/^RULE_DRAFT = .*/RULE_DRAFT = re.compile(r"─(?:❯\\s|\\s\\s)")/' clear \
  "  built$(sp 213)$TS! ──" "  ❯" "$RL$SL" "$MR"
v6 's/for m in RULE_RUN.finditer(row):/for m in []:/' no-box "$FULL$RL" "$PR" "$RL$SL" "$MR"
v6 's/glued = before.strip() or .*/glued = True/' clear "  $RL" "$PR" "$RL$SL" "$MR"
v6 's/glued = before.strip() or .*/glued = before.strip()/' no-box \
  "  $(rep ─ 218)$RL" "$PR" "$RL$SL" "$MR"
v6 's/if next(pane_rule_starts(row, width), None) is None:/if False:/' box-text \
  "  built$(sp 213)  $DR" "  ❯ quoted" "  $DR" "$RL" "$PR" "$RL$SL" "$MR"
v6 's/^            if fewest > width:/            if False:/' no-box "$IND$IND" "$RL" "${C2[@]}" "${BOX[@]}"
v6 's/^            if most >= width:/            if fewest >= width:/' no-box \
  "  built$(sp 213)$TS" "$PR" "$RL$SL" "$MR"
v6 's/before\[before.rfind("─") + 1:\] + rule/before + rule/' clear \
  "$RL  x$(sp 30)$(rep ─ 20) $(rep "👍🏽" 70) ─" "  ❯" "$RL$SL" "$MR"
v6 's/before\[before.rfind("─") + 1:\] + rule/rule/' no-box \
  "  built$(sp 213)$TS" "$PR" "$RL$SL" "$MR"
SIGNED="  $(rep "👩‍💻" 25)$(sp 30)$(rep ─ 20) $(rep "👩‍💻" 50) ─"   # a draft's row
v6 's/if not (joined or /if not (/' clear "$RL" "${PR}a" "${X12[@]}" "$SIGNED" "  ❯" "$RL$SL" "$MR"
v6 's/^                    or "\\U0001f3fb" <= c <= "\\U0001f3ff"):/                    ):/' clear \
  "$RL" "${PR}a" "${X12[@]}" "${SIGNED//👩‍💻/👍🏽}" "  ❯" "$RL$SL" "$MR"
v6 's/ or "\\u1160" <= c <= "\\u11ff"$//' clear "$RL" "${PR}a" "${X12[@]}" \
  "  $(rep $'\u1161' 100)$(sp 24)$(rep ─ 20) $(rep "👍🏽" 50) ─" "  ❯" "$RL$SL" "$MR"
v6 's/ or unicodedata.combining(c) == 9 .*//' clear "$RL" "${PR}a" "${X12[@]}" \
  "  $(rep $'\u0915\u094d\u0937' 45)$(sp 24)$(rep ─ 20) $(rep "👍🏽" 50) ─" "  ❯" "$RL$SL" "$MR"
v6 's/most += c == "\\ufe0f"/pass/' box-text \
  "$RL" "❯ earlier" "  ⚠️ built$(sp 210)● Reply." "$RL" "$PR" "$RL$SL" "$MR"
v6 's/2 if unicodedata.east_asian_width(c) in "WF" or /2 if /' box-text \
  "$RL" "❯ earlier" "  $(rep 漢 90)$(sp 38)● Reply." "$RL" "$PR" "$RL$SL" "$MR"
# The joined row alone under the box: beside a known row it does not matter (I-1485).
v6 's/MODE_ROW.fullmatch(s, m.end()) and/False and/' status-row "$RL" "$PR" "$RL" "  $NM"
v6 's/MODE_ROW.fullmatch(s, m.end()) and/True and/' clear "$RL" "$PR" "$RL" "  $GOALM  word"
v6 's/ and not MODE_ROW.fullmatch(s, 0, m.start())$//' clear "$RL" "$PR" "$RL" "$MR  $MR"
v6 's/and any(r.fullmatch(s, 0, m.start()) for r in CLAUDE_STATUS)//' clear \
  "$RL" "$PR" "$RL" "  unknown  $MR"
v6 's/" {2,}", s/" +", s/' clear "$RL" "$PR" "$RL" "  $GOALM ${MR#  }"
v6 's/if lines\[lo\]\[0\] != "─" or /if /' clear "$RL" "$PR" "  $DR" "$SL" "$MR"

echo "== V7: without each part of the rule for the rows under the box, a G23 case fails =="
v6 's/^    if any(known\[:2\]):$/    if True:/' clear "$RL" "$PR" "$RL" "  one"
v6 's/^    if any(known\[:2\]):$/    if any(known):/' clear "$RL" "$PR" "$RL" "  one" "  two" "$MR"
v6 's/|\[❯›\]|/|/' clear "$RL" "$PR" "$RL" "$SL" "$MR" "  ◯ ❯ helper"
v6 's/r"─{3,}|/r"/' clear "$RL" "$PR" "$RL" "$SL" "$MR" "  $DR"
v6 's/^OPTION_ROW = .*/OPTION_ROW = re.compile("(?!)")/' clear "$RL" "$PR" "$RL" "$SL" "$MR" "   2. No"
v6 's/^AWAY = .*/AWAY = re.compile("(?!)")/' clear "$RL" "$PR" "$RL" "$SL" "$MR" "  ◯ main"
v6 's/esc to cancel|//' clear "$RL" "$PR" "$RL" "$SL" "$MR" "  Esc to cancel"
v6 's/ or foreign_start(row, head, width))/)/' clear "$RL" "$PR" "$RL" "$SL" "$MR" "● Done."
v6 's/composer_box(lines, heads, MAX_UNDER)/composer_box(lines, heads)/' no-box \
  "$RL" "$PR" "$RL" "$SL" "$MR" "  ● main" "  a" "  b" "  c" "  d" "  e"
# The look over the ends of the rows.
v6 's/" ".join(unknown\[i:\])/unknown[i]/' clear "$RL" "$PR" "$RL" "$SL" "$MR" "  search" "  prompts: x"
v6 's/re.sub(r"\\s+", " ", \(" ".join(unknown\[i:\])\))/\1/' clear "$RL" "$PR" "$RL" "$SL" "$MR" "$WRAP"
# A row glued behind a full row (G24): each marker looked for at the raw row's start
# only, a doubt that accepts, and no column left empty after a wide sign.
OTHER=$(fill "  other" 9 220)
v6 's/^AWAY = re.compile(r"(?:^|\\s)/AWAY = re.compile(r"^\\s*/' clear "$RL" "$PR" "$RL" "$SL" "$MR" "$OTHER  ◯ main"
v6 's/^        if any(m.end() > begin for m in .*/        if False:/' clear \
  "$RL" "$PR" "$RL" "$SL" "$MR" "$OTHER   1. Go on"
v6 's/^            if text\[places\[0\]:places\[0\] + 1\] not in .*/            if False:/' clear \
  "$RL" "$PR" "$RL" "$SL" "$MR" "${OTHER}later output"
v6 's/for p in places) if m):/for p in places) if m and len(places) == 1):/' clear \
  "$RL" "$PR" "$RL" "$SL" "$MR" "$SHORT   1. Go on"
v6 's/^              or not any(p == len(text) or .*/              ):/' clear \
  "$RL" "$PR" "$RL" "$SL" "$MR" "${WIDE}later output"
v6 's/any(p >= begin and PADDED_TEXT.match(text, p) for p in places)$/False/' clear \
  "$RL" "$PR" "$RL" "$SL" "$MR" "$PADVARY● Done."
v6 's/(?!◯ |● main.*|\[⏵⏸\])\\S")/\\S")/' status-row \
  "$RL" "$PR" "$RL" "$SL" "$MR" "$(fill "  👩‍💻👩‍💻 other" 5 220)  ◯ helper  Read"
v6 's/^                empty += 1$/                pass/' clear "$RL" "$PR" "$RL" "$SL" "$MR" "$SHORT● Done."
v6 's/^            if (start + empty) % width == 0:$/            if False:/' clear \
  "$RL" "$PR" "$RL" "$SL" "$MR" "  $(rep x 215)  漢output"
assert_not_contains "V7: without the start before a wide sign the model terminal finds a miss" \
  "$(GUARD="$BIN/limit-banner.py" screens terminal)" "missed: 0;"
v6 's/ or row\[0\] != " " and at_column_0(head, width):/:/' clear \
  "$RL" "$PR" "$RL" "$SL" "$MR" "${FARDOUBT%later*}● main"
v6 's/| \[↑↓\] \\d+ more")/")/' status-row "$RL" "$PR" "$RL" "$SL" "$MR" "$SHORT ↓ 3 more"
# The unknown rows, and so the clock, in the compared region.
region_of() { seat "$PR" 2 "$1" | python3 "$BIN/limit-banner.py" --composer-clear --region --exact-spaces; }
cp "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py"
sed -i -e 's/^            last = max(.*/            last = len(lines) - 1/' \
       -e 's/region += \[part for .*/region.append(segs[i])/' "$BIN/limit-banner.py"
assert_contains "V7: the region with the unknown rows holds the clock" "$(region_of 6)" "6s · ↓ 7.5k tokens"
assert_contains "V7: and another one at the second read" "$(region_of 36)" "36s · ↓ 37.5k tokens"
# The first part of the unknown mode row left out of it.
cp "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py"
mode_of() { region_of 6 | grep -c 'auto mode on'; }
assert_eq "V7 control: the region holds the mode of the unknown row" "$(mode_of)" 1
assert_eq "V7 control: and is the same with another clock" "$(region_of 6)" "$(region_of 36)"
sed -i 's/region += \[part for .*/pass/' "$BIN/limit-banner.py"
assert_eq "V7: without that part the mode is not in the region" "$(mode_of)" 0
# The first two rows in place of the first two unknown rows; the list's rows let in.
region_three() { three "   0/200k · run /context for categories" auto "$1" |
  python3 "$BIN/limit-banner.py" --composer-clear --region --exact-spaces; }
cp "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py"
assert_eq "V7 control: the region holds the mode of the third row" "$(region_three 6 | grep -c 'auto mode on')" 1
assert_eq "V7 control: and no row of the list" "$(region_three 6 | grep -c '● main')" 0
sed -i '/^def first_parts/,/^    return found$/s/^        if claude_status_row(row):$/        if k > 1:/' "$BIN/limit-banner.py"
assert_eq "V7: with the first two rows the mode is not in it" "$(region_three 6 | grep -c 'auto mode on')" 0
cp "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py"
sed -i 's/^            if AGENT_ROW.match(text, at):$/            if False:/' "$BIN/limit-banner.py"
assert_eq "V7: without the end at the list its main row is in it" "$(region_three 6 | grep -c '● main')" 1
# The mode row counted among the first two unknown rows only.
cp "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py"
region_noticed() { noticed "$UM" 6 | python3 "$BIN/limit-banner.py" --composer-clear --region --exact-spaces; }
assert_eq "V7 control: the region holds the mode under two notices" "$(region_noticed | grep -c 'auto mode on')" 1
sed -i 's/^            if unknown < 2 or MODE_START.*/            if unknown < 2:/' "$BIN/limit-banner.py"
assert_eq "V7: with the count alone the mode is not in it" "$(region_noticed | grep -c 'auto mode on')" 0
sandbox_rm

finish
