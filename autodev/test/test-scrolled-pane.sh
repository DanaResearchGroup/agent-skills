#!/usr/bin/env bash
# I-1023: a pending reload must not park forever on a scrolled, unfocused pane.
#
# On 12-13 a manager seat compacted, and its reload was then refused at every
# sweep as `composer-busy (scrolled)`: the pane sat 6 rows up, unfocused and
# idle, with nobody at it, and the 10-min notice went only to that seat's own
# lane. These cases run the REAL mux-lib.sh (and the real watcher for the
# reload) against a fake herdr that keeps the viewport and the scrollback
# apart: `pane read --source visible` serves the scrolled viewport (no
# composer in it), every other source serves the live bottom, and `pane get`
# reports the scroll offset and the focus from files the test sets. Each case
# that refuses is paired with the same scrolled pane minus the one thing that
# refuses, which sends: so no case passes on a pane that was never scrolled, or
# on a refusal that came from somewhere else.
# shellcheck disable=SC2034  # MUX/PANE/MUX_SESSION are read by the sourced library
# shellcheck disable=SC2016  # the stubs' $SB expands when they run, not here

. "$(dirname "$0")/lib.sh"

SID=sess-a
FX="$SKILL_DIR/test/fixtures/panes"
ORIG_PATH=$PATH
export AUTODEV_POLL=0.01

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
      printf '{"result":{"pane":{"pane_id":"%s","agent_status":"%s","agent_session":{"value":"sess-a"},"scroll":{"max_offset_from_bottom":400,"offset_from_bottom":%s,"viewport_rows":40}%s}}}\n' \
        "$3" "$(cat "$H/status")" "$(cat "$H/offset")" "$focused" ;;
  "pane read")
      source=recent
      while [ "$#" -gt 0 ]; do
        if [ "$1" = --source ] && [ "$#" -ge 2 ]; then source=$2; shift 2; else shift; fi
      done
      printf '%s\n' "$source" >> "$SB/reads.log"
      case "$source" in
        visible) cat "$H/visible.txt" ;;
        *) [ -f "$H/recent.txt" ] || exit 1; cat "$H/recent.txt" ;;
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
  session_new "$SID" 15 w1:pX
  printf 'w1:tX\n' > "$STATE/$SID.herdr-tab"
  printf 'claude\n' > "$STATE/$SID.runtime"
  live composer-clear-a
  # The viewport 6 rows up shows transcript only: no composer, no status line.
  head -n 5 "$FX/composer-clear-a.txt" > "$SB/herdr/visible.txt"
}

live() { cp "$FX/$1.txt" "$SB/herdr/recent.txt"; }   # the live bottom (scrollback)
typed() { cat "$SB/typed.log"; }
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
  live composer-clear-a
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
  rm -f "$SB/on-sleep"; live composer-clear-a
  out=$(send 1 mux_send_line /handoff)
  assert_eq "control, offset $off: no key in the wait, the send goes" "${out%% *}" 0
  sandbox_rm
done
# A scroll during the wait is a person at the pane too.
setup; at_wait 'echo 2 > "$SB/herdr/offset"'
out=$(send 1 mux_send_line /handoff)
assert_eq "scrolled again during the wait: refused" "$out" "3 composer-busy (changed)"
sandbox_rm
setup; printf '0\n' > "$SB/herdr/offset"; at_wait 'echo 6 > "$SB/herdr/offset"'
out=$(send 1 mux_send_line /handoff)
assert_eq "scrolled up during the wait: refused" "$out" "3 composer-busy (changed)"
sandbox_rm

echo "== the other refusals hold on a scrolled pane =="
# No runtime: the presence test (claude only) would refuse this screen first.
setup; rm -f "$STATE/$SID.runtime"; cp "$FX/permission-bash.txt" "$SB/herdr/recent.txt"
out=$(send 1 mux_send_line /handoff)
assert_eq "an open dialog on a scrolled pane refuses" "$out" "3 dialog ()"
assert_eq "dialog: nothing typed" "$(typed)" ""
sandbox_rm
# With no scrollback read the screen comes from the scrolled viewport: refused.
setup; rm -f "$SB/herdr/recent.txt"; cp "$FX/composer-clear-a.txt" "$SB/herdr/visible.txt"
out=$(send 1 mux_send_line /handoff)
assert_eq "a viewport-only read of a scrolled pane refuses" "${out%% *}" 3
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

echo "== G-b: the 10-min notice also reaches the seat's owner, once per episode =="
# The clock is $SB/now (MUX_CLOCK); session-send is faked by AUTODEV_LANE_CMD,
# which logs each call to lane.log and answers QUEUED (75). The Slack command
# stays lib.sh's tripwire: a page would land in $SB/real-send-attempt.
gb_setup() { # $1 = the seat's workdir, under the new sandbox
  setup; printf '0\n' > "$SB/herdr/offset"; live composer-typed
  printf '#!/usr/bin/env bash\ncat "$SB/now"\n' > "$SB/clock"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$SB/lane.log"\nexit 75\n' > "$SB/fake-lane"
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
to_lines() { grep -o -- '--to [^ ]*' "$SB/lane.log"; }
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
sandbox_rm

finish
