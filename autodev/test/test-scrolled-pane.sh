#!/usr/bin/env bash
# I-1023: a pending reload must not park forever on a scrolled, unfocused pane.
#
# On 12-13 a manager seat compacted, and its reload was then refused at every
# sweep as `composer-busy (scrolled)`: the pane sat 6 rows up, unfocused and
# idle, with nobody at it, and the 10-min notice went only to that seat's own
# lane. These cases run the REAL mux-lib.sh (and the real watcher for the
# reload) against a fake herdr that keeps the viewport and the scrollback
# apart: `pane read --source visible` serves the scrolled viewport (no
# composer in it), `--source recent-unwrapped` serves the live bottom, any other
# source fails and is recorded (the last case asserts none), and `pane get`
# reports the scroll offset and the focus from files the test sets. Each case
# that refuses is paired with the same scrolled pane minus the one thing that
# refuses, which sends: so no case passes on a pane that was never scrolled, or
# on a refusal that came from somewhere else.
# shellcheck disable=SC2034  # MUX/PANE/MUX_SESSION are read by the sourced library
# shellcheck disable=SC2016  # the stubs' $SB expands when they run, not here
# shellcheck disable=SC1091  # the sourced libraries are copies under $SB, found at run time

. "$(dirname "$0")/lib.sh"

SID=sess-a
FX="$SKILL_DIR/test/fixtures/panes"
ORIG_PATH=$PATH
export AUTODEV_POLL=0.01
# Every `pane read` with a source other than recent-unwrapped or visible lands
# here; the last case asserts it stayed empty. Outside the sandboxes, which each
# case removes.
BAD_SOURCES=$(mktemp "${TMPDIR:-/tmp}/scrolled-bad-source.XXXXXX")
export BAD_SOURCES
trap 'rm -f "$BAD_SOURCES"' EXIT

setup() {
  sandbox_new
  mkdir -p "$SB/herdr" "$SB/fakebin"
  : > "$SB/typed.log"
  : > "$SB/mux-sleeps"
  : > "$SB/reads.log"
  printf '6\n' > "$SB/herdr/offset"
  printf 'false\n' > "$SB/herdr/focused"
  printf 'idle\n' > "$SB/herdr/status"
  printf 'seat tab\n' > "$SB/herdr/tab-label"
  printf 'term-a\n' > "$SB/herdr/terminal"
  printf 'sess-a\n' > "$SB/herdr/asess"
  # The monotonic clock (I-1023 r5): "<boot id> <seconds since boot>", faked so
  # no case reads this host's /proc.
  printf 'boot-a\n' > "$SB/boot"
  printf '100000\n' > "$SB/mono"
  printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "$(cat "$SB/boot")" "$(cat "$SB/mono")"\n' > "$SB/mono-clock"
  chmod +x "$SB/mono-clock"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$SB/mux-sleeps"\n[ ! -x "$SB/on-sleep" ] || "$SB/on-sleep"\n' \
    > "$SB/fake-sleep"
  chmod +x "$SB/fake-sleep"
  cat > "$SB/fakebin/herdr" <<'STUB'
#!/usr/bin/env bash
H="$SB/herdr"
case "${1:-} ${2:-}" in
  "pane get")
      focused=",\"focused\":$(cat "$H/focused")"
      [ "$(cat "$H/focused")" = missing ] && focused=""
      # status-once, when set, answers exactly one get, then status rules again.
      status=$(cat "$H/status")
      if [ -f "$H/status-once" ]; then status=$(cat "$H/status-once"); rm -f "$H/status-once"; fi
      printf '{"result":{"pane":{"pane_id":"%s","agent_status":"%s","agent_session":{"value":"%s"},"terminal_id":"%s","scroll":{"max_offset_from_bottom":400,"offset_from_bottom":%s,"viewport_rows":40}%s}}}\n' \
        "$3" "$status" "$(cat "$H/asess")" "$(cat "$H/terminal")" "$(cat "$H/offset")" "$focused" ;;
  "pane read")
      source=recent
      while [ "$#" -gt 0 ]; do
        if [ "$1" = --source ] && [ "$#" -ge 2 ]; then source=$2; shift 2; else shift; fi
      done
      printf '%s\n' "$source" >> "$SB/reads.log"
      case "$source" in
        visible) cat "$H/visible.txt" ;;
        recent-unwrapped)
          # recent-budget, when set: how many more scrollback reads succeed.
          if [ -f "$H/recent-budget" ]; then
            b=$(cat "$H/recent-budget")
            [ "$b" -gt 0 ] || exit 1
            echo $(( b - 1 )) > "$H/recent-budget"
          fi
          [ -f "$H/recent.txt" ] || exit 1; cat "$H/recent.txt" ;;
        # Any other source (recent, a typo, none given) is not what the guard
        # must read: fail loudly, so a wrong source can never pass a case.
        *) printf 'BAD-SOURCE %s\n' "$source" >> "$BAD_SOURCES"; exit 65 ;;
      esac ;;
  "pane run") printf 'RUN %s\n' "$4" >> "$SB/typed.log" ;;
  "pane send-text") printf 'TEXT %s\n' "$4" >> "$SB/typed.log" ;;
  "pane send-keys") printf 'KEY %s\n' "$4" >> "$SB/typed.log" ;;
  "tab get") printf '{"result":{"tab":{"tab_id":"%s","label":"%s"}}}\n' "$3" "$(cat "$H/tab-label")" ;;
  *) exit 64 ;;
esac
STUB
  chmod +x "$SB/fakebin/herdr"
  export PATH="$SB/fakebin:$ORIG_PATH" MUX_HERDR="$SB/fakebin/herdr" MUX_SLEEP="$SB/fake-sleep"
  export MUX_MONO_CLOCK="$SB/mono-clock"
  session_new "$SID" 15 w1:pX
  printf 'w1:tX\n' > "$STATE/$SID.herdr-tab"
  printf 'claude\n' > "$STATE/$SID.runtime"
  live composer-clear-a
  # The viewport 6 rows up shows transcript only: no composer, no status line.
  head -n 5 "$FX/composer-clear-a.txt" > "$SB/herdr/visible.txt"
  # A watcher pass 10 min ago saw the pane unfocused at offset 6 (the
  # still-offset rule, I-1023 r4): the cases before it test the two-read guard
  # on a pane already held still. The r4 cases remove this and run the clock.
  still_since 6 600
}
# Record the watcher's first sighting of the pane at offset $1, $2 monotonic
# seconds ago, in the library's own record file and format ($3 = our session,
# default this seat's; the pane's terminal and agent session are the fake's).
still_since() {
  ( . "$BIN/mux-lib.sh"; MUX=herdr PANE=w1:pX MUX_SESSION=${3:-$SID}
    MUX_VIEW_TERM=$(cat "$SB/herdr/terminal") MUX_VIEW_ASESS=$(cat "$SB/herdr/asess")
    f=$(_mux_still_file) && mkdir -p "${f%/*}" &&
      printf '%s %s %s %s\n' "$1" "$(cat "$SB/boot")" "$(( $(cat "$SB/mono") - $2 ))" \
        "$(_mux_still_key)" > "$f" )
}
still_file() {
  ( . "$BIN/mux-lib.sh"; MUX=herdr PANE=w1:pX MUX_SESSION=$SID
    MUX_VIEW_TERM=$(cat "$SB/herdr/terminal"); _mux_still_file )
}

live() { cp "$FX/$1.txt" "$SB/herdr/recent.txt"; }   # the live bottom (scrollback)
typed() { cat "$SB/typed.log"; }
# The parser's exit code for an empty box with this one row under it. One known row
# there is enough for the send (I-1485), so only alone does a row show that it is one.
row_alone() { # $1 = the row
  { head -n 7 "$FX/composer-clear-a.txt"; printf '%s\n' "$1"; } |
    python3 "$SKILL_DIR/bin/limit-banner.py" --composer-clear --exact-spaces >/dev/null 2>&1
  echo $?
}
# Run at the quiet wait: model what a person does during it.
at_wait() { printf '#!/usr/bin/env bash\n%s\n' "$1" > "$SB/on-sleep"; chmod +x "$SB/on-sleep"; }
# One sender against the fake pane in a subshell; prints "rc reason (why)".
# $1 = 1 to opt in to the scrolled rule (as the auto-handoff watcher does).
send() {
  local ok=$1; shift
  ( . "$BIN/mux-lib.sh"
    mux_init "$SID"
    [ "$ok" = 1 ] && MUX_SCROLLED_OK=1
    "$@" 2>>"$SB/mux.err"; rc=$?
    printf '%s %s (%s)\n' "$rc" "${MUX_REFUSAL_REASON:-}" "${MUX_COMPOSER_WHY:-}" )
}
scrolled_seen() { # the pane was read as scrolled: not a pane that was never scrolled
  assert_contains "$1: the guard saw the pane scrolled" "$(cat "$SB/mux.err" 2>/dev/null)" \
    "pane w1:pX is scrolled 6 rows up and unfocused"
}

echo "== G-a1: a scrolled, unfocused pane with an empty composer takes the send =="
for line in /handoff /compact; do
  setup
  out=$(send 1 mux_send_line "$line")
  assert_eq "$line: sent through a pane 6 rows up" "${out%% *}" 0
  assert_eq "$line: exactly the line is typed" "$(typed)" "RUN $line"
  assert_eq "$line: one quiet wait of 30 s, as on any pane" "$(cat "$SB/mux-sleeps")" 30
  scrolled_seen "$line"
  assert_not_contains "$line: the composer was read from the scrollback, never the viewport" \
    "$(cat "$SB/reads.log")" visible
  sandbox_rm
done
# Focus is read only for a scrolled pane: one at its live bottom sends as
# before, whatever `pane get` says (or omits) about focus.
for f in true missing; do
  setup; printf '0\n' > "$SB/herdr/offset"; printf '%s\n' "$f" > "$SB/herdr/focused"
  out=$(send 1 mux_send_line /handoff)
  assert_eq "at the bottom, focused=$f: sends as before" "${out%% *}" 0
  sandbox_rm
done
# Only a sender that opts in: every other tool keeps the plain refusal.
setup
out=$(send 0 mux_send_line /handoff)
assert_eq "no opt-in (pm-nudge, resume watcher): a scrolled pane still refuses" "$out" \
  "3 composer-busy (scrolled)"
assert_eq "no opt-in: nothing typed" "$(typed)" ""
sandbox_rm

echo "== G-a1: the watcher delivers a retained reload into a scrolled, unfocused pane =="
reload_setup() {
  setup
  arm
  handoff_pointer "$SID"
  printf '%s\n' "$(( $(date +%s) - 600 ))" > "$STATE/$SID.idle"
  RELOAD="Read the handoff at \"$(cat "$AUTODEV_HOME/handoffs/.latest.$SID")\" and continue execution from where it leaves off."
  printf '%s\n' "$RELOAD" > "$STATE/$SID.reload-pending"
  touch -d '5 minutes ago' "$STATE/$SID.idle"
}
watch() {
  AUTODEV_SETTLE=0 AUTODEV_PRECHECK=1 bash "$BIN/auto-handoff-watch.sh" "$SID" >/dev/null 2>&1
}
wlog() { cat "$AUTODEV_HOME/logs/auto-handoff.log"; }
reload_setup
watch
assert_contains "watcher: the reload retry is sent" "$(wlog)" "RELOAD retry sent"
assert_eq "watcher: exactly the reload line is typed" "$(typed)" "RUN $RELOAD"
assert_no_file "watcher: the marker is cleared" "$STATE/$SID.reload-pending"
assert_contains "watcher: the guard saw the pane scrolled" "$(wlog)" \
  "pane w1:pX is scrolled 6 rows up and unfocused"
sandbox_rm

echo "== G-a2: a scrolled, FOCUSED pane still refuses =="
setup; printf 'true\n' > "$SB/herdr/focused"
out=$(send 1 mux_send_line /handoff)
assert_eq "focused and scrolled: refused" "$out" "3 composer-busy (scrolled-focused)"
assert_eq "focused and scrolled: nothing typed" "$(typed)" ""
printf 'false\n' > "$SB/herdr/focused"
# The focus restarted the still-offset clock (r4); the control is the same pane
# once it has sat unfocused for 10 min.
still_since 6 600
out=$(send 1 mux_send_line /handoff)
assert_eq "control: the same pane, unfocused, sends" "${out%% *}" 0
sandbox_rm
setup; printf 'missing\n' > "$SB/herdr/focused"
out=$(send 1 mux_send_line /handoff)
assert_eq "focus that cannot be read counts as focused: refused" "$out" "3 composer-busy (scrolled)"
assert_eq "unreadable focus: nothing typed" "$(typed)" ""
sandbox_rm
# The person clicks into the pane during the quiet wait.
setup; at_wait 'echo true > "$SB/herdr/focused"'
out=$(send 1 mux_send_line /handoff)
assert_eq "focused during the wait: refused" "${out%% *}" 3
assert_eq "focused during the wait: nothing typed" "$(typed)" ""
sandbox_rm
reload_setup; printf 'true\n' > "$SB/herdr/focused"
watch
assert_contains "watcher: a focused scrolled pane defers the reload" "$(wlog)" \
  "DEFER reload-pending: composer-busy guard refused (reload retry); marker retained"
assert_file "watcher: the marker is retained" "$STATE/$SID.reload-pending"
assert_eq "watcher: focused, nothing typed" "$(typed)" ""
sandbox_rm

echo "== G-a3: a draft in the composer refuses, scrolled or not =="
for off in 6 0; do
  setup; live composer-typed; printf '%s\n' "$off" > "$SB/herdr/offset"
  out=$(send 1 mux_send_line /handoff)
  assert_eq "offset $off: a draft refuses /handoff" "$out" "3 composer-busy (text)"
  assert_eq "offset $off: nothing typed" "$(typed)" ""
  # The draft restarted the still-offset clock (I-1023 r5); the control is the
  # same pane once it has sat still again.
  assert_no_file "offset $off: the draft dropped the sighting" "$(still_file)"
  live composer-clear-a; still_since 6 600
  out=$(send 1 mux_send_line /handoff)
  assert_eq "control, offset $off: the same pane without the draft sends" "${out%% *}" 0
  sandbox_rm
done

echo "== G-a4: a key between the two reads refuses, scrolled or not =="
for off in 6 0; do
  setup; printf '%s\n' "$off" > "$SB/herdr/offset"
  at_wait 'sed -i "s/auto mode on/plan mode on/" "$SB/herdr/recent.txt"'
  out=$(send 1 mux_send_line /handoff)
  assert_eq "offset $off: a key in the quiet wait refuses" "$out" "3 composer-busy (changed)"
  assert_eq "offset $off: nothing typed" "$(typed)" ""
  assert_no_file "offset $off: the key dropped the sighting" "$(still_file)"
  rm -f "$SB/on-sleep"; live composer-clear-a; still_since 6 600
  out=$(send 1 mux_send_line /handoff)
  assert_eq "control, offset $off: no key in the wait, the send goes" "${out%% *}" 0
  sandbox_rm
done
# A scroll during the wait is a person at the pane too.
setup; at_wait 'echo 2 > "$SB/herdr/offset"'
out=$(send 1 mux_send_line /handoff)
# The second read sees a new offset: the still-offset clock restarts and holds it.
assert_eq "scrolled again during the wait: refused" "$out" "3 composer-busy (scrolled-held)"
sandbox_rm
setup; printf '0\n' > "$SB/herdr/offset"; at_wait 'echo 6 > "$SB/herdr/offset"'
out=$(send 1 mux_send_line /handoff)
assert_eq "scrolled up during the wait: refused" "$out" "3 composer-busy (scrolled-held)"
sandbox_rm

echo "== the other refusals hold on a scrolled pane =="
# No runtime: the presence test (claude only) would refuse this screen first.
setup; rm -f "$STATE/$SID.runtime"; cp "$FX/permission-bash.txt" "$SB/herdr/recent.txt"
out=$(send 1 mux_send_line /handoff)
assert_eq "an open dialog on a scrolled pane refuses" "$out" "3 dialog ()"
assert_eq "dialog: nothing typed" "$(typed)" ""
sandbox_rm
# With no scrollback read the screen comes from the scrolled viewport: refused
# by the composer guard's own viewport rule. The scrollback serves the first two
# reads (the dialog check and the presence check, which so pass), then fails, so
# the composer's first read falls back to a viewport that shows a clear
# composer: only the viewport rule can refuse it, before any quiet wait.
setup; printf '2\n' > "$SB/herdr/recent-budget"; cp "$FX/composer-clear-a.txt" "$SB/herdr/visible.txt"
out=$(send 1 mux_send_line /handoff)
assert_eq "a viewport-only composer read of a scrolled pane refuses as scrolled" "$out" \
  "3 composer-busy (scrolled)"
# reads.log: the dialog and presence reads (served), the composer's scrollback
# read (failed), then its fallback to the viewport.
assert_eq "viewport-only: only the composer read fell back to the viewport" \
  "$(paste -sd' ' "$SB/reads.log")" "recent-unwrapped recent-unwrapped recent-unwrapped visible"
assert_eq "viewport-only: refused before any quiet wait" "$(cat "$SB/mux-sleeps")" ""
assert_eq "viewport-only: nothing typed" "$(typed)" ""
sandbox_rm
# tmux copy mode takes keys itself: the opt-in never covers it.
setup
cat > "$SB/fakebin/tmux" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  capture-pane) cat "$SB/herdr/recent.txt" ;;
  display-message) case "$*" in *pane_in_mode*) echo 1 ;; esac ;;
  send-keys) printf 'KEY %s\n' "$*" >> "$SB/typed.log" ;;
esac
STUB
chmod +x "$SB/fakebin/tmux"
out=$( ( . "$BIN/mux-lib.sh"; MUX=tmux PANE=%7 MUX_SESSION=$SID MUX_SCROLLED_OK=1
         mux_send_line /handoff 2>/dev/null; printf '%s (%s)' "$?" "$MUX_COMPOSER_WHY" ) )
assert_eq "tmux in copy mode refuses even with the opt-in" "$out" "3 (scrolled)"
assert_eq "tmux copy mode: nothing typed" "$(typed)" ""
sandbox_rm

echo "== rework 2: the view is read once more, after the second read, right before the send =="
# A person acts after the second composer read and before the keys go: the
# fake pane changes as soon as that read returns. $1 = the change to make.
change_after_second_read() {
  CHANGE=$1
  eval "$(declare -f _mux_composer_read | sed '1s/_mux_composer_read/_real_composer_read/')"
  # shellcheck disable=SC2329  # mux-lib.sh's guard calls it by this name
  _mux_composer_read(){
    local rc
    _real_composer_read "$@"; rc=$?
    COMPOSER_READS=$(( ${COMPOSER_READS:-0} + 1 ))
    [ "$COMPOSER_READS" = 2 ] && eval "$CHANGE"
    return "$rc"
  }
}
late_send() { change_after_second_read "$1"; shift; mux_send_line "$@"; }
setup
out=$(send 1 late_send 'echo true > "$SB/herdr/focused"' /handoff)
assert_eq "focused after the second read: refused as a person" "$out" "3 composer-busy (changed)"
assert_eq "focused after the second read: nothing typed" "$(typed)" ""
assert_eq "focused after the second read: both reads ran (one quiet wait)" "$(cat "$SB/mux-sleeps")" 30
sandbox_rm
setup
out=$(send 1 late_send 'echo 2 > "$SB/herdr/offset"' /handoff)
assert_eq "scrolled after the second read: refused as a person" "$out" "3 composer-busy (changed)"
assert_eq "scrolled after the second read: nothing typed" "$(typed)" ""
sandbox_rm
setup
out=$(send 1 late_send ':' /handoff)
assert_eq "control: nothing changes after the second read, the send goes" "${out%% *}" 0
assert_eq "control: exactly the line is typed" "$(typed)" "RUN /handoff"
sandbox_rm

echo "== rework r2-2: a menu that opens before the final pane get refuses =="
# herdr reports `blocked` only on the final `pane get` (after the second read):
# both screen reads and the dialog check after the wait saw an idle pane. The
# check uses the reply the final get already has: a send through this pane
# makes 10 `pane get` calls with the check or without it (measured on b0571ab).
count_gets() {
  printf '#!/usr/bin/env bash\n[ "$1 $2" != "pane get" ] || echo get >> "$SB/gets.log"\nexec "%s" "$@"\n' \
    "$SB/fakebin/herdr" > "$SB/count-herdr"
  chmod +x "$SB/count-herdr"; MUX_HERDR="$SB/count-herdr"; : > "$SB/gets.log"
}
setup; count_gets
out=$(send 1 late_send 'echo blocked > "$SB/herdr/status"' /handoff)
assert_eq "blocked on the final get: refused as a person" "$out" "3 composer-busy (changed)"
assert_eq "blocked on the final get: nothing typed" "$(typed)" ""
assert_eq "blocked on the final get: no pane get added" "$(grep -c . "$SB/gets.log")" 10
sandbox_rm
setup; count_gets
out=$(send 1 late_send ':' /handoff)
assert_eq "control: idle on the final get, the send goes" "${out%% *}" 0
assert_eq "control: no pane get added" "$(grep -c . "$SB/gets.log")" 10
sandbox_rm

echo "== rework 3: the composer must be the last box, with no output under it =="
# A read whose clear composer is not the lowest thing on the screen (rows at column 0
# under it, or a lower box with a draft) is no clear composer.
setup
{ cat "$FX/composer-clear-a.txt"; for i in 1 2 3 4 5 6 7; do printf 'later output row %s\n' "$i"; done; } \
  > "$SB/herdr/recent.txt"
out=$(send 1 mux_send_line /handoff)
assert_eq "a clear box with 9 rows under it refuses" "$out" "3 composer-busy (text)"
assert_eq "rows under the box: nothing typed" "$(typed)" ""
sandbox_rm
setup
cat "$FX/composer-clear-a.txt" "$FX/composer-typed.txt" > "$SB/herdr/recent.txt"
out=$(send 1 mux_send_line /handoff)
assert_eq "a clear box above a lower box with a draft refuses" "$out" "3 composer-busy (text)"
assert_eq "two boxes: nothing typed" "$(typed)" ""
sandbox_rm

echo "== rework r2-1: no row under the composer may be another composer =="
# An old empty box with a draft prompt drawn under it, a few rows down:
# the presence check passes (the seat tag is there), the box reads empty, and
# only the row check can see the draft.
setup
{ cat "$FX/composer-clear-a.txt"; printf '❯ unsent draft\n'; } > "$SB/herdr/recent.txt"
out=$(send 1 mux_send_line /handoff)
assert_eq "a draft row under a clear box refuses" "$out" "3 composer-busy (text)"
assert_eq "a draft row under the box: nothing typed" "$(typed)" ""
sandbox_rm
setup; printf '0\n' > "$SB/herdr/offset"
{ cat "$FX/composer-clear-a.txt"; printf '❯ unsent draft\n'; } > "$SB/herdr/recent.txt"
out=$(send 0 mux_send_line /handoff)
assert_eq "a draft row under a clear box refuses at the bottom too" "$out" "3 composer-busy (text)"
sandbox_rm
setup
out=$(send 1 mux_send_line /handoff)
assert_eq "control: the clean fixture still sends" "${out%% *}" 0
assert_eq "control: exactly the line is typed" "$(typed)" "RUN /handoff"
sandbox_rm
# The status rows the harness draws, each one under the box, still send.
for row in '                                        ✔ Update installed · Restart to apply' \
           '                                        new task? /clear to save 171.8k tokens' \
           ' ■ msgs 12k · ■ sys 5k  40k/200k' ' Background tasks: 1 running'; do
  setup
  { cat "$FX/composer-clear-a.txt"; printf '%s\n' "$row"; } > "$SB/herdr/recent.txt"
  out=$(send 1 mux_send_line /handoff)
  assert_eq "control: a known status row under the box sends (${row##* })" "${out%% *}" 0
  sandbox_rm
done

echo "== rework r3-1: a status row matches its whole shape, never its start =="
# Codex round 3: rows that only START like a status row, under the empty box,
# were accepted, and the guard typed /handoff into what may be a draft or a menu.
for row in 'Context: unsent draft' 'Background tasks: choose a task' \
           'AUTO-HANDOFF arbitrary draft' 'auto mode on arbitrary draft' '■ arbitrary menu 1/2'; do
  for off in 6 0; do
    setup; printf '%s\n' "$off" > "$SB/herdr/offset"
    { cat "$FX/composer-clear-a.txt"; printf '%s\n' "$row"; } > "$SB/herdr/recent.txt"
    out=$(send 1 mux_send_line /handoff)
    assert_eq "offset $off: '$row' under the box refuses" "$out" "3 composer-busy (text)"
    assert_eq "offset $off: '$row': nothing typed" "$(typed)" ""
    sandbox_rm
  done
done
# Every real status row still sends: each distinct row under a composer box in
# the pane fixtures (bar the one fixture whose point is an unknown row), the
# Context and Background tasks rows of the session-a-menu fixtures, and rows
# cc-context-bar.sh renders (colour cells read as spaces; NO_COLOR letters).
real_rows() {
  python3 -B - "$SKILL_DIR/bin/limit-banner.py" "$FX" <<'PY'
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("banner", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
seen = []
for p in sorted(pathlib.Path(sys.argv[2]).glob("*.txt")):
    if p.name == "post-compact-visible-idle-arbitrary-row.txt":
        continue
    lines, heads = m.raw_rows(p.read_text())[:2]
    box = m.composer_box(lines, heads)
    for r in (lines[box[1] + 1:] if box else []):
        if r.strip() not in seen:
            seen.append(r.strip())
print("\n".join(seen))
PY
  printf '%s\n' 'Context: [████░░░░░░] 40k / 200k' 'Context: 40k / 200k' 'Background tasks: 1 running' \
    '                          ╱╱ ■ msgs 142k · ■ mem 9.6k · ■ skills 8.3k · ■ tools 5.2k …  172k/1m' \
    '                              ■ used 172k  172k/1m · run /context for categories' \
    'ISMMMMMMMMMMMMMMMMMM........## M msgs 442k · m mem 9.6k · S skills 8.3k · T tools 5.2k …  472k/1m'
  # Both rows the real cc-statusline.sh draws now (status line with this
  # checkout's location segment, then the context bar), colour stripped.
  sandbox_new; : > "$STATE/auto-handoff.armed"; : > "$STATE/context-bar.on"
  printf '{"session_id":"%s","model":{"display_name":"Opus 4.8 (1M context)"},"workspace":{"current_dir":"%s"},"context_window":{"used_percentage":17,"total_input_tokens":172300,"context_window_size":1000000,"current_usage":{"input_tokens":172300,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}' \
    "$SID" "$SKILL_DIR" | bash "$SKILL_DIR/bin/cc-statusline.sh" | sed 's/\x1b\[[0-9;]*m//g'
  sandbox_rm
}
real_list=$(real_rows)
n_real=0
while IFS= read -r row; do
  n_real=$(( n_real + 1 ))
  setup
  # Another seat's tag under the box is not this seat (the presence check):
  # the row carries this seat's tag, so only the row's shape is under test.
  { cat "$FX/composer-clear-a.txt"; printf '%s\n' "${row//⟨cc:*⟩/⟨cc:sess-a⟩}"; } > "$SB/herdr/recent.txt"
  out=$(send 1 mux_send_line /handoff)
  assert_eq "a real status row under the box sends: ${row:0:60}" "$out" "0  ()"
  assert_eq "parser: it is a known row, alone under the box: ${row:0:60}" "$(row_alone "$row")" 0
  sandbox_rm
done <<< "$real_list"
assert_eq "the real rows were found (26 distinct in the fixtures, 8 more)" "$n_real" 34

echo "== rework r3-2: a menu that opens after the second screen read refuses, at any offset =="
# herdr says `blocked` on exactly one `pane get` (status-once): the one in the
# second read's view check, right after its screen read. At the live bottom that
# get is the last one before the keys go. The check reads that same reply.
blocked_at_second_view() {
  eval "$(declare -f _mux_composer_view | sed '1s/_mux_composer_view/_real_composer_view/')"
  # shellcheck disable=SC2329  # mux-lib.sh's guard calls it by this name
  _mux_composer_view(){
    VIEWS=$(( ${VIEWS:-0} + 1 ))
    [ "$VIEWS" = 2 ] && echo blocked > "$SB/herdr/status-once"
    _real_composer_view "$@"
  }
  mux_send_line "$@"
}
for off in 0 6; do
  setup; printf '%s\n' "$off" > "$SB/herdr/offset"; count_gets
  out=$(send 1 blocked_at_second_view /handoff)
  assert_eq "offset $off: blocked on the second read's get refuses" "$out" "3 composer-busy (blocked)"
  assert_eq "offset $off: blocked on the second read's get: nothing typed" "$(typed)" ""
  assert_eq "offset $off: the blocked reply was used up by that get" \
    "$([ -f "$SB/herdr/status-once" ] && echo armed || echo used)" used
  refused_gets=$(grep -c . "$SB/gets.log")
  sandbox_rm
  setup; printf '%s\n' "$off" > "$SB/herdr/offset"; count_gets
  out=$(send 1 mux_send_line /handoff)
  assert_eq "control, offset $off: idle on every get, the send goes" "${out%% *}" 0
  # The refusal stops at the get that saw `blocked`: at the bottom that is the
  # control's last get, so no herdr call was added; scrolled, one fewer.
  assert_eq "offset $off: no pane get added" "$refused_gets" \
    "$(( $(grep -c . "$SB/gets.log") - (off > 0 ? 1 : 0) ))"
  sandbox_rm
done
# Scrolled, `blocked` only on the very last get (the one right before the keys).
setup; count_gets
out=$(send 1 late_send 'echo blocked > "$SB/herdr/status-once"' /handoff)
assert_eq "offset 6: blocked on the final get only still refuses" "$out" "3 composer-busy (changed)"
assert_eq "offset 6: blocked on the final get only: nothing typed" "$(typed)" ""
sandbox_rm

echo "== rework 4: the opt-in is never inherited by another sender =="
# pm-nudge-sweep.sh and session-resume-watch.sh each source mux-lib.sh in their
# own process. An exported MUX_SCROLLED_OK=1 in their environment must not let
# them through a scrolled pane. Each runs in a fresh bash, as those scripts do.
other_sender() { # $1 = offset; $2.. = the sender's own call after sourcing
  local off=$1; shift
  printf '%s\n' "$off" > "$SB/herdr/offset"
  MUX_SCROLLED_OK=1 BIN="$BIN" SID="$SID" bash -c '
    . "$BIN/mux-lib.sh"
    '"$*"' 2>/dev/null; rc=$?
    printf "%s %s (%s)" "$rc" "${MUX_REFUSAL_REASON:-}" "${MUX_COMPOSER_WHY:-}"'
}
setup
# pm-nudge-sweep.sh's own send: MUX/PANE set inline, no mux_init.
out=$(other_sender 6 'MUX=herdr PANE=w1:pX mux_stage_text "nudge text"')
assert_eq "pm-nudge send path, opt-in exported: a scrolled pane refuses" "$out" \
  "3 composer-busy (scrolled)"
assert_eq "pm-nudge, opt-in exported: nothing typed" "$(typed)" ""
out=$(other_sender 0 'MUX=herdr PANE=w1:pX mux_stage_text "nudge text"')
assert_eq "control: the same pm-nudge send at the live bottom goes" "${out%% *}" 0
: > "$SB/typed.log"
# session-resume-watch.sh's send: mux_init, then mux_send_line.
out=$(other_sender 6 'mux_init "$SID"; mux_send_line continue')
assert_eq "resume watcher, opt-in exported: a scrolled pane refuses" "$out" \
  "3 composer-busy (scrolled)"
assert_eq "resume watcher, opt-in exported: nothing typed" "$(typed)" ""
# The watcher sets it after sourcing: its children never see it.
out=$(MUX_SCROLLED_OK=1 bash -c '. "$1/mux-lib.sh"; MUX_SCROLLED_OK=1
  printf "%s/%s" "$MUX_SCROLLED_OK" "$(bash -c "printf %s \"\${MUX_SCROLLED_OK-unset}\"")"' _ "$BIN")
assert_eq "the watcher's own opt-in holds in its shell and is not exported" "$out" "1/unset"
sandbox_rm

echo "== G-b: the 10-min notice also reaches the seat's owner, once per episode =="
# The clock is $SB/now (MUX_CLOCK); session-send is faked by AUTODEV_LANE_CMD,
# which logs each call to lane.log and answers QUEUED (75). The Slack command
# stays lib.sh's tripwire: a page would land in $SB/real-send-attempt.
gb_setup() { # $1 = the seat's workdir, under the new sandbox
  setup; printf '0\n' > "$SB/herdr/offset"; live composer-typed
  printf '#!/usr/bin/env bash\ncat "$SB/now"\n' > "$SB/clock"
  cat > "$SB/fake-lane" <<'STUB'
#!/usr/bin/env bash
# The real lane refuses control and format characters (an emoji's zero-width
# joiner is one): such a line is REFUSED, not delivered.
if printf '%s' "$*" | LC_ALL=C grep -qF $'\xe2\x80\x8d'; then
  printf 'REFUSED %s\n' "$*" >> "$SB/lane.log"; exit 2
fi
# lane-fail-owner: the next notice to a Persona fails once (a lane outage).
case "$*" in
  *"--to persona:"*)
    if [ -f "$SB/lane-fail-owner" ]; then
      rm -f "$SB/lane-fail-owner"; printf 'FAILED %s\n' "$*" >> "$SB/lane.log"; exit 1
    fi ;;
esac
printf '%s\n' "$*" >> "$SB/lane.log"
exit 75
STUB
  chmod +x "$SB/clock" "$SB/fake-lane"
  : > "$SB/lane.log"
  export MUX_CLOCK="$SB/clock" AUTODEV_LANE_CMD="$SB/fake-lane" MUX_SENDER=auto-handoff-watch
  export AUTODEV_PERSONA_ROOT="$SB/Persona"
  printf '%s\n' "$SB/$1" > "$STATE/$SID.workdir"
}
plane() { # $1 = dir, $2 = persona JSON value; a plane's primary checkout
  mkdir -p "$1/.pm" "$1/.git"
  printf '{"persona": %s, "slug": "demo"}\n' "$2" > "$1/.pm/config.json"
}
ticks() { local t; for t in "$@"; do printf '%s\n' "$t" > "$SB/now"; send 1 mux_send_line /handoff >/dev/null; done; }
# The lines the lane took (not REFUSED or FAILED).
to_lines() { grep -v -e '^REFUSED ' -e '^FAILED ' "$SB/lane.log" | grep -o -- '--to [^ ]*'; }
no_page() {
  assert_no_file "$1: nothing paged (no Slack, no PI)" "$SB/real-send-attempt"
  assert_not_contains "$1: no lane line to anyone but the seat and its owner" \
    "$(to_lines | grep -v -e '--to w1:pX' -e '--to persona:')" "--to"
}

gb_setup Code/demo-pm; plane "$SB/Code/demo-pm" '"teacher"'
ticks 1000 1180 1360 1540
assert_eq "PM seat, 9 min: no notice" "$(grep -c . "$SB/lane.log")" 0
ticks 1600
assert_eq "PM seat, 10 min: the seat's lane and its Persona, one each" "$(to_lines)" \
  "$(printf -- '--to w1:pX\n--to persona:teacher')"
ticks 1780 1960 2140
assert_eq "PM seat: later refusals send nothing more" "$(grep -c . "$SB/lane.log")" 2
note=$(grep -- '--to persona:teacher' "$SB/lane.log")
assert_contains "owner notice names the pane" "$note" "pane w1:pX"
assert_contains "owner notice names the tab label" "$note" '(tab "seat tab")'
assert_contains "owner notice names the reason" "$note" "composer-busy (text)"
assert_contains "owner notice names what waits to be typed" "$note" "[/handoff]"
assert_contains "owner notice comes from the watcher" "$note" "--from autodev-auto-handoff-watch"
ids=$(grep -o -- '--id m-[0-9a-f]*' "$SB/lane.log" | sort -u | grep -c .)
assert_eq "the two notices carry different message ids" "$ids" 2
no_page "PM seat"
# A new episode after a send that went through: one more pair, no more.
live composer-clear-a; ticks 2200
live composer-typed; ticks 2300 2480 2660 2840 2900
assert_eq "PM seat, second episode: one more notice each" "$(to_lines | sort | uniq -c | awk '{print $1}' | paste -sd' ')" "2 2"
sandbox_rm

gb_setup Persona/grants/work; mkdir -p "$SB/Persona/grants/work"
ticks 1000 1300 1600 1900
assert_eq "Persona seat: its lane and Methods, one each" "$(to_lines)" \
  "$(printf -- '--to w1:pX\n--to persona:method')"
no_page "Persona seat"
sandbox_rm

gb_setup Persona/method; mkdir -p "$SB/Persona/method"
ticks 1000 1300 1600
assert_eq "the Method seat itself: only its own lane" "$(to_lines)" "--to w1:pX"
sandbox_rm

# Seats with no owner: a worker in a plane's worktree (.git is a file), a plane
# that names no Persona, a seat in an ordinary repo.
for case in worktree null plain; do
  gb_setup Code/x
  case "$case" in
    worktree) plane "$SB/Code/x" '"teacher"'; rmdir "$SB/Code/x/.git"; echo 'gitdir: /x' > "$SB/Code/x/.git" ;;
    null) plane "$SB/Code/x" null ;;
    plain) mkdir -p "$SB/Code/x/.git" ;;
  esac
  ticks 1000 1300 1600
  assert_eq "$case: only the seat's own lane" "$(to_lines)" "--to w1:pX"
  sandbox_rm
done

echo "== rework 5: the owner target from AUTODEV_ALERT_LANE_TO must be a Persona =="
gb_setup Persona/grants/work; mkdir -p "$SB/Persona/grants/work"
AUTODEV_ALERT_LANE_TO=w1:pPI ticks 1000 1300 1600 1900
assert_eq "a raw pane id as the Methods route: no owner notice, only the seat's lane" \
  "$(to_lines)" "--to w1:pX"
assert_contains "the refusal says why" "$(cat "$SB/mux.err")" \
  "AUTODEV_ALERT_LANE_TO=w1:pPI is not persona:<name>"
sandbox_rm
gb_setup Persona/grants/work; mkdir -p "$SB/Persona/grants/work"
AUTODEV_ALERT_LANE_TO=persona:methods-two ticks 1000 1300 1600
assert_eq "control: a persona:<name> route is taken" "$(to_lines)" \
  "$(printf -- '--to w1:pX\n--to persona:methods-two')"
sandbox_rm

echo "== rework 7: a failed owner notice is tried again, once it is taken no more =="
gb_setup Code/demo-pm; plane "$SB/Code/demo-pm" '"teacher"'; : > "$SB/lane-fail-owner"
ticks 1000 1300 1600
assert_eq "10 min, the owner's lane fails: the seat's notice went" "$(to_lines)" "--to w1:pX"
assert_eq "10 min: the owner notice was tried once" "$(grep -c '^FAILED ' "$SB/lane.log")" 1
ticks 1780
assert_eq "the next tick sends the owner notice once" "$(to_lines)" \
  "$(printf -- '--to w1:pX\n--to persona:teacher')"
ticks 1960 2140
assert_eq "later ticks send nothing more" "$(grep -c . "$SB/lane.log")" 3
ids=$(grep -- '--to persona:teacher' "$SB/lane.log" | grep -o -- '--id m-[0-9a-f]*' | sort -u | grep -c .)
assert_eq "the retry keeps the failed try's message id" "$ids" 1
sandbox_rm

echo "== rework 8: two seats with one owner never share a message id =="
# Two herdr servers can each hold a pane w1:p1: same pane id, same sender,
# same first refusal second, same owner. Only the agent session differs.
gb_setup Code/demo-pm
for s in sess-a sess-b; do
  ( . "$BIN/mux-lib.sh"; MUX=herdr PANE=w1:p1 MUX_SESSION=$s
    mux_lane_notice 1000 "a notice" persona:teacher 2>/dev/null )
done
assert_eq "one owner notice per seat, each with its own id" \
  "$(grep -o -- '--id m-[0-9a-f]*' "$SB/lane.log" | sort -u | grep -c .)" 2
sandbox_rm

echo "== rework 10: a tab label the lane would refuse still delivers =="
gb_setup Code/demo-pm; plane "$SB/Code/demo-pm" '"teacher"'
printf 'dev \xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x92\xbb seat\n' > "$SB/herdr/tab-label"
ticks 1000 1300 1600
assert_eq "a label holding a zero-width joiner: the owner notice is delivered" "$(to_lines)" \
  "$(printf -- '--to w1:pX\n--to persona:teacher')"
assert_eq "nothing was refused by the lane" "$(grep -c '^REFUSED ' "$SB/lane.log")" 0
assert_contains "the label keeps its visible characters" "$(grep -- '--to persona:' "$SB/lane.log")" \
  "(tab \"dev $(printf '\xf0\x9f\x91\xa9\xf0\x9f\x92\xbb') seat\")"
sandbox_rm
unset MUX_CLOCK MUX_SENDER AUTODEV_PERSONA_ROOT

echo "== G-b: the owner lookup on odd workdirs =="
# mux_seat_owner_lane reads <sid>.workdir; each form must name the right owner
# or none, and never fail the caller.
owner_of() { # $1 = workdir as written
  printf '%s\n' "$1" > "$STATE/$SID.workdir"
  ( . "$BIN/mux-lib.sh"; AUTODEV_PERSONA_ROOT="$SB/Persona" mux_seat_owner_lane "$SID"; printf 'rc=%s' "$?" )
}
setup
P="$SB/Code/demo-pm"; plane "$P" '"teacher"'
assert_eq "the plane root itself" "$(owner_of "$P")" "$(printf 'persona:teacher\nrc=0')"
ln -s "$SB/Code/gone" "$SB/dangling"
assert_eq "1. a dangling symbolic link" "$(owner_of "$SB/dangling")" "rc=0"
ln -s "$SB/loop-b" "$SB/loop-a"; ln -s "$SB/loop-a" "$SB/loop-b"
assert_eq "2. a symbolic link loop" "$(owner_of "$SB/loop-a")" "rc=0"
ln -s "$P" "$SB/link-to-plane"
assert_eq "3. a symbolic link to the plane directory" "$(owner_of "$SB/link-to-plane")" \
  "$(printf 'persona:teacher\nrc=0')"
# shellcheck disable=SC2088  # the literal, unexpanded tilde is the case under test
assert_eq "4. an unexpanded ~" "$(owner_of '~/Code/demo-pm')" "rc=0"
assert_eq "5. a relative path" "$(owner_of 'Code/demo-pm')" "rc=0"
Q="$SB/Code/it's a \"quoted\" plane"; plane "$Q" '"engineer"'
assert_eq "6. spaces and quotes in the name" "$(owner_of "$Q")" "$(printf 'persona:engineer\nrc=0')"
mkdir -p "$SB/Persona/re search/x"
assert_eq "6. spaces in a Persona workdir: still Methods" "$(owner_of "$SB/Persona/re search/x")" \
  "$(printf 'persona:method\nrc=0')"
mkdir -p "$SB/locked/inner"; plane "$SB/locked/inner" '"teacher"'; chmod 000 "$SB/locked"
if [ -r "$SB/locked" ]; then
  _pass "7. an unreadable parent (skipped: running as a user who reads mode-000 folders)"
else
  assert_eq "7. a parent the process cannot read" "$(owner_of "$SB/locked/inner")" "rc=0"
fi
chmod 755 "$SB/locked"
assert_eq "8. a glob that matches nothing" "$(owner_of "$SB/Code/*-nomatch")" "rc=0"
assert_eq "a malformed persona value names no one" \
  "$(plane "$P" '"te acher"'; owner_of "$P")" "rc=0"

echo "== rework 9: the plane's persona is read strictly =="
plane "$P" '"teacher\n"'
assert_eq "a persona with a trailing newline names no one" "$(owner_of "$P")" "rc=0"
printf '{"persona": "teacher"}}\n' > "$P/.pm/config.json"
assert_eq "malformed JSON after a valid value names no one" "$(owner_of "$P")" "rc=0"
printf '{"persona": "teacher"}\n{"persona": "engineer"}\n' > "$P/.pm/config.json"
assert_eq "two JSON documents name no one" "$(owner_of "$P")" "rc=0"
plane "$P" '"teacher"'
assert_eq "control: the same plane, well formed, names its Persona" "$(owner_of "$P")" \
  "$(printf 'persona:teacher\nrc=0')"

echo "== rework r2-3: a NUL inside the persona names no one =="
# Bash's $( ) drops the NUL, so only a check inside jq sees it.
plane "$P" '"teac\u0000her"'
assert_eq "a persona with a NUL in it names no one" "$(owner_of "$P")" "rc=0"
plane "$P" '"teacher"'
assert_eq "control: without the NUL it names its Persona" "$(owner_of "$P")" \
  "$(printf 'persona:teacher\nrc=0')"

echo "== rework 6: the workdir's spelling cannot change its owner =="
mkdir -p "$SB/Persona/method" "$SB/Persona/grants/work"
assert_eq "Persona/method/../grants is the grants seat: Methods owns it" \
  "$(owner_of "$SB/Persona/method/../grants/work")" "$(printf 'persona:method\nrc=0')"
assert_eq "Persona/grants/../method is the Method seat itself: no owner" \
  "$(owner_of "$SB/Persona/grants/../method")" "rc=0"
ln -s "$SB/Persona/grants" "$SB/into-grants"
assert_eq "3. a symbolic link into a Persona folder is that Persona: Methods owns it" \
  "$(owner_of "$SB/into-grants/work")" "$(printf 'persona:method\nrc=0')"
ln -s "$SB/Persona/method" "$SB/into-method"
assert_eq "3. a symbolic link to the Method folder is the Method seat: no owner" \
  "$(owner_of "$SB/into-method")" "rc=0"
# The other input forms, against autodev_persona_name (threshold-lib.sh), which
# the token line and the owner lookup share.
persona_of() ( . "$BIN/threshold-lib.sh"; AUTODEV_PERSONA_ROOT="$SB/Persona" autodev_persona_name "$1" )
ln -s "$SB/Persona/grants/gone" "$SB/dangling-grants"
assert_eq "1. a dangling link into a Persona folder resolves to that Persona" \
  "$(persona_of "$SB/dangling-grants")" grants
ln -s "$SB/Persona/grants/loop-b" "$SB/Persona/grants/loop-a"
ln -s "$SB/Persona/grants/loop-a" "$SB/Persona/grants/loop-b"
assert_eq "2. a link loop under a Persona folder does not resolve: no Persona" \
  "$(persona_of "$SB/Persona/grants/loop-a")" ""
assert_eq "3. a link to a Persona folder" "$(persona_of "$SB/into-grants")" grants
# shellcheck disable=SC2088  # the literal, unexpanded tilde is the case under test
assert_eq "4. an unexpanded ~ is no Persona" "$(persona_of '~/Persona/grants')" ""
assert_eq "5. a relative path is no Persona" \
  "$(cd "$SB" && persona_of 'Persona/grants')" ""
mkdir -p "$SB/Persona/it's \"q\" x/w"
assert_eq "6. spaces and quotes in a Persona name" "$(persona_of "$SB/Persona/it's \"q\" x/w")" \
  "it's \"q\" x"
mkdir -p "$SB/Persona/grants/locked/inner"; chmod 000 "$SB/Persona/grants/locked"
assert_eq "7. an unreadable parent inside a Persona folder" \
  "$(persona_of "$SB/Persona/grants/locked/inner")" grants
chmod 755 "$SB/Persona/grants/locked"
assert_eq "8. a glob that matches nothing, outside the Persona root" \
  "$(persona_of "$SB/Code/*-nomatch")" ""
assert_eq "the Persona root itself is no seat, however spelled" \
  "$(persona_of "$SB/Persona/grants/..")" ""
sandbox_rm

echo "== rework r4-2: a scrolled pane passes only after its offset held still 10 min =="
# The clocks are $SB/now (MUX_CLOCK, the wall) and $SB/mono (the monotonic
# seam), moved together here. Each tick is one watcher pass: one send attempt.
# No record is seeded: the first pass is the first sighting.
r4_setup() {
  setup; rm -f "$(still_file)"
  printf '#!/usr/bin/env bash\ncat "$SB/now"\n' > "$SB/clock"; chmod +x "$SB/clock"
  export MUX_CLOCK="$SB/clock"
}
pass_at() { # $1 = epoch; prints the send's "rc reason (why)"
  printf '%s\n' "$1" > "$SB/now"; printf '%s\n' "$1" > "$SB/mono"; send 1 mux_send_line /handoff
}
KEY=sess-a_sess-a   # the record's session key: our session / the pane's agent session
# The positive control: two reads 10 min apart, unfocused at one offset, an
# empty composer. It must type the line.
r4_setup
assert_eq "first sighting at offset 6: held" "$(pass_at 10000)" "3 composer-busy (scrolled-held)"
assert_eq "first sighting: nothing typed" "$(typed)" ""
assert_contains "first sighting: the log says held" "$(cat "$SB/mux.err")" \
  "pane w1:pX held: 6 rows up, unfocused, first seen at this offset"
assert_eq "the sighting is recorded per pane and session" "$(cat "$(still_file)")" "6 boot-a 10000 $KEY"
assert_eq "still for 3 min: held" "$(pass_at 10180)" "3 composer-busy (scrolled-held)"
assert_eq "still for 9 min 59 s: held" "$(pass_at 10599)" "3 composer-busy (scrolled-held)"
assert_eq "still for under 10 min: nothing typed" "$(typed)" ""
assert_eq "still for 10 min, read again: the send goes" "$(pass_at 10600)" "0  ()"
assert_eq "still for 10 min: exactly the line is typed" "$(typed)" "RUN /handoff"
scrolled_seen "still for 10 min"
sandbox_rm
unset MUX_CLOCK
# The watcher's own passes, on the real clock: the reload is retained until the
# pane has held still, then delivered.
reload_setup; rm -f "$(still_file)"
watch
assert_file "watcher, first sighting: the reload is retained" "$STATE/$SID.reload-pending"
assert_eq "watcher, first sighting: nothing typed" "$(typed)" ""
assert_contains "watcher, first sighting: held" "$(wlog)" "pane w1:pX held: 6 rows up"
still_since 6 600
watch
assert_eq "watcher, 10 min later: the reload is typed" "$(typed)" "RUN $RELOAD"
assert_no_file "watcher, 10 min later: the marker is cleared" "$STATE/$SID.reload-pending"
sandbox_rm

# The offset moved between two passes: the clock restarts at the new offset.
r4_setup
pass_at 10000 >/dev/null
printf '4\n' > "$SB/herdr/offset"
assert_eq "offset moved 6 -> 4 between passes, 10 min on: held" "$(pass_at 10600)" \
  "3 composer-busy (scrolled-held)"
assert_eq "offset moved: nothing typed" "$(typed)" ""
assert_eq "offset moved: the clock restarted at the new offset" "$(cat "$(still_file)")" "4 boot-a 10600 $KEY"
assert_eq "control: still at 4 for 10 more min, the send goes" "$(pass_at 11200)" "0  ()"
sandbox_rm

# A focus between passes restarts the clock, even once the pane is unfocused again.
r4_setup
pass_at 10000 >/dev/null
printf 'true\n' > "$SB/herdr/focused"
assert_eq "focused and scrolled: refused" "$(pass_at 10300)" "3 composer-busy (scrolled-focused)"
assert_no_file "the focus dropped the sighting" "$(still_file)"
printf 'false\n' > "$SB/herdr/focused"
assert_eq "unfocused again, 10 min after the first sighting: held" "$(pass_at 10600)" \
  "3 composer-busy (scrolled-held)"
assert_eq "focus between passes: nothing typed" "$(typed)" ""
assert_eq "control: 10 min after the focus left, the send goes" "$(pass_at 11200)" "0  ()"
sandbox_rm

# Back at the live bottom between passes: a later scroll is a new episode.
r4_setup
pass_at 10000 >/dev/null
printf '0\n' > "$SB/herdr/offset"; pass_at 10300 >/dev/null
printf '6\n' > "$SB/herdr/offset"; : > "$SB/typed.log"
assert_eq "scrolled again after the live bottom, 10 min after the first sighting: held" \
  "$(pass_at 10600)" "3 composer-busy (scrolled-held)"
assert_eq "after the live bottom: nothing typed" "$(typed)" ""
sandbox_rm

# A new agent session in the pane: the old session's sighting does not count.
r4_setup; still_since 6 3600 sess-old
assert_eq "a sighting under another session: held" "$(pass_at "$(date +%s)")" \
  "3 composer-busy (scrolled-held)"
assert_eq "new session: nothing typed" "$(typed)" ""
sandbox_rm

# A record that cannot be read restarts the clock.
for bad in 'garbage' '6' "6 boot-a 10000 $KEY extra" "6 boot-a -5 $KEY" "6 boot-a 99999 $KEY" \
           "6 10000" "6 boot-a 10000" ''; do
  r4_setup; mkdir -p "$(dirname "$(still_file)")"; printf '%s\n' "$bad" > "$(still_file)"
  assert_eq "record [$bad]: held" "$(pass_at 20000)" "3 composer-busy (scrolled-held)"
  assert_eq "record [$bad]: the clock restarted" "$(cat "$(still_file)")" "6 boot-a 20000 $KEY"
  sandbox_rm
done
r4_setup; rm -rf "$(dirname "$(still_file)")"; : > "$(dirname "$(still_file)")"
assert_eq "a record folder that cannot be made: held" "$(pass_at 20000)" \
  "3 composer-busy (scrolled-held)"
assert_contains "a record that cannot be written says so" "$(cat "$SB/mux.err")" \
  "cannot record the scroll offset"
sandbox_rm
# Odd things at the record's name: a dangling link, a link loop, a link to a
# folder, a folder. Each is replaced by a real record, and the clock then runs.
for odd in dangling loop dir-link dir; do
  r4_setup; f=$(still_file); mkdir -p "${f%/*}" "$SB/elsewhere"
  case "$odd" in
    dangling) ln -s "$SB/gone/record" "$f" ;;
    loop) ln -s "$f.b" "$f"; ln -s "$f" "$f.b" ;;
    dir-link) ln -s "$SB/elsewhere" "$f" ;;
    dir) mkdir "$f" ;;
  esac
  pass_at 10000 >/dev/null
  if [ "$odd" = dir ]; then
    # rm -f cannot remove a folder: no record can be kept, so held for good.
    assert_eq "$odd at the record: held, never sent" "$(pass_at 10600)" "3 composer-busy (scrolled-held)"
    assert_contains "$odd at the record: says it cannot record" "$(cat "$SB/mux.err")" \
      "cannot record the scroll offset"
  else
    assert_eq "$odd at the record: replaced by a real record" \
      "$([ -f "$f" ] && [ ! -L "$f" ] && cat "$f")" "6 boot-a 10000 $KEY"
    assert_eq "$odd at the record: still 10 min, the send goes" "$(pass_at 10600)" "0  ()"
  fi
  assert_eq "$odd at the record: nothing written elsewhere" "$(ls -A "$SB/elsewhere")" ""
  sandbox_rm
done
# A record folder the process cannot read: held, never sent.
r4_setup; f=$(still_file); mkdir -p "${f%/*}"; chmod 000 "${f%/*}"
if [ -r "${f%/*}" ]; then
  _pass "unreadable record folder (skipped: running as a user who reads mode-000 folders)"
else
  pass_at 10000 >/dev/null
  assert_eq "an unreadable record folder: held at 10 min" "$(pass_at 10600)" \
    "3 composer-busy (scrolled-held)"
fi
chmod 755 "${f%/*}"
sandbox_rm
# A pane id, session id or terminal id with a space, quotes, a ~, a relative ../ or a glob
# names one file inside the record folder, never a path outside it.
setup
# shellcheck disable=SC2088  # the literal, unexpanded tilde is the case under test
for id in "it's \"q\" s" '~/x' '../../escape' 'sess-*'; do
  f=$( . "$BIN/mux-lib.sh"; MUX=herdr PANE='w1:p 1' MUX_SESSION=$id MUX_VIEW_TERM=$id; _mux_still_file )
  assert_eq "session [$id]: the record stays in scroll-still/" "${f%/*}" "$STATE/scroll-still"
  assert_not_contains "session [$id]: no / in the name" "${f##*/}" "/"
  case "${f##*/}" in *[!A-Za-z0-9._-]*) _fail "session [$id]: unsafe name ${f##*/}" ;; *) _pass "session [$id]: a safe name" ;; esac
done
sandbox_rm
# The 10 min is a named constant; the environment cannot shorten it.
r4_setup; pass_at 10000 >/dev/null
assert_eq "MUX_SCROLL_STILL_S=1 in the environment: still held at 9 min" \
  "$(MUX_SCROLL_STILL_S=1 pass_at 10540)" "3 composer-busy (scrolled-held)"
sandbox_rm
unset MUX_CLOCK

# A focus seen only on the final check before the keys restarts the clock too.
setup
out=$(send 1 late_send 'echo true > "$SB/herdr/focused"' /handoff)
assert_eq "focused right before the keys: refused" "$out" "3 composer-busy (changed)"
assert_no_file "focused right before the keys: the sighting is dropped" "$(still_file)"
sandbox_rm

echo "== rework r4-5: a free-text draft refuses, scrolled or at the bottom =="
# Several plain lines in the composer, one with a ❯ inside a sentence: the
# accidental draft the guard is for (the threat model in mux-lib.sh).
draft_screen() {
  python3 - "$FX/composer-clear-a.txt" "$SB/herdr/recent.txt" <<'PY'
import sys
from pathlib import Path
s = Path(sys.argv[1]).read_text()
draft = ("❯ Thanks, two things before you go on:\n"
         "  first, the table in section 2 is off by one row\n"
         "  second, when the prompt shows ❯ again, wait for me\n"
         "  and do not run the migration yet\n")
assert "❯\n" in s
Path(sys.argv[2]).write_text(s.replace("❯\n", draft, 1))
PY
}
for off in 6 0; do
  setup; printf '%s\n' "$off" > "$SB/herdr/offset"; draft_screen
  out=$(send 1 mux_send_line /handoff)
  assert_eq "offset $off: a several-line free-text draft refuses" "$out" "3 composer-busy (text)"
  assert_eq "offset $off: the draft: nothing typed" "$(typed)" ""
  live composer-clear-a; still_since 6 600   # the draft restarted the clock (r5)
  out=$(send 1 mux_send_line /handoff)
  assert_eq "control, offset $off: the same pane without the draft sends" "${out%% *}" 0
  sandbox_rm
done

echo "== rework r4-3: a location with a space or a + in the status row still sends =="
for loc in 'my repo@main [primary]' 'demo@feature+ok [wt:trial+1]'; do
  for off in 6 0; do
    setup; printf '%s\n' "$off" > "$SB/herdr/offset"
    { cat "$FX/composer-clear-a.txt"
      printf '   🔴 AUTO-HANDOFF: ARMED  ⟨cc:sess-a⟩  Opus 4.8 172.3k (17.0%%)  %s\n' "$loc"; } \
      > "$SB/herdr/recent.txt"
    out=$(send 1 mux_send_line /handoff)
    assert_eq "offset $off: '$loc' in the status row sends" "$out" "0  ()"
    assert_eq "offset $off: '$loc': exactly the line is typed" "$(typed)" "RUN /handoff"
    sandbox_rm
  done
done

echo "== rework r5-1: a draft of whitespace alone refuses, scrolled or at the bottom =="
# The composer gets "❯ " + the draft, as Claude Code draws it; the clean fixture
# is the control. herdr's read carries no row padding, so a space beyond the one
# after ❯ was typed.
blank_draft() { # $1 = the draft text
  DRAFT=$1 python3 - "$FX/composer-clear-a.txt" "$SB/herdr/recent.txt" <<'PY'
import os, sys
from pathlib import Path
s = Path(sys.argv[1]).read_text()
assert "❯\n" in s
Path(sys.argv[2]).write_text(s.replace("❯\n", "❯ " + os.environ["DRAFT"] + "\n", 1))
PY
}
for off in 6 0; do
  for name in newlines spaces tab ideographic mixed; do
    case "$name" in
      newlines) d=$'\n\n' ;;
      spaces) d='   ' ;;
      tab) d=$'\t' ;;
      ideographic) d=$'　' ;;
      mixed) d=$' \t　\n ' ;;
    esac
    setup; printf '%s\n' "$off" > "$SB/herdr/offset"; blank_draft "$d"
    out=$(send 1 mux_send_line /handoff)
    assert_eq "offset $off: a draft of $name alone refuses" "$out" "3 composer-busy (text)"
    assert_eq "offset $off, $name: nothing typed" "$(typed)" ""
    sandbox_rm
  done
  # The control: the harness's own "❯ " (one space, as herdr reads a real pane).
  setup; printf '%s\n' "$off" > "$SB/herdr/offset"; blank_draft ''
  assert_eq "control, offset $off: \"❯ \" with its one space sends" \
    "$(send 1 mux_send_line /handoff)" "0  ()"
  assert_eq "control, offset $off: exactly the line is typed" "$(typed)" "RUN /handoff"
  sandbox_rm
done
# A blank line typed during the quiet wait is a key between the reads: inside
# the box, and among the rows under it, which the two reads compare.
for off in 6 0; do
  setup; printf '%s\n' "$off" > "$SB/herdr/offset"
  at_wait 'python3 -c "import sys; p=sys.argv[1]; s=open(p).read(); open(p,\"w\").write(s.replace(\"❯\n\",\"❯\n\n\",1))" "$SB/herdr/recent.txt"'
  out=$(send 1 mux_send_line /handoff)
  assert_eq "offset $off: a blank line typed into the box in the wait refuses" "${out%% (*}" "3 composer-busy"
  assert_eq "offset $off: blank line in the box: nothing typed" "$(typed)" ""
  sandbox_rm
  setup; printf '%s\n' "$off" > "$SB/herdr/offset"
  at_wait 'python3 -c "import sys; p=sys.argv[1]; s=open(p).read(); open(p,\"w\").write(s.replace(\"  ⏵⏵ auto\",\"\n  ⏵⏵ auto\",1))" "$SB/herdr/recent.txt"'
  out=$(send 1 mux_send_line /handoff)
  assert_eq "offset $off: a blank line among the rows under the box, in the wait: changed" \
    "$out" "3 composer-busy (changed)"
  assert_eq "offset $off: blank line under the box: nothing typed" "$(typed)" ""
  sandbox_rm
done
# The parser itself, on real captures and on our own staged text.
lb() { python3 "$SKILL_DIR/bin/limit-banner.py" --composer-clear "$@" >/dev/null 2>&1; echo $?; }
for fx in idle-prompt presence-clear limit-live limit-live-glued composer-clear-a; do
  assert_eq "real capture $fx: still reads empty with --exact-spaces" \
    "$(lb --exact-spaces < "$FX/$fx.txt")" 0
done
stage_screen() { # $1 = what follows "❯ "
  DRAFT=$1 python3 -c 'import os,sys; s=open(sys.argv[1]).read(); print(s.replace("❯\n", "❯ "+os.environ["DRAFT"]+"\n", 1), end="")' \
    "$FX/composer-clear-a.txt"
}
assert_eq "expect: our staged text alone reads as ours" \
  "$(stage_screen '/handoff' | lb --exact-spaces --expect /handoff)" 0
assert_eq "expect: our text plus a typed blank line refuses" \
  "$(stage_screen $'/handoff\n' | lb --exact-spaces --expect /handoff)" 1
assert_eq "expect: our text plus typed spaces refuses" \
  "$(stage_screen '/handoff   ' | lb --exact-spaces --expect /handoff)" 1
assert_eq "expect: our text plus a typed U+3000 refuses" \
  "$(stage_screen $'/handoff　' | lb --exact-spaces --expect /handoff)" 1
assert_eq "no --exact-spaces (a tmux read keeps padding): trailing spaces still read empty" \
  "$(stage_screen '      ' | lb)" 0
assert_eq "no --exact-spaces: a tab still refuses" "$(stage_screen $'\t' | lb)" 1
assert_eq "no --exact-spaces: a blank row in the box still refuses" "$(stage_screen $'\n' | lb)" 1
assert_eq "codex: the prompt row with typed spaces and no placeholder refuses" \
  "$(sed 's/^› Ask Codex to do anything$/›    /' "$FX/codex-idle.txt" | lb --exact-spaces --harness codex)" 1
assert_eq "codex: a U+3000 on the prompt row refuses" \
  "$(sed $'s/^› Ask Codex to do anything$/› 　/' "$FX/codex-idle.txt" | lb --harness codex)" 1
assert_eq "codex control: the placeholder reads empty" \
  "$(lb --exact-spaces --harness codex < "$FX/codex-idle.txt")" 0

echo "== rework r5-2: an interruption on the way to the keys restarts the clock =="
# First sight at T, an interruption at T+300, the clean pane again at T+600:
# held. The interruption dropped the record, so T+600 is a new first sighting,
# and the control at T+1200 sends.
interrupt_case() { # $1 = label, $2 = how to interrupt, $3 = how to restore, $4 = the refusal
  r4_setup
  assert_eq "$1: first sighting held" "$(pass_at 10000)" "3 composer-busy (scrolled-held)"
  eval "$2"
  assert_eq "$1 at T+300: refused" "$(pass_at 10300)" "$4"
  assert_no_file "$1: the sighting is dropped" "$(still_file)"
  eval "$3"
  assert_eq "$1, clean again at T+600: held" "$(pass_at 10600)" "3 composer-busy (scrolled-held)"
  assert_eq "$1: nothing typed" "$(typed)" ""
  assert_eq "$1, control: 10 min after the interruption the send goes" "$(pass_at 11200)" "0  ()"
  sandbox_rm
}
interrupt_case "a menu" 'live session-a-menu-notice' 'live composer-clear-a' "3 dialog ()"
interrupt_case "a presence refusal (another seat's tag at the bottom)" \
  'sed -i "s/⟨cc:sess-a⟩/⟨cc:sess-b⟩/" "$SB/herdr/recent.txt"' 'live composer-clear-a' \
  "3 presence ()"
interrupt_case "an unreadable screen (refused at the presence read)" \
  'rm -f "$SB/herdr/recent.txt"; : > "$SB/herdr/visible.txt"' 'live composer-clear-a' \
  "3 presence ()"
interrupt_case "a blocked pane" 'echo blocked > "$SB/herdr/status"' 'echo idle > "$SB/herdr/status"' \
  "3 dialog ()"
unset MUX_CLOCK
# The watcher's busy gate: a working pane defers before any send, and that
# deferral restarts the clock too.
reload_setup; still_since 6 300
printf 'working\n' > "$SB/herdr/status"
watch
assert_contains "watcher, busy: deferred at the busy gate" "$(wlog)" "DEFER reload-pending"
assert_no_file "watcher, busy: the sighting is dropped" "$(still_file)"
printf 'idle\n' > "$SB/herdr/status"
printf '%s\n' $(( $(cat "$SB/mono") + 300 )) > "$SB/mono"
watch
assert_eq "watcher, idle again 10 min after the first sighting: nothing typed" "$(typed)" ""
assert_file "watcher, idle again: the reload is retained" "$STATE/$SID.reload-pending"
assert_contains "watcher, idle again: a first sighting" "$(wlog)" "first seen at this offset"
printf '%s\n' $(( $(cat "$SB/mono") + 600 )) > "$SB/mono"
watch
assert_eq "watcher, control: 10 min after the busy pass the reload is typed" "$(typed)" "RUN $RELOAD"
sandbox_rm
# Another sender's refusal says nothing about the watcher's clock: pm-nudge
# refuses a scrolled pane plainly, and the record stays.
setup
out=$(send 0 mux_send_line /handoff)
assert_eq "no opt-in: refused as scrolled" "$out" "3 composer-busy (scrolled)"
assert_file "no opt-in: the watcher's sighting is kept" "$(still_file)"
sandbox_rm

echo "== rework r5-3: a reset that fails keeps the pane held until one succeeds =="
for mode in 555 000; do
  r4_setup; pass_at 10000 >/dev/null
  d=$(dirname "$(still_file)"); chmod "$mode" "$d"
  if [ "$mode" = 555 ] && [ -w "$d" ]; then
    _pass "read-only record folder (skipped: running as a user who writes mode-555 folders)"
    chmod 755 "$d"; sandbox_rm; continue
  fi
  printf 'true\n' > "$SB/herdr/focused"
  assert_eq "folder mode $mode, focused at T+300: refused" "$(pass_at 10300)" \
    "3 composer-busy (scrolled-focused)"
  assert_contains "folder mode $mode: the failed reset is logged" "$(cat "$SB/mux.err")" \
    "cannot reset the scroll record of pane w1:pX"
  assert_file "folder mode $mode: the failed reset is marked" "$STATE/scroll-still-reset/w1_pX.sess-a"
  printf 'false\n' > "$SB/herdr/focused"
  assert_eq "folder mode $mode, unfocused at T+600: held" "$(pass_at 10600)" \
    "3 composer-busy (scrolled-held)"
  # The folder is writable again, the old record (from before the focus) is
  # still there: the mark makes the next pass reset it, not trust it.
  chmod 755 "$d"
  assert_eq "folder mode $mode, writable again at T+700: held, the clock restarts" \
    "$(pass_at 10700)" "3 composer-busy (scrolled-held)"
  assert_eq "folder mode $mode: the new record starts at T+700" "$(cat "$(still_file)")" \
    "6 boot-a 10700 $KEY"
  assert_no_file "folder mode $mode: the mark is gone once a reset succeeds" \
    "$STATE/scroll-still-reset/w1_pX.sess-a"
  assert_eq "folder mode $mode: nothing typed" "$(typed)" ""
  assert_eq "folder mode $mode, control: 10 min after the restart the send goes" \
    "$(pass_at 11300)" "0  ()"
  sandbox_rm
done
unset MUX_CLOCK

# 8. A reset with no record to remove (its glob matches nothing) succeeds and
# leaves no mark.
setup; rm -f "$(still_file)"
assert_eq "a reset with no record: succeeds" \
  "$( . "$BIN/mux-lib.sh"; MUX=herdr PANE=w1:pX MUX_SESSION=$SID; _mux_still_reset; echo $?)" 0
assert_no_file "a reset with no record: no mark" "$STATE/scroll-still-reset/w1_pX.sess-a"
sandbox_rm

echo "== rework r5-4: the 10 min is monotonic time, not the wall clock =="
r4_setup; pass_at 10000 >/dev/null
printf '10600\n' > "$SB/now"   # the wall clock jumps 10 min; no time passed
assert_eq "a +600 wall-clock jump alone: held" "$(send 1 mux_send_line /handoff)" \
  "3 composer-busy (scrolled-held)"
assert_eq "wall jump: nothing typed" "$(typed)" ""
printf '10600\n' > "$SB/mono"
assert_eq "control: 600 monotonic seconds later, the send goes" \
  "$(send 1 mux_send_line /handoff)" "0  ()"
sandbox_rm
# A reboot: a new boot id restarts the clock, whatever the uptime says.
r4_setup; pass_at 10000 >/dev/null
printf 'boot-b\n' > "$SB/boot"
assert_eq "a new boot id: held" "$(pass_at 20000)" "3 composer-busy (scrolled-held)"
assert_eq "a new boot id: the clock restarted under it" "$(cat "$(still_file)")" \
  "6 boot-b 20000 $KEY"
assert_eq "control: 10 min into the new boot, the send goes" "$(pass_at 20600)" "0  ()"
sandbox_rm
# A monotonic clock that cannot be read holds the pane.
r4_setup
printf '#!/usr/bin/env bash\necho garbage\n' > "$SB/mono-clock"
assert_eq "an unreadable monotonic clock: held" "$(pass_at 10000)" \
  "3 composer-busy (scrolled-held)"
assert_contains "an unreadable monotonic clock is logged" "$(cat "$SB/mux.err")" \
  "cannot read the monotonic clock"
sandbox_rm
unset MUX_CLOCK

echo "== rework r5-5: the record is keyed by herdr's terminal and the agent session =="
# Another server's pane with the same id is another terminal: its own clock.
r4_setup; pass_at 10000 >/dev/null
printf 'term-b\n' > "$SB/herdr/terminal"
assert_eq "another terminal under the same pane id, 10 min on: held" "$(pass_at 10600)" \
  "3 composer-busy (scrolled-held)"
assert_eq "another terminal: nothing typed" "$(typed)" ""
assert_eq "control: that terminal 10 min later, the send goes" "$(pass_at 11200)" "0  ()"
sandbox_rm
# Agent sessions A, then B, then A again in the pane: the clock restarts.
r4_setup; pass_at 10000 >/dev/null
printf 'sess-b\n' > "$SB/herdr/asess"
assert_eq "session B in the pane at T+300: held" "$(pass_at 10300)" "3 composer-busy (scrolled-held)"
printf 'sess-a\n' > "$SB/herdr/asess"
assert_eq "session A again at T+600: held" "$(pass_at 10600)" "3 composer-busy (scrolled-held)"
assert_eq "A -> B -> A: nothing typed" "$(typed)" ""
assert_eq "control: A 10 min after it came back, the send goes" "$(pass_at 11200)" "0  ()"
sandbox_rm
# A terminal or agent session herdr does not name (or names oddly) has no key.
for bad in 'term x' ''; do
  r4_setup; still_since 6 600; printf '%s\n' "$bad" > "$SB/herdr/terminal"
  assert_eq "terminal [$bad]: refused as scrolled" "$(pass_at 10000)" "3 composer-busy (scrolled)"
  sandbox_rm
  r4_setup; printf '%s\n' "$bad" > "$SB/herdr/asess"
  assert_eq "agent session [$bad]: refused as scrolled" "$(pass_at 10000)" "3 composer-busy (scrolled)"
  sandbox_rm
done
unset MUX_CLOCK

echo "== rework r6-1: a Codex draft of newlines, or of spaces and newlines, refuses =="
# Codex draws one blank gap row between its prompt row and its footer; a
# newline typed into the composer adds a row (Codex indents it two spaces,
# which herdr's read trims). The placeholder goes once the composer holds
# anything, so the prompt row reads as a bare "›".
codex_draft() { # $1 = the rows that replace the placeholder row
  ROWS=$1 python3 -c 'import os,sys; s=open(sys.argv[1]).read(); assert "› Ask Codex to do anything\n" in s; print(s.replace("› Ask Codex to do anything\n", os.environ["ROWS"]+"\n", 1), end="")' \
    "$FX/codex-idle.txt"
}
for h in codex any; do
  for x in --exact-spaces ''; do
    assert_eq "codex ($h ${x:-no-exact}): a newline-only draft refuses" \
      "$(codex_draft $'›\n' | lb $x --harness "$h")" 1
    assert_eq "codex ($h ${x:-no-exact}): a draft of two newlines refuses" \
      "$(codex_draft $'›\n\n' | lb $x --harness "$h")" 1
    assert_eq "codex ($h ${x:-no-exact}): a draft of spaces and newlines refuses" \
      "$(codex_draft $'›\n     \n  ' | lb $x --harness "$h")" 1
    assert_eq "codex control ($h ${x:-no-exact}): the bare prompt row with its one gap reads empty" \
      "$(codex_draft '›' | lb $x --harness "$h")" 0
    assert_eq "codex control ($h ${x:-no-exact}): the placeholder with its one gap reads empty" \
      "$(lb $x --harness "$h" < "$FX/codex-idle.txt")" 0
  done
done
assert_eq "codex control: the old footer's one gap still reads empty" \
  "$(lb --exact-spaces --harness codex < "$FX/codex-old-footer.txt")" 0
assert_eq "codex control: the notice footer's one gap still reads empty" \
  "$(lb --exact-spaces --harness codex < "$FX/codex-idle-notice.txt")" 0

echo "== rework r6-2: a location cc_location renders with # or = still sends =="
# cc_location prints the branch as git names it (symbolic-ref --short), and a
# worktree's folder carries its branch's name: git allows "#" and "=" in both.
for loc in 'demo@fix#123 [primary]' 'demo@feat=foo [wt:demo-feat=foo]' \
           'demo@fix#123* [wt:demo-fix#123]' 'demo@a1b2c3d [!primary]' 'demo@? [primary]'; do
  for off in 6 0; do
    setup; printf '%s\n' "$off" > "$SB/herdr/offset"
    { cat "$FX/composer-clear-a.txt"
      printf '   🔴 AUTO-HANDOFF: ARMED  ⟨cc:sess-a⟩  Opus 4.8 172.3k (17.0%%)  %s\n' "$loc"; } \
      > "$SB/herdr/recent.txt"
    out=$(send 1 mux_send_line /handoff)
    assert_eq "offset $off: '$loc' in the status row sends" "$out" "0  ()"
    assert_eq "offset $off: '$loc': exactly the line is typed" "$(typed)" "RUN /handoff"
    sandbox_rm
  done
done
# Not anything goes: what git cannot hold in a branch, or a draft after the
# location, still refuses.
status_loc() { # $1 = the location; prints the parser's exit code
  row_alone "   🔴 AUTO-HANDOFF: ARMED  ⟨cc:sess-a⟩  Opus 4.8 172.3k (17.0%)  $1"
}
for loc in 'demo@fix#123 [primary]' 'demo@feat=foo [wt:demo-feat=foo]' \
           'my repo@main [primary]' 'demo@feature+ok [wt:trial+1]'; do
  assert_eq "parser: '$loc' reads as a status row" "$(status_loc "$loc")" 0
done
# (A worktree folder "a  b" is a name cc_location renders: rework r7-1 below.)
for loc in 'demo@fix 123 [primary]' 'demo@a:b [primary]' 'demo@a[b] [primary]' \
           'demo@main [primary] and an unsent draft' 'demo@main  [primary]' \
           'demo@main [primary'; do
  assert_eq "parser: '$loc' is no status row: refused" "$(status_loc "$loc")" 1
done

echo "== rework r7-1: every folder name cc_location renders still sends =="
# A repo or worktree name is a folder's basename, and a folder may hold any
# character but "/" and NUL: "[", "]", a run of spaces. Each row here is what
# the real cc_location prints for real git checkouts so named (colour
# stripped), under the box, scrolled and at the bottom.
real_loc() { # $1 = the checkout; prints cc_location's text, colour stripped
  ( . "$SKILL_DIR/../bin/lib/cc-statusline-lib.sh"; cc_location "$1" ) | sed 's/\x1b\[[0-9;]*m//g'
}
loc_git() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -c user.name=t -c user.email=t@t "$@"; }
locs_setup() { # real checkouts under $SB/loc; prints one location per line
  local r
  for r in 'my [repo]' 'trial  1' ' x ]['; do
    loc_git init -q -b main "$SB/loc/$r" && loc_git -C "$SB/loc/$r" commit -q --allow-empty -m x
    real_loc "$SB/loc/$r"; echo
  done
  loc_git -C "$SB/loc/my [repo]" worktree add -q -b feat "$SB/loc/trial  2 [wt]" >/dev/null 2>&1
  real_loc "$SB/loc/trial  2 [wt]"; echo
}
sandbox_new; r7_locs=$(locs_setup); sandbox_rm
assert_eq "the real locations were rendered" "$r7_locs" "$(printf '%s\n' \
  '  my [repo]@main [primary]' '  trial  1@main [primary]' '   x ][@main [primary]' \
  '  my [repo]@feat [wt:trial  2 [wt]]')"
while IFS= read -r loc; do
  for off in 6 0; do
    setup; printf '%s\n' "$off" > "$SB/herdr/offset"
    { cat "$FX/composer-clear-a.txt"
      printf '   🔴 AUTO-HANDOFF: ARMED  ⟨cc:sess-a⟩  Opus 4.8 172.3k (17.0%%)%s  spar:12%%\n' "$loc"; } \
      > "$SB/herdr/recent.txt"
    out=$(send 1 mux_send_line /handoff)
    assert_eq "offset $off: '${loc#  }' in the status row sends" "$out" "0  ()"
    assert_eq "offset $off: '${loc#  }': exactly the line is typed" "$(typed)" "RUN /handoff"
    sandbox_rm
  done
  assert_eq "parser: '${loc#  }' reads as a status row" "$(status_loc "${loc#  }")" 0
done <<< "$r7_locs"
assert_eq "parser: a worktree folder 'a  b' reads as a status row" \
  "$(status_loc 'demo@main [wt:a  b]')" 0
# Still not anything after the tokens: a branch git cannot hold, or text after
# the marker, refuses (the r6-2 cases above), and so does a free-text draft line
# with no status-row head.
assert_eq "parser: a draft line naming a location is no status row" \
  "$( { cat "$FX/composer-clear-a.txt"; printf '%s\n' 'please look at my [repo]@main [primary]'; } |
      lb --exact-spaces)" 1

echo "== rework r7-2: the context bar at zero tokens still sends =="
# cc-context-bar.sh with no /context snapshot and 0 tokens used draws no legend
# item: the bar, then "0/200k · run /context for categories". The rows here
# are its real output, in colour (cells read as spaces) and with NO_COLOR.
zero_bar() { # $1 = NO_COLOR value
  mkdir -p "$SB/cbar"
  printf '{"context_window":{"current_usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0},"context_window_size":200000}}' |
    NO_COLOR=$1 bash "$SKILL_DIR/bin/cc-context-bar.sh" "$SB/cbar" sid-zero "" | sed 's/\x1b\[[0-9;]*m//g'
}
for nc in '' 1; do
  sandbox_new; bar=$(zero_bar "$nc"); sandbox_rm
  assert_contains "NO_COLOR=[$nc]: the real bar has no legend item" "$bar" \
    "   0/200k · run /context for categories"
  for off in 6 0; do
    setup; printf '%s\n' "$off" > "$SB/herdr/offset"
    { cat "$FX/composer-clear-a.txt"; printf '%s\n' "$bar"; } > "$SB/herdr/recent.txt"
    out=$(send 1 mux_send_line /handoff)
    assert_eq "NO_COLOR=[$nc], offset $off: the zero-token bar under the box sends" "$out" "0  ()"
    assert_eq "NO_COLOR=[$nc], offset $off: exactly the line is typed" "$(typed)" "RUN /handoff"
    sandbox_rm
  done
  assert_eq "parser, NO_COLOR=[$nc]: the zero-token bar reads as a status row" \
    "$(row_alone "$bar")" 0
done
assert_eq "parser: a bare '0/200k' with a typed tail is no status row" \
  "$( { cat "$FX/composer-clear-a.txt"; printf '%s\n' '0/200k and then some'; } | lb --exact-spaces)" 1

echo "== rework r7-3: a reset clears only its own pane's record =="
# Two herdr servers each hold a pane w1:pX (terminals term-a and term-b). Our
# seat's pane on term-a has sat still for 10 min; the other server's pane is
# focused, which resets its own clock. Ours must still send.
r4_setup; pass_at 10000 >/dev/null
rec_a=$(still_file)
printf 'term-b\n' > "$SB/herdr/terminal"; printf 'true\n' > "$SB/herdr/focused"
assert_eq "term-b focused: refused" "$(pass_at 10300)" "3 composer-busy (scrolled-focused)"
assert_file "term-b's reset leaves term-a's record" "$rec_a"
printf 'term-a\n' > "$SB/herdr/terminal"; printf 'false\n' > "$SB/herdr/focused"
assert_eq "term-a, still 10 min on: the send goes" "$(pass_at 10600)" "0  ()"
assert_eq "term-a: exactly the line is typed" "$(typed)" "RUN /handoff"
sandbox_rm
# A reset with no terminal known (a refusal before any pane get) by another
# seat leaves our record; our own such reset clears it (the r5-2 cases).
r4_setup; pass_at 10000 >/dev/null
rec_a=$(still_file)
( . "$BIN/mux-lib.sh"; MUX=herdr PANE=w1:pX MUX_SESSION=sess-other MUX_VIEW_TERM=; _mux_still_reset )
assert_file "another seat's reset with no terminal leaves our record" "$rec_a"
assert_eq "control: still 10 min on, the send goes" "$(pass_at 10600)" "0  ()"
sandbox_rm
r4_setup; pass_at 10000 >/dev/null
rec_a=$(still_file)
( . "$BIN/mux-lib.sh"; MUX=herdr PANE=w1:pX MUX_SESSION=$SID MUX_VIEW_TERM=; _mux_still_reset )
assert_no_file "our own reset with no terminal clears our record" "$rec_a"
assert_eq "control: after our own reset, 10 min on: held" "$(pass_at 10600)" \
  "3 composer-busy (scrolled-held)"
sandbox_rm
# The other server's record cannot be removed (a non-empty folder at its
# name): its failed reset holds only its own seat, never ours.
r4_setup; pass_at 10000 >/dev/null
rec_a=$(still_file); mkdir -p "${rec_a%.*}.term-b/x"
( . "$BIN/mux-lib.sh"; MUX=herdr PANE=w1:pX MUX_SESSION=sess-other MUX_VIEW_TERM=term-b
  _mux_still_reset 2>/dev/null; echo "rc=$?" ) > "$SB/other-reset"
assert_eq "the other seat's reset fails" "$(cat "$SB/other-reset")" "rc=1"
assert_file "our record is left" "$rec_a"
assert_file "the failed reset marks the other seat" "$STATE/scroll-still-reset/w1_pX.sess-other"
assert_no_file "and not ours" "$STATE/scroll-still-reset/w1_pX.sess-a"
assert_eq "control: our pane, still 10 min on, the send goes" "$(pass_at 10600)" "0  ()"
sandbox_rm
unset MUX_CLOCK

echo "== I-1037: a reset that cannot read a record of this pane keeps the pane held =="
# A reset with no terminal known removes this pane's records that carry our
# session. A record it cannot read may be ours: it is kept (never removed
# unproven), and the reset fails and marks, so the pane stays held until a
# later reset succeeds. Each case starts in a new sandbox, and asserts no mark
# before its own failing reset.
noterm_reset() { # $1 = the resetting seat's session (default ours); prints "rc=N"
  ( . "$BIN/mux-lib.sh"; MUX=herdr PANE=w1:pX MUX_SESSION=${1:-$SID} MUX_VIEW_TERM=
    _mux_still_reset 2>>"$SB/mux.err"; echo "rc=$?" )
}
unreadable() { # $1 = a file chmod 000 just made; 0 = this user cannot read it
  [ ! -r "$1" ] && return 0
  _pass "unreadable record (skipped: running as a user who reads mode-000 files)"
  return 1
}
# 1. Our own record, unreadable: the reset fails, marks, keeps it; a send is held.
r4_setup; pass_at 10000 >/dev/null
rec=$(still_file); mark="$STATE/scroll-still-reset/w1_pX.sess-a"
chmod 000 "$rec"
if unreadable "$rec"; then
  assert_no_file "unreadable own record: no mark before the reset" "$mark"
  assert_eq "unreadable own record, no terminal: the reset fails" "$(noterm_reset)" "rc=1"
  assert_file "unreadable own record: the failed reset is marked" "$mark"
  assert_file "unreadable own record: the record is kept, not removed" "$rec"
  assert_contains "unreadable own record: the failed reset is logged" "$(cat "$SB/mux.err")" \
    "cannot reset the scroll record of pane w1:pX"
  assert_eq "unreadable own record, 10 min on: held" "$(pass_at 10600)" \
    "3 composer-busy (scrolled-held)"
  assert_eq "unreadable own record: nothing typed" "$(typed)" ""
fi
chmod 644 "$rec" 2>/dev/null; sandbox_rm
# 2. The record becomes readable again before the next send (the P2 of PR
# #153): the mark makes that send reset it, so its old start never counts.
r4_setup; pass_at 10000 >/dev/null
rec=$(still_file); mark="$STATE/scroll-still-reset/w1_pX.sess-a"
chmod 000 "$rec"
if unreadable "$rec"; then
  assert_no_file "readable again: no mark before the reset" "$mark"
  assert_eq "readable again: the reset while unreadable fails" "$(noterm_reset)" "rc=1"
  chmod 644 "$rec"
  assert_eq "readable again, 10 min after the old sighting: held" "$(pass_at 10600)" \
    "3 composer-busy (scrolled-held)"
  assert_no_file "readable again: the mark is gone once a reset succeeds" "$mark"
  assert_eq "readable again: the clock restarts from that reset" "$(cat "$rec")" "6 boot-a 10600 $KEY"
  assert_eq "readable again: nothing typed" "$(typed)" ""
  assert_eq "readable again, control: 10 min after the restart the send goes" \
    "$(pass_at 11200)" "0  ()"
fi
chmod 644 "$rec" 2>/dev/null; sandbox_rm
# 2b. The same, but the reset that succeeds is one with no terminal known.
r4_setup; pass_at 10000 >/dev/null
rec=$(still_file); mark="$STATE/scroll-still-reset/w1_pX.sess-a"
chmod 000 "$rec"
if unreadable "$rec"; then
  assert_eq "readable again (no terminal): the reset while unreadable fails" "$(noterm_reset)" "rc=1"
  chmod 644 "$rec"
  assert_eq "readable again (no terminal): our next reset succeeds" "$(noterm_reset)" "rc=0"
  assert_no_file "readable again (no terminal): the mark is gone" "$mark"
  assert_no_file "readable again (no terminal): our record is removed" "$rec"
  assert_eq "readable again (no terminal), 10 min on: held" "$(pass_at 10600)" \
    "3 composer-busy (scrolled-held)"
  assert_eq "readable again (no terminal): the clock restarts" "$(cat "$rec")" "6 boot-a 10600 $KEY"
fi
chmod 644 "$rec" 2>/dev/null; sandbox_rm
# 2c. The record passes the -f and -r checks but its open fails (it changed
# between the check and the open). A `[` function says -r of that one path is
# true; every other test is the builtin. Only the failed open can refuse it.
open_fails_reset() { # $1 = the record whose -r test lies; prints "rc=N"
  ( . "$BIN/mux-lib.sh"; MUX=herdr PANE=w1:pX MUX_SESSION=$SID MUX_VIEW_TERM=
    export LIE=$1
    # Defined through eval: shellcheck cannot parse a function named `[`.
    eval '[() {
      if builtin [ "$#" = 4 ] && builtin [ "$1" = ! ] && builtin [ "$2" = -r ] &&
         builtin [ "$3" = "$LIE" ]; then
        : >> "$SB/lied"; return 1
      fi
      builtin [ "$@"
    }'
    _mux_still_reset 2>>"$SB/mux.err"; echo "rc=$?" )
}
r4_setup; pass_at 10000 >/dev/null
rec=$(still_file); mark="$STATE/scroll-still-reset/w1_pX.sess-a"
chmod 000 "$rec"
if [ "$EUID" = 0 ]; then
  _pass "open fails after the checks (skipped: root opens mode-000 files)"
else
  : > "$SB/mux.err"
  assert_no_file "open fails after the checks: no mark before the reset" "$mark"
  assert_eq "open fails after the checks: the reset fails" "$(open_fails_reset "$rec")" "rc=1"
  assert_file "open fails after the checks: the -r test was told true" "$SB/lied"
  assert_file "open fails after the checks: the failed reset is marked" "$mark"
  assert_file "open fails after the checks: the record is kept" "$rec"
  assert_eq "open fails after the checks: the failed open prints nothing" \
    "$(grep -c 'Permission denied' "$SB/mux.err")" 0
  chmod 644 "$rec"
  assert_eq "open fails, readable again, 10 min after the old sighting: held" \
    "$(pass_at 10600)" "3 composer-busy (scrolled-held)"
  assert_no_file "open fails, readable again: the mark is gone once a reset succeeds" "$mark"
  assert_eq "open fails, readable again: the clock restarts from that reset" "$(cat "$rec")" \
    "6 boot-a 10600 $KEY"
  assert_eq "open fails, readable again: nothing typed" "$(typed)" ""
fi
chmod 644 "$rec" 2>/dev/null; sandbox_rm
# 2d. A record whose read gives no key may be ours: it is kept and the reset
# fails (I-1047 r3). (a) The race: the record becomes a folder after the -f
# and -r checks, so the open succeeds and the read fails; a `[` function says
# -f and -r of that path are true. (b) An empty regular record file. Each time,
# once the real record is back, a send 10 min after its old start is held.
nokey_reset() { # $1 = the path whose -f and -r tests lie ("" for none); prints "rc=N"
  ( . "$BIN/mux-lib.sh"; MUX=herdr PANE=w1:pX MUX_SESSION=$SID MUX_VIEW_TERM=
    export NOKEY_LIE=$1
    eval '[() {
      if builtin [ "$#" = 4 ] && builtin [ "$1" = ! ] && builtin [ "$3" = "$NOKEY_LIE" ] &&
         { builtin [ "$2" = -f ] || builtin [ "$2" = -r ]; }; then
        : >> "$SB/lied"; return 1
      fi
      builtin [ "$@"
    }'
    _mux_still_reset 2>>"$SB/mux.err"; echo "rc=$?" )
}
for form in folder empty; do
  r4_setup; pass_at 10000 >/dev/null
  rec=$(still_file); mark="$STATE/scroll-still-reset/w1_pX.sess-a"; body=$(cat "$rec")
  rm -f "$rec"; lie=""
  case "$form" in
    folder) mkdir "$rec"; lie=$rec ;;
    empty)  : > "$rec" ;;
  esac
  : > "$SB/mux.err"
  assert_no_file "no key ($form): no mark before the reset" "$mark"
  assert_eq "no key ($form): the reset fails" "$(nokey_reset "$lie")" "rc=1"
  [ -z "$lie" ] || assert_file "no key ($form): the -f and -r tests were told true" "$SB/lied"
  assert_file "no key ($form): the failed reset is marked" "$mark"
  if [ "$form" = folder ]; then kept=$([ -d "$rec" ] && echo yes)
  else kept=$([ -f "$rec" ] && [ ! -s "$rec" ] && echo yes); fi
  assert_eq "no key ($form): the record is kept" "$kept" yes
  assert_eq "no key ($form): the failed read prints nothing" \
    "$(grep -c 'Is a directory' "$SB/mux.err")" 0
  rm -rf "$rec"; printf '%s\n' "$body" > "$rec"
  assert_eq "no key ($form), real record back, 10 min after its old start: held" \
    "$(pass_at 10600)" "3 composer-busy (scrolled-held)"
  assert_no_file "no key ($form): the mark is gone once a reset succeeds" "$mark"
  assert_eq "no key ($form): the clock restarts from that reset" "$(cat "$rec")" \
    "6 boot-a 10600 $KEY"
  assert_eq "no key ($form): nothing typed" "$(typed)" ""
  sandbox_rm
done
# 3. Control: another seat's readable record is left as it is, with no mark.
r4_setup; pass_at 10000 >/dev/null
rec=$(still_file); mark="$STATE/scroll-still-reset/w1_pX.sess-a"
printf 'term-b\n' > "$SB/herdr/terminal"; still_since 6 300 sess-other
other=$(still_file); other_body=$(cat "$other")
printf 'term-a\n' > "$SB/herdr/terminal"
assert_contains "control: the other record carries the other seat's key" "$other_body" " sess-other_"
assert_eq "control: our reset with no terminal succeeds" "$(noterm_reset)" "rc=0"
assert_eq "control: the other seat's record is untouched" "$(cat "$other")" "$other_body"
assert_no_file "control: our own record is removed" "$rec"
assert_no_file "control: no mark" "$mark"
sandbox_rm
# Input forms at a record's name: each exists but is no readable regular file,
# so it may be ours. The reset fails, marks and keeps it; once gone, the next
# reset succeeds and clears the mark.
for form in dangling loop dir-link; do
  r4_setup; mark="$STATE/scroll-still-reset/w1_pX.sess-a"
  d="$STATE/scroll-still"; mkdir -p "$d" "$SB/a dir"; at="$d/w1_pX.term-c"
  case "$form" in
    dangling) ln -s "$SB/no such record" "$at" ;;
    loop)     ln -s "$at" "$at" ;;
    dir-link) ln -s "$SB/a dir" "$at" ;;
  esac
  assert_no_file "$form at a record's name: no mark before the reset" "$mark"
  assert_eq "$form at a record's name: the reset fails" "$(noterm_reset)" "rc=1"
  assert_file "$form at a record's name: the failed reset is marked" "$mark"
  assert_eq "$form at a record's name: kept" "$([ -L "$at" ] && echo link)" link
  rm -f "$at"
  assert_eq "$form gone: the next reset succeeds" "$(noterm_reset)" "rc=0"
  assert_no_file "$form gone: the mark is cleared" "$mark"
  sandbox_rm
done
# A record folder this user cannot list, with no terminal known: the reset fails.
r4_setup; pass_at 10000 >/dev/null
d=$(dirname "$(still_file)"); chmod 000 "$d"
if [ -r "$d" ]; then
  _pass "unlistable folder (skipped: running as a user who reads mode-000 folders)"
else
  assert_eq "unlistable record folder, no terminal: the reset fails" "$(noterm_reset)" "rc=1"
  assert_file "unlistable record folder: marked" "$STATE/scroll-still-reset/w1_pX.sess-a"
fi
chmod 755 "$d"; sandbox_rm
# A relative STATE whose first segment is a literal `~`, spaces and quotes in
# its folders, and a pane id with a space and a quote.
r4_setup
odd_reset() { # shellcheck disable=SC2088  # the ~ is literal on purpose
  ( cd "$SB" || exit 9; . "$BIN/mux-lib.sh"
    STATE="~/st a\"te 'q" MUX=herdr PANE='w1:p "X' MUX_SESSION=$SID MUX_VIEW_TERM=
    _mux_still_reset 2>>"$SB/mux.err"; echo "rc=$?" )
}
odd="$SB/~/st a\"te 'q"; mkdir -p "$odd/scroll-still"
printf '6 boot-a 10000 %s\n' "$KEY" > "$odd/scroll-still/w1_p__X.term-a"
chmod 000 "$odd/scroll-still/w1_p__X.term-a"
if unreadable "$odd/scroll-still/w1_p__X.term-a"; then
  assert_eq "odd paths, unreadable own record: the reset fails" "$(odd_reset)" "rc=1"
  assert_file "odd paths: marked under the literal ~ folder" "$odd/scroll-still-reset/w1_p__X.sess-a"
  chmod 644 "$odd/scroll-still/w1_p__X.term-a"
  assert_eq "odd paths, readable again: the reset succeeds" "$(odd_reset)" "rc=0"
  assert_no_file "odd paths: our record is removed" "$odd/scroll-still/w1_p__X.term-a"
  assert_no_file "odd paths: the mark is cleared" "$odd/scroll-still-reset/w1_p__X.sess-a"
  assert_eq "odd paths: the ~ stayed a literal folder under the working folder" \
    "$([ -d "$SB/~" ] && echo dir)" dir
fi
chmod 644 "$odd/scroll-still/w1_p__X.term-a" 2>/dev/null; sandbox_rm
unset MUX_CLOCK

echo "== rework r7-4: a reload path holding a zero-width joiner still reaches both lanes =="
# The lane refuses a line holding any Cc, Cf, Zl or Zp character (session-lane
# lane.py, check_text). The fake lane here applies that rule whole.
gb_setup Code/demo-pm; plane "$SB/Code/demo-pm" '"teacher"'
cat > "$SB/fake-lane" <<'STUB'
#!/usr/bin/env bash
if ! python3 -c '
import sys, unicodedata
sys.exit(any(unicodedata.category(c) in ("Cc", "Cf", "Zl", "Zp") for c in " ".join(sys.argv[1:])))' "$@"; then
  printf 'REFUSED %s\n' "$*" >> "$SB/lane.log"; exit 2
fi
printf '%s\n' "$*" >> "$SB/lane.log"
exit 75
STUB
chmod +x "$SB/fake-lane"
zwj_path=$(printf 'Read the handoff at "/h/dev \xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x92\xbb/x.md" and continue.')
for t in 1000 1300 1600; do
  printf '%s\n' "$t" > "$SB/now"; send 1 mux_send_line "$zwj_path" >/dev/null
done
assert_eq "a joiner in the reload path: nothing refused by the lane" "$(grep -c '^REFUSED ' "$SB/lane.log")" 0
assert_eq "a joiner in the reload path: the seat and its owner each get the notice" "$(to_lines)" \
  "$(printf -- '--to w1:pX\n--to persona:teacher')"
assert_contains "the path keeps its visible characters" "$(grep -- '--to persona:' "$SB/lane.log")" \
  "[Read the handoff at \"/h/dev $(printf '\xf0\x9f\x91\xa9\xf0\x9f\x92\xbb')/x.md\" and continue.]"
assert_eq "nothing was typed into the pane" "$(typed)" ""
sandbox_rm
unset MUX_CLOCK MUX_SENDER AUTODEV_PERSONA_ROOT

echo "== rework 11: every pane read named a source the guard must use =="
assert_eq "no pane read asked for any source but recent-unwrapped or visible" \
  "$(cat "$BAD_SOURCES")" ""

finish
