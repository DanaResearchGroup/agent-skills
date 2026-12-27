#!/usr/bin/env bash
# I-1494: a faint suggested prompt is not a draft.
#
# Claude Code draws a suggested next prompt in faint text in an idle composer.
# The send guard read the pane as plain text, took the suggestion for a typed
# draft and refused, so a seat that showed a faint "/compact" after its handoff
# never compacted. The guard now reads such a composer once more with its codes
# and sends text when every character of it is faint. These cases run the REAL
# mux-lib.sh and limit-banner.py, through the whole guard, against a fake herdr:
# it serves $SB/herdr/screen.ansi for `--format ansi` with CR LF at the end of each
# row, as the real one does, and without its codes and with LF for any other read.
# $SB/herdr/coded.ansi, when present, is what the read with codes sees instead: a key
# pressed after the plain read. With $SB/herdr/lf-only the coded rows end with LF, and
# with $SB/herdr/open-end the last coded row has no line end.
# shellcheck disable=SC2034  # MUX/PANE/MUX_SESSION are read by the sourced library

. "$(dirname "$0")/lib.sh"

SID=sess-a
ORIG_PATH=$PATH
E=$'\e'
NBSP=$'\xc2\xa0'   # U+00A0, as UTF-8 bytes
RULE=$(printf '─%.0s' {1..68})

setup() { # $1 = runtime (default claude)
  sandbox_new
  mkdir -p "$SB/herdr" "$SB/fakebin"
  : > "$SB/typed.log"
  : > "$SB/reads.log"
  : > "$SB/mux-sleeps"
  cat > "$SB/fake-sleep" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SB/mux-sleeps"
[ ! -f "$SB/herdr/later.ansi" ] || cp "$SB/herdr/later.ansi" "$SB/herdr/screen.ansi"
STUB
  chmod +x "$SB/fake-sleep"
  cat > "$SB/fakebin/herdr" <<'STUB'
#!/usr/bin/env bash
H="$SB/herdr"
plain() { LC_ALL=C sed 's/\x1b\[[0-?]*[@-~]//g' "$1"; }
coded() {
  if [ -f "$H/lf-only" ]; then cat "$1"
  elif [ -f "$H/open-end" ]; then sed 's/$/\r/' "$1" | head -c -2
  else sed 's/$/\r/' "$1"; fi > "$SB/last-coded"
  cat "$SB/last-coded"
}
case "${1:-} ${2:-}" in
  "pane get")
      printf '{"result":{"pane":{"pane_id":"%s","agent_status":"idle","agent_session":{"value":"sess-a"},"scroll":{"offset_from_bottom":0}}}}\n' "$3" ;;
  "pane read")
      printf '%s\n' "$*" >> "$SB/reads.log"
      case "$*" in
        *"--format ansi"*)
            [ ! -f "$H/coded-fails" ] || { coded "$H/screen.ansi"; exit 1; }
            if [ -f "$H/coded.ansi" ]; then coded "$H/coded.ansi"; else coded "$H/screen.ansi"; fi ;;
        *"--source recent-unwrapped"*)
            if [ -f "$H/plain.ansi" ]; then plain "$H/plain.ansi"
            elif [ ! -f "$H/recent-blank" ]; then plain "$H/screen.ansi"; fi ;;
        *) plain "$H/screen.ansi" ;;
      esac ;;
  "pane run")
      printf 'RUN %s\n' "$4" >> "$SB/typed.log"
      [ ! -x "$SB/on-run" ] || "$SB/on-run" "$4" ;;
  "pane send-text")
      printf 'TEXT %s\n' "$4" >> "$SB/typed.log"
      [ ! -f "$H/after-text.ansi" ] || cp "$H/after-text.ansi" "$H/screen.ansi" ;;
  "pane send-keys") printf 'KEY %s\n' "$4" >> "$SB/typed.log" ;;
  *) exit 64 ;;
esac
STUB
  cat > "$SB/fakebin/tmux" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  capture-pane) LC_ALL=C sed 's/\x1b\[[0-?]*[@-~]//g' "$SB/herdr/screen.ansi" ;;
  display-message) echo 0 ;;
  send-keys) printf 'TMUX %s\n' "$*" >> "$SB/typed.log" ;;
  *) exit 64 ;;
esac
STUB
  chmod +x "$SB/fakebin/herdr" "$SB/fakebin/tmux"
  export PATH="$SB/fakebin:$ORIG_PATH" MUX_HERDR="$SB/fakebin/herdr" MUX_SLEEP="$SB/fake-sleep"
  session_new "$SID" 40 w1:pX
  printf '%s\n' "${1:-claude}" > "$STATE/$SID.runtime"
}

pane() { # the composer's rows: a whole screen, its rules and status rows in colour
  printf '● The review notes are filed.\n\n✻ Brewed for 16s · done 12:45 PM\n\n'
  printf '%s\n' "${E}[38;5;244m$RULE${E}[0m" "$@" "${E}[38;2;80;80;80m$RULE${E}[39m"
  printf '   🔴 AUTO-HANDOFF: ARMED  ⟨cc:sess-a⟩  Opus 210.4k (21.0%%)\n'
  printf '  %s⏵⏵ auto mode on%s (shift+tab to cycle)\n' "${E}[33m" "${E}[0m"
}
screen() { pane "$@" > "$SB/herdr/screen.ansi"; }
typed() { cat "$SB/typed.log"; }
coded_reads() { grep -c -- '--format ansi' "$SB/reads.log"; }
# Run one sender against the fake pane in a subshell; print "rc why".
send() { # $1 = mux, then the sender and its arguments
  local mux=$1; shift
  # shellcheck disable=SC1091  # the library under test
  ( . "$BIN/mux-lib.sh"
    if [ "$mux" = herdr ]; then mux_init "$SID"; else MUX=tmux PANE=%7 MUX_SESSION=$SID; fi
    "$@" 2>/dev/null; rc=$?
    printf '%s %s' "$rc" "${MUX_COMPOSER_WHY:-}" )
}
sent() { # $1 = name, then the composer's rows
  local name=$1; shift
  setup; screen "$@"
  assert_eq "$name: the send lands" "$(send herdr mux_send_line /compact)" "0 "
  assert_eq "$name: exactly the line is typed" "$(typed)" "RUN /compact"
  sandbox_rm
}
refuses() { # $1 = name, $2 = why; the screen is set up
  assert_eq "$1: refuses" "$(send herdr mux_send_line /compact)" "3 $2"
  assert_eq "$1: nothing typed" "$(typed)" ""
}
refused() { # $1 = name, then the composer's rows
  local name=$1; shift
  setup; screen "$@"; refuses "$name" text; sandbox_rm
}

echo "== sent: the composer holds nothing but a faint suggestion =="
sent "a faint /compact, no code at its end" "❯ ${E}[2m/compact"
sent "a faint /compact, ended by 0" "❯ ${E}[2m/compact${E}[0m"
sent "a faint /compact, ended by 22" "❯$NBSP${E}[2m/compact${E}[22m"
sent "a faint /handoff" "❯ ${E}[2m/handoff"
sent "a suggestion on two rows" "❯ ${E}[2mrun the tests and then${E}[0m" "${E}[2m  commit the change${E}[0m"
sent "faint and a colour in one code" "❯ ${E}[2;38;5;8m/compact${E}[0m"
sent "an empty line" "❯ "
sent "faint blanks at the end of the row" "❯ ${E}[2m/compact   ${E}[0m"
setup; screen "❯ ${E}[2m/compact   ${E}[0m"; pane "❯ /compact" > "$SB/herdr/plain.ansi"
assert_eq "faint blanks that the plain read trims: the send lands" "$(send herdr mux_send_line /compact)" "0 "
sandbox_rm
setup; screen "❯ ${E}[2m/compact"; sed -i -z "s/\(─\)${E}\[0m\n❯/\1${E}[0m❯/" "$SB/herdr/screen.ansi"
assert_eq "the upper rule is glued to the prompt row" "$(grep -c "─${E}\[0m❯ " "$SB/herdr/screen.ansi")" 1
assert_eq "a suggestion on a glued row: the send lands" "$(send herdr mux_send_line /compact)" "0 "
sandbox_rm
setup; screen "❯ ${E}[2m/compact"; : > "$SB/herdr/recent-blank"
assert_eq "a blank scrollback read: the send lands from the visible one" \
  "$(send herdr mux_send_line /compact)" "0 "
assert_eq "both looks read their codes from the same source" \
  "$(grep -c -- '--source visible --format ansi' "$SB/reads.log")" 2
sandbox_rm

echo "== sent: the watcher's own /compact, right after its /handoff turn =="
setup; screen "❯ "; arm
pane "❯ ${E}[2m/compact" > "$SB/herdr/suggested.ansi"
# The session's side: the /handoff turn writes its handoff and ends, and the
# harness then suggests /compact; /compact lands a compaction.
cat > "$SB/on-run" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  /handoff)
      hf="$AUTODEV_HOME/handoffs/2026.12.27 00.00.00 handoff-faint.md"
      printf 'ours\n' > "$hf"; printf '%s\n' "$hf" > "$AUTODEV_HOME/handoffs/.latest.sess-a"
      echo $(( $(date +%s) + 1 )) > "$STATE/sess-a.idle"
      cp "$SB/herdr/suggested.ansi" "$SB/herdr/screen.ansi" ;;
  /compact) echo $(( $(date +%s) + 1 )) > "$STATE/sess-a.compacted" ;;
  *) echo $(( $(date +%s) + 1 )) > "$STATE/sess-a.idle" ;;
esac
STUB
chmod +x "$SB/on-run"
AUTODEV_SETTLE=0 AUTODEV_POLL=1 AUTODEV_PRECHECK=2 AUTODEV_WAIT_IDLE=10 AUTODEV_WAIT_COMPACT=10 \
  AUTODEV_COMPACT_IDLE_WAIT=2 bash "$BIN/auto-handoff-watch.sh" "$SID" >/dev/null 2>&1
assert_eq "watcher: /handoff, then /compact over the faint /compact" \
  "$(typed | head -n 2)" "$(printf 'RUN /handoff\nRUN /compact')"
assert_not_contains "watcher: no composer deferral" \
  "$(cat "$AUTODEV_HOME/logs/auto-handoff.log")" "DEFER composer-busy"
sandbox_rm

echo "== refused: a character that is not faint =="
refused "a typed /compact" "❯ /compact"
refused "a typed letter in front of a suggestion" "❯ x${E}[2m/compact"
refused "a typed blank in front of a suggestion" "❯  ${E}[2m/compact"
refused "a first letter drawn inverse, not faint" "❯ ${E}[7m/${E}[27m${E}[2mcompact"
refused "a grey by 38;5;8" "❯ ${E}[38;5;8m/compact${E}[0m"
refused "a grey by 90" "❯ ${E}[90m/compact${E}[0m"
refused "colour number 2 is not faint" "❯ ${E}[38;5;2m/compact${E}[0m"
refused "the 2 of an RGB colour is not faint" "❯ ${E}[38;2;8;8;8m/compact${E}[0m"
refused "faint ended by 22 in the middle" "❯ ${E}[2m/comp${E}[22mact"
refused "faint ended by 0 in the middle" "❯ ${E}[2m/comp${E}[0mact"
refused "typed blanks after the suggestion" "❯ ${E}[2m/compact${E}[0m   "
refused "a typed letter after the suggestion" "❯ ${E}[2m/compact${E}[0m x"
refused "a second row that is typed" "❯ ${E}[2m/compact${E}[0m" "  and more"
refused "a second row with no code of its own" "❯ ${E}[2m/compact" "  and more"
refused "a typed blank row under the suggestion" "❯ ${E}[2m/compact${E}[0m" ""
refused "faint from the row above the box" "❯ /compact${E}[2m"

echo "== refused: a doubtful read =="
refused "an unknown SGR code before the suggestion" "❯ ${E}[2m${E}[99m/compact"
refused "an unknown code that is no SGR" "❯ ${E}[2m${E}[?25h/compact"
refused "a colour code cut short" "❯ ${E}[2m${E}[38;5m/compact"
setup; screen "❯ ${E}[2m/compact"; : > "$SB/herdr/coded-fails"
refuses "the read with codes fails" text; sandbox_rm
setup; screen "❯ ${E}[2m/compact"; : > "$SB/herdr/coded.ansi"
refuses "the read with codes is empty" text; sandbox_rm
setup; screen "❯ ${E}[2m/compact"; pane "❯ /compact x" > "$SB/herdr/coded.ansi"
refuses "a key between the plain read and the one with codes" text; sandbox_rm
setup; screen "❯ x"; pane "❯ ${E}[2m/compact" > "$SB/herdr/coded.ansi"
refuses "a typed letter in the plain read, a suggestion in the one with codes" text; sandbox_rm
for tail in "${E}[2A" "${E}]8;;x${E}\\" "${E}7"; do
  setup; screen "❯ ${E}[2m/compact"; printf '%s\n' "$tail" >> "$SB/herdr/screen.ansi"
  pane "❯ /compact" > "$SB/herdr/plain.ansi"
  refuses "an unknown code after the lower rule (${tail//$E/ESC})" text; sandbox_rm
done
# The quiet wait runs only once the first look passed, so one wait of 30 s
# proves that the second look is the one that refuses.
second_look() { # $1 = name, $2 = why, $3 = the composer's row after the wait
  setup; screen "❯ ${E}[2m/compact"; pane "$3" > "$SB/herdr/later.ansi"
  refuses "$1" "$2"
  assert_eq "$1: the first look passed, the quiet wait ran" "$(cat "$SB/mux-sleeps")" 30
  sandbox_rm
}
second_look "a suggestion that changes between the two looks" changed "❯ ${E}[2m/handoff"
second_look "the suggestion accepted (typed now) between the two looks" text "❯ /compact"
second_look "a suggestion that goes away between the two looks" changed "❯ "

echo "== a bare key, and the pair of staged text and Enter =="
for key in Enter Tab; do
  setup; screen "❯ ${E}[2m/compact"
  assert_eq "a bare $key on a suggestion refuses" "$(send herdr mux_send_key "$key")" "3 text"
  assert_eq "a bare $key: nothing typed" "$(typed)" ""
  assert_eq "a bare $key: no read with codes" "$(coded_reads)" 0
  sandbox_rm
done
pair() { mux_stage_text "wrap it up" && mux_send_key Enter; }
setup; screen "❯ ${E}[2m/compact"; pane "❯ wrap it up" > "$SB/herdr/after-text.ansi"
assert_eq "text staged over a suggestion, then Enter" "$(send herdr pair)" "0 "
assert_eq "the text, then Enter" "$(typed)" "$(printf 'TEXT wrap it up\nKEY Enter')"
sandbox_rm
setup; screen "❯ ${E}[2m/compact"
assert_eq "the suggestion still there after our text: Enter refuses" "$(send herdr pair)" "3 text"
assert_eq "the text, and no Enter" "$(typed)" "TEXT wrap it up"
sandbox_rm

echo "== Claude under herdr only, and no read more where none is needed =="
setup codex
printf '● Done.\n\n› %s\n\n  model-x · ~/demo · Context 18%% used · main\n' "${E}[2m/compact${E}[0m" \
  > "$SB/herdr/screen.ansi"
refuses "Codex, a faint text it does not know" text
assert_eq "Codex: no read with codes" "$(coded_reads)" 0
sandbox_rm
setup; screen "❯ ${E}[2m/compact"
assert_eq "tmux: refuses" "$(send tmux mux_send_line /compact)" "3 text"
assert_eq "tmux: nothing typed" "$(typed)" ""
sandbox_rm
setup; screen "❯ "; send herdr mux_send_line /compact >/dev/null
assert_eq "an empty composer: no read with codes" "$(coded_reads)" 0
sandbox_rm
no_session() { MUX_SESSION=""; mux_stage_text "wrap it up"; }
setup; screen "❯ ${E}[2m/compact"
assert_eq "a caller that names no session: refuses" "$(send herdr no_session)" "3 text"
assert_eq "a caller that names no session: no read with codes" "$(coded_reads)" 0
sandbox_rm
# At column 0: an indented unknown row beside the known ones refuses no more (I-1485).
setup; screen "❯ "; printf 'a row nobody knows\n' >> "$SB/herdr/screen.ansi"
refuses "an unknown status row" text
assert_eq "an unknown status row: no read with codes" "$(coded_reads)" 0
sandbox_rm

echo "== the row ends of the read with codes (I-1485) =="
CR=$'\r'
setup; screen "❯ ${E}[2m/compact${E}[0m"   # the CR stands after the closing code
assert_eq "a faint /compact, rows that end with CR LF: the send lands" "$(send herdr mux_send_line /compact)" "0 "
assert_eq "the fake herdr: each coded row ends with CR LF" \
  "$(grep -c "$CR\$" "$SB/last-coded")" "$(grep -c '' "$SB/herdr/screen.ansi")"
sandbox_rm
refused "a typed /compact, rows that end with CR LF" "❯ /compact"
setup; screen "❯ ${E}[2m/compact"; : > "$SB/herdr/open-end"
assert_eq "the last coded row has no line end: the send lands" "$(send herdr mux_send_line /compact)" "0 "
assert_not_contains "the fake herdr: it has none" "$(tail -n 1 "$SB/last-coded")" "$CR"
sandbox_rm
setup; screen "❯ ${E}[2m/compact"; : > "$SB/herdr/lf-only"
assert_eq "coded rows that end with LF: the send lands" "$(send herdr mux_send_line /compact)" "0 "
assert_eq "the fake herdr: no CR in them" "$(grep -c "$CR" "$SB/last-coded")" 0
sandbox_rm
# A CR that ends no row. In each of these the box of the plain read is a faint
# suggestion's, so only the CR refuses. $1 = which, and it sets the screen up.
stray() {
  setup
  case "$1" in
    "a lone CR inside the box")   # the two reads show the same two rows
      pane "❯ /run" "  the tests" > "$SB/herdr/plain.ansi"
      screen "❯ ${E}[2m/run$CR  the tests" ;;
    "CR CR LF inside the box") pane "❯ /compact" > "$SB/herdr/plain.ansi"; screen "❯ ${E}[2m/compact$CR" ;;
    "a lone CR on the row under the box") pane "❯ /compact" > "$SB/herdr/plain.ansi"
      screen "❯ ${E}[2m/compact"; sed -i "s/AUTO-HANDOFF/&$CR/" "$SB/herdr/screen.ansi" ;;
    "CR CR LF at the end of the last row") pane "❯ /compact" > "$SB/herdr/plain.ansi"
      screen "❯ ${E}[2m/compact"; sed -i "\$s/\$/$CR/" "$SB/herdr/screen.ansi" ;;
    "a lone CR above the box") pane "❯ /compact" > "$SB/herdr/plain.ansi"
      screen "❯ ${E}[2m/compact"; sed -i "1s/review/&$CR/" "$SB/herdr/screen.ansi" ;;
  esac
}
STRAYS=("a lone CR inside the box" "CR CR LF inside the box" "a lone CR on the row under the box"
        "CR CR LF at the end of the last row")
for name in "${STRAYS[@]}"; do stray "$name"; refuses "$name" text; sandbox_rm; done
stray "a lone CR above the box"
assert_eq "a lone CR above the box changes nothing: the send lands" "$(send herdr mux_send_line /compact)" "0 "
sandbox_rm
# Mutants: without the line, and without the rule.
mutant() { # $1 = sed patch of the sandbox's reader
  sed -i "$1" "$BIN/limit-banner.py"
  ! cmp -s "$SKILL_DIR/bin/limit-banner.py" "$BIN/limit-banner.py" || _fail "the patch did not apply: $1" ""
}
setup; screen "❯ ${E}[2m/compact"; mutant '/^        coded = coded.replace(/d'
assert_eq "mutant, CR LF kept: the faint /compact refuses" "$(send herdr mux_send_line /compact)" "3 text"
sandbox_rm
for name in "${STRAYS[@]}"; do
  stray "$name"; mutant 's/ or "\\r" in text\[first:\]:/:/'
  assert_eq "mutant, no rule for a CR: $name is sent" "$(send herdr mux_send_line /compact)" "0 "
  sandbox_rm
done

echo "== a suggestion over the list of running agents (I-1485) =="
listed() { # $1 = the composer's row, $2 = how many agents, $3 = the seconds on their clocks
  local i
  pane "$1"; printf '\n  ● main\n'
  for i in $(seq "$2"); do printf '  ◯ helper-%s  Read the notes   %ss · ↓ 7.5k tokens\n' "$i" "$3"; done
}
for n in 2 8; do
  setup; listed "❯ ${E}[2m/compact" "$n" 6 > "$SB/herdr/screen.ansi"
  listed "❯ ${E}[2m/compact" "$n" 36 > "$SB/herdr/later.ansi"
  assert_eq "a suggestion over $n agents, another clock at the second look: the send lands" \
    "$(send herdr mux_send_line /compact)" "0 "
  sandbox_rm
done
setup; listed "❯ /compact" 8 6 > "$SB/herdr/screen.ansi"
refuses "a typed /compact over 8 agents" text; sandbox_rm
setup; listed "❯ ${E}[2m/compact" 2 6 > "$SB/herdr/screen.ansi"
sed 's/^  ● main/❯ ● main/' "$SB/herdr/screen.ansi" > "$SB/herdr/later.ansi"
refuses "a suggestion, the cursor in the agent list at the second look" text; sandbox_rm
setup; listed "❯ ${E}[2m/compact" 2 6 > "$SB/herdr/screen.ansi"
sed 's/auto mode on/plan mode on/' "$SB/herdr/screen.ansi" > "$SB/herdr/later.ansi"
refuses "a suggestion, another mode at the second look" changed; sandbox_rm

finish
