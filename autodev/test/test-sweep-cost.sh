#!/usr/bin/env bash
# I-1415: a dead session costs the sweep nothing, and nobody else pays for that.
#
# The main loop started some twenty programs for every session that ever had a
# pane. It now passes a dead one by with shell built-ins only. These tests count
# the programs of a pass, and check that each session that can still need
# something is served as before, above all one that was parked for days.
#
# These run the REAL mux-lib.sh and sweep against a fake herdr and a fake tmux.
# All ids, panes and owners are synthetic.
#
# SWEEP_REFERENCE=<file>  a sweep script to compare the log of a mixed folder
#                         with. Default: this sweep with its pass-by taken out.

# shellcheck disable=SC2015,SC2016,SC2088,SC1091  # _pass always returns 0; literal stub text and ~; sourced lib
. "$(dirname "$0")/lib.sh"

export TZ=UTC PYTHONDONTWRITEBYTECODE=1
unset AUTODEV_DEAD_SESSION_HOURS AUTODEV_PAGE_BUDGET AUTODEV_NO_FLOCK AUTODEV_COVER_GAP TMUX
ORIG_PATH="$PATH"
REAL_FIND=$(command -v find)
export REAL_FIND

# --- fakes -------------------------------------------------------------------
# $SB/herdr/panes  "pane_id session" rows; panes.named: those of a named server
# $SB/herdr/list   how `pane list` answers: fail, text, empty, no-id, else rows
# $SB/tmux/panes   pane ids; $SB/tmux/fail-first: the first call fails
# $SB/find-fails   find writes its listing and then fails
# $SB/after-find   shell text that find runs after its listing
setup() {
  sandbox_new
  stub_watcher
  arm
  mkdir -p "$SB/herdr" "$SB/tmux" "$SB/fakebin" "$SB/home"
  printf 'w1:p1 other\n' > "$SB/herdr/panes"
  : > "$SB/tmux/panes"
  cat > "$SB/fakebin/herdr" <<'STUB'
#!/usr/bin/env bash
H="$SB/herdr"; rows="$H/panes"
[ -z "${HERDR_SOCKET_PATH:-}" ] || rows="$H/panes.named"
case "${1:-} ${2:-}" in
  "pane get")
      while read -r p s; do
        [ "$p" = "$3" ] || continue
        printf '{"result":{"pane":{"pane_id":"%s","agent_status":"idle","agent_session":{"value":"%s"}}}}\n' "$p" "$s"
        exit 0
      done < "$rows"
      exit 1 ;;
  "pane list")
      mode=""; [ ! -f "$H/list" ] || read -r mode < "$H/list"
      case "$mode" in
        fail) exit 1 ;;
        text) echo '{not json'; exit 0 ;;
        empty) echo '{"result":{"panes":[]}}'; exit 0 ;;
        no-id) echo '{"result":{"panes":[{"cwd":"/x"},{"pane_id":"w1:p1"}]}}'; exit 0 ;;
      esac
      sep=""; printf '{"result":{"panes":['
      while read -r p s; do
        printf '%s{"pane_id":"%s","agent_session":{"value":"%s"}}' "$sep" "$p" "$s"; sep=,
      done < "$rows"
      printf ']}}\n' ;;
  "pane read") echo 'some text' ;;
  *) exit 1 ;;
esac
STUB
  cat > "$SB/fakebin/tmux" <<'STUB'
#!/usr/bin/env bash
if [ -f "$SB/tmux/fail-first" ]; then rm -f "$SB/tmux/fail-first"; exit 1; fi
case "$1" in list-panes) cat "$SB/tmux/panes" ;; capture-pane) echo 'some text' ;; *) exit 1 ;; esac
STUB
  cat > "$SB/fakebin/find" <<'STUB'
#!/usr/bin/env bash
"$REAL_FIND" "$@"; rc=$?
[ ! -f "$SB/find-fails" ] || exit 1
[ ! -f "$SB/after-find" ] || . "$SB/after-find"
exit "$rc"
STUB
  chmod +x "$SB/fakebin"/*
  export PATH="$SB/fakebin:$ORIG_PATH" MUX_HERDR="$SB/fakebin/herdr"
  export AUTODEV_PAGE_CMD=true AUTODEV_PERSONA_ROOT="$SB/persona"
  LOG="$AUTODEV_HOME/logs/auto-handoff.log"
}
home_at() { # $1: move AUTODEV_HOME there
  export AUTODEV_HOME="$1" STATE="$1/state"
  mkdir -p "$STATE" "$AUTODEV_HOME/logs" "$AUTODEV_HOME/handoffs"
  LOG="$AUTODEV_HOME/logs/auto-handoff.log"
  arm
}
sweep() { bash "$BIN/auto-handoff-sweep.sh" </dev/null >"$SB/sweep.out" 2>"$SB/sweep.err"; }
listed() { printf '%s %s\n' "$1" "$2" >> "$SB/herdr/panes"; } # $1 pane, $2 session label
aged() { # $1 sid: every file of this session is 10 days old
  touch -h -d '10 days ago' "$STATE/$1".*
}
# old_session <sid> <pct> <pane>: wrote its last file 10 days ago.
old_session() {
  session_new "$1" "$2" "$3"
  echo 1 > "$STATE/$1.heartbeat"; echo 1 > "$STATE/$1.idle"
  aged "$1"
}
old_tmux_session() { # $1 sid, $2 pct, $3 tmux pane
  old_session "$1" "$2" "$3"
  mv "$STATE/$1.herdr-pane" "$STATE/$1.tmux-pane"
}
# dead_crowd <n>: n sessions that ended 10 days ago over their line after a
# finished cycle, two of three in herdr. Hard links: the files are only read.
dead_crowd() {
  python3 -I - "$STATE" "$1" <<'PY'
import os, sys, time
state, n = sys.argv[1], int(sys.argv[2])
old = time.time() - 10 * 86400
text = {"herdr-pane": "w7:p7\n", "tmux-pane": "%77\n", "ctx": "pct=50 ts=1\n",
        "heartbeat": "1\n", "idle": "1\n", "cooldown": "1\n"}
for kind, body in text.items():
    with open(f"{state}/.crowd.{kind}", "w") as f:
        f.write(body)
    os.utime(f.name, (old, old))
for i in range(n):
    for kind in text:
        if kind != ("herdr-pane" if i % 3 == 0 else "tmux-pane"):
            os.link(f"{state}/.crowd.{kind}", f"{state}/crowd-{i}.{kind}")
PY
}
flush_watchers() { # wait until the detached watchers wrote their line
  local want n=0
  want=$(grep -c 'SWEEP re-arming' "$LOG" 2>/dev/null)
  while [ "$(wc -l < "$SB/launched.log")" -lt "$want" ] && [ "$n" -lt 40 ]; do sleep 0.2; n=$((n + 1)); done
}
launches() { grep -cxF "$1" "$SB/launched.log"; }
flagged() { grep -c "\[$1\] UNREACHABLE" "$LOG" 2>/dev/null; } # the loop reached the pane check

echo "== the count of programs does not follow the dead =="

# Stand-ins at the front of PATH: each writes its name, then runs the program.
counting_path() {
  local t p
  mkdir -p "$SB/count" "$SB/real"
  printf '#!/bin/sh\nprintf "%%s\\n" "${0##*/}" >> "$SB/programs"\nexec "$SB/real/${0##*/}" "$@"\n' > "$SB/count/.stand-in"
  chmod +x "$SB/count/.stand-in"
  for t in awk cat chmod cksum cut date dirname find flock grep head herdr id jq ln mkdir mktemp mv \
           python3 readlink realpath rm sed setsid sha256sum sleep stat tail timeout tmux touch tr wc; do
    p=$(command -v "$t") || continue
    ln -s "$p" "$SB/real/$t"; ln "$SB/count/.stand-in" "$SB/count/$t"
  done
}
programs_with() { # $1 dead sessions; prints the count
  setup
  printf '%%1\n' > "$SB/tmux/panes"
  dead_crowd "$1"
  counting_path
  : > "$SB/programs"
  PATH="$SB/count:$PATH" MUX_HERDR="$SB/count/herdr" sweep
  wc -l < "$SB/programs" | tr -d ' '
  sandbox_rm
}
few=$(programs_with 50); many=$(programs_with 1000)
[ "$few" -gt 10 ] && _pass "the stand-ins count ($few programs for 50 dead sessions)" ||
  _fail "the stand-ins count" "only $few programs for a whole pass"
[ $(( many - few )) -lt 20 ] && _pass "1,000 dead sessions start fewer than 20 more programs than 50" ||
  _fail "1,000 dead sessions start fewer than 20 more programs than 50" "50: $few, 1000: $many"

echo "== each session that needs something is served, with 1,000 dead ones around it =="

setup
dead_crowd 1000
printf '%%1\n%%5\n' > "$SB/tmux/panes"
MARKERS="handoff-request compact-request reload-pending reload-attempt reload-owed"
for k in $MARKERS; do
  old_session "mark-$k" 20 w7:p7
  handoff_pointer "mark-$k"
  : > "$STATE/mark-$k.$k"
done
old_session parked 60 w2:p1;            listed w2:p1 parked
old_session renumbered 60 w7:p7;        listed w2:p2 renumbered
session_new young 60 w2:p3;             listed w2:p3 young
old_session young-beat 60 w7:p7;        touch "$STATE/young-beat.heartbeat"
old_session young-idle 60 w7:p7;        touch "$STATE/young-idle.idle"
old_session future-ctx 60 w7:p7;        touch -d '2 days' "$STATE/future-ctx.ctx"
old_session waits 20 w7:p7;             printf 'until=1 reset=1 human=x ts=1\n' > "$STATE/waits.limit-wait"
# A seat whose gate spared it the menu after its flag was raised: the loop
# records the lost pane for the owner's alert.
old_session flagged 60 w7:p7
mkdir -p "$SB/persona/tester"; printf '%s\n' "$SB/persona/tester" > "$STATE/flagged.workdir"
printf 'registered pane w7:p7 is not live; no unique session match\n' > "$STATE/flagged.unreachable"
touch -d '1 minute ago' "$STATE/flagged.unreachable"; : > "$STATE/flagged.spared"
old_session covers 60 w7:p7;            printf '1 1 menu\n' > "$STATE/covers.covered"
old_session clocked 20 w7:p7;           printf '1 1\n' > "$STATE/clocked.busy-since"
old_session aborts 60 w7:p7;            echo 5 > "$STATE/aborts.abort-count"
old_session both-herdr 60 w2:p4;        listed w2:p4 both-herdr; printf '%%77\n' > "$STATE/both-herdr.tmux-pane"
old_session both-tmux 60 w7:p7;         printf '%%5\n' > "$STATE/both-tmux.tmux-pane"
old_tmux_session tmux-parked 60 %1
old_session recycled 60 w2:p5;          session_new new-owner 12 w2:p5; listed w2:p5 new-owner
old_session seat 60 w3:p1;              printf '%s\n' "$SB/named.sock" > "$STATE/seat.herdr-socket"
printf 'w3:p1 seat\n' > "$SB/herdr/panes.named"
sweep; flush_watchers

for k in $MARKERS; do
  assert_file "an old session with only a $k is served (its page is recorded)" "$STATE/mark-$k.dead-session.paged"
done
assert_eq "a session parked for 10 days over its line is served" "$(launches parked)" 1
assert_eq "a parked session whose pane was renumbered is served" "$(launches renumbered)" 1
assert_eq "a young session is served" "$(launches young)" 1
assert_eq "an old session with a young heartbeat is not passed by" "$(flagged young-beat)" 1
assert_eq "an old session with a young idle is not passed by" "$(flagged young-idle)" 1
assert_eq "a ctx dated in the future is not old" "$(flagged future-ctx)" 1
assert_no_file "a limit wait that is over is removed" "$STATE/waits.limit-wait"
assert_file "an unreachable seat's refusal is recorded for its alert" "$STATE/flagged.covered"
assert_eq "a covered session is not passed by" "$(flagged covers)" 1
assert_no_file "a left-over busy clock is removed" "$STATE/clocked.busy-since"
assert_contains "a session at the abort limit is marked stuck" "$(cat "$LOG")" "[aborts] STUCK after 5"
assert_eq "a session that both multiplexers name is served once" "$(launches both-herdr)" 1
assert_eq "a live tmux pane keeps a session whose herdr pane is gone" "$(flagged both-tmux)" 1
assert_eq "a session parked in tmux for 10 days is served" "$(launches tmux-parked)" 1
assert_eq "a session whose pane number has a new owner is not driven" "$(launches recycled)" 0
assert_contains "and its lost pane is still noticed" "$(cat "$LOG")" "[recycled] UNREACHABLE pane w2:p5 ownership refused (owner: new-owner)"
assert_eq "a seat on a named herdr server is served" "$(launches seat)" 1
assert_eq "no dead session is driven" "$(grep -c '^crowd-' "$SB/launched.log")" 0
assert_eq "no dead session gets a log line" "$(grep -c '\[crowd-' "$LOG")" 0
assert_eq "no dead session loses a file" "$(printf '%s\n' "$STATE"/crowd-* | wc -l | tr -d ' ')" 5000
assert_eq "the pass writes nothing on stderr" "$(cat "$SB/sweep.err")" ""
sandbox_rm

echo "== without a good pane listing nobody is passed by for its age =="

for mode in fail text empty no-id; do
  setup
  old_session parked 60 w2:p1; listed w2:p1 parked
  echo "$mode" > "$SB/herdr/list"
  sweep; flush_watchers
  assert_eq "pane list answers '$mode': the parked session is served" "$(launches parked)" 1
  sandbox_rm
done

# No herdr on this machine: PATH holds links to the other programs only.
setup
stub_mux
old_session parked 60 w2:p1
mkdir -p "$SB/plain"
for t in awk bash cat chmod cut date dirname env find flock grep head id jq ln mkdir mktemp mv readlink realpath rm sed setsid stat tail timeout touch tr; do
  p=$(command -v "$t") && ln -s "$p" "$SB/plain/$t"
done
( unset MUX_HERDR; export HOME="$SB/home" PATH="$SB/plain" MUX_LIVE_PANES="w2:p1"; sweep )
flush_watchers
assert_eq "no pane tool: the parked session is served" "$(launches parked)" 1
sandbox_rm

# Only the first tmux call fails. A sweep with no listing of its own meets that
# failure at the pane check of the first session, so the second one is asserted.
setup
old_tmux_session a-first 60 %6
old_tmux_session parked 60 %5; printf '%%5\n%%6\n' > "$SB/tmux/panes"
: > "$SB/tmux/fail-first"
sweep; flush_watchers
assert_eq "the tmux listing fails: the session parked in tmux is served" "$(launches parked)" 1
sandbox_rm

# The published listing came from a named server; the session's pane is on the
# default one.
setup
old_session parked 60 w2:p1; listed w2:p1 parked
printf 'w1:p1 seat\n' > "$SB/herdr/panes.named"
HERDR_SOCKET_PATH="$SB/named.sock" sweep; flush_watchers
assert_eq "a listing of another herdr server proves nothing" "$(launches parked)" 1
sandbox_rm

echo "== the pass-by itself =="

# ended <name>: an old session over its line with no cooldown, its pane gone. The
# loop flags such a session, so the flag's log line tells whether it was passed by.
ended() { old_session "$1" 60 w7:p7; }

setup
ended gone
sweep
assert_eq "an old session whose pane is gone is passed by" "$(flagged gone)" 0
sandbox_rm

setup
ended gone; : > "$SB/find-fails"
sweep
assert_eq "a state listing that failed passes nobody by" "$(flagged gone)" 1
sandbox_rm

# Files written between the state listing and the loop.
setup
ended late-marker; ended late-ctx
printf '%s\n' ': > "$STATE/late-marker.handoff-request"; touch "$STATE/late-ctx.ctx"' > "$SB/after-find"
sweep
assert_file "a marker made after the listing is served in the same pass" "$STATE/late-marker.dead-session.paged"
assert_eq "a ctx renewed after the listing waits for the next pass" "$(flagged late-ctx)" 0
rm -f "$SB/after-find"; sweep
assert_eq "and the next pass serves it" "$(flagged late-ctx)" 1
sandbox_rm

setup
ended few-aborts; echo 4 > "$STATE/few-aborts.abort-count"
ended known-stuck; echo 5 > "$STATE/known-stuck.abort-count"; : > "$STATE/known-stuck.stuck"
ended text-aborts; echo 'x[$(touch '"$SB"'/ran)]' > "$STATE/text-aborts.abort-count"
sweep
assert_eq "too few aborts, or a stuck mark already there, do not keep a dead session" \
  "$(flagged few-aborts) $(flagged known-stuck) $(flagged text-aborts)" "0 0 0"
assert_no_file "text in an abort count is never run" "$SB/ran"
sandbox_rm

echo "== path forms =="

setup
ended link-file; mv "$STATE/link-file.ctx" "$SB/ctx"; ln -s "$SB/ctx" "$STATE/link-file.ctx"
ended link-dangling; ln -sf "$SB/nowhere" "$STATE/link-dangling.heartbeat"
ended link-loop; ln -sf link-loop.idle "$STATE/link-loop.idle"
ended link-dir; rm "$STATE/link-dir.idle"; ln -s "$SB/herdr" "$STATE/link-dir.idle"
# The links themselves are old; what the first one points at is new.
for s in link-file link-dangling link-loop link-dir; do aged "$s"; done
touch "$SB/ctx"
ended link-wait; ln -s "$SB/nowhere" "$STATE/link-wait.limit-wait"
ended dir-pane; rm "$STATE/dir-pane.herdr-pane"; mkdir "$STATE/dir-pane.herdr-pane"
sweep
assert_eq "a link to a file is not judged by the link's age" "$(flagged link-file)" 1
assert_eq "a dangling link keeps its session" "$(flagged link-dangling)" 1
assert_eq "a link loop keeps its session" "$(flagged link-loop)" 1
assert_eq "a link to a folder keeps its session" "$(flagged link-dir)" 1
[ ! -L "$STATE/link-wait.limit-wait" ] && _pass "a dangling limit wait is removed" ||
  _fail "a dangling limit wait is removed" "still there"
assert_eq "a folder in the place of a pane file stops nothing" "$(grep -c SWEEP-SUMMARY "$LOG")" 1
sandbox_rm

# one_of_each <label>: in the folder set by home_at, the dead one is passed by
# and the parked one is served.
one_of_each() {
  ended gone
  old_session parked 60 w2:p1; listed w2:p1 parked
  sweep; flush_watchers
  assert_eq "$1: the dead one is passed by, the parked one is served" \
    "$(flagged gone) $(launches parked)" "0 1"
}
setup; cd "$SB" || exit 1; home_at '~/agents'; one_of_each "a home that starts with an unexpanded ~"; cd / || exit 1; sandbox_rm
setup; cd "$SB" || exit 1; home_at 'rel/agents'; one_of_each "a relative home"; cd / || exit 1; sandbox_rm
setup; home_at "$SB/it's a \"home\""; one_of_each "a home with spaces and quotes"
printf 'w2:p1\n' > "$STATE/bad 'name'\".herdr-pane"; printf 'pct=60 ts=1\n' > "$STATE/bad 'name'\".ctx"
: > "$SB/launched.log"; sweep
assert_not_contains "a session name with spaces and quotes is left alone" "$(cat "$LOG")" "bad 'name'"
sandbox_rm

setup
sweep; rc=$?
assert_eq "an empty state folder: the pass ends well" "$rc $(cat "$SB/sweep.err")" "0 "
assert_contains "an empty state folder: the summary is written" "$(cat "$LOG")" "SWEEP-SUMMARY flags_set=0"
sandbox_rm

if [ "$(id -u)" = 0 ]; then
  _skip "a state folder that cannot be listed" "root reads every folder"
else
  setup
  old_session parked 60 w2:p1; listed w2:p1 parked
  chmod 300 "$STATE"
  sweep; rc=$?
  chmod 700 "$STATE"
  assert_eq "a state folder that cannot be listed: the pass ends well and drives nobody" "$rc $(launches parked)" "0 0"
  sandbox_rm
fi

echo "== a mixed folder of 30 sessions: same log, same watchers, same files =="

setup
for i in 1 2 3 4 5 6 7 8; do old_session "low-$i" 20 w7:p7; done
for i in 1 2 3; do old_session "done-$i" 50 w7:p7; echo 1 > "$STATE/done-$i.cooldown"; aged "done-$i"; done
old_tmux_session tmux-low 20 %77
old_tmux_session tmux-parked 60 %5; printf '%%5\n' > "$SB/tmux/panes"
for k in $MARKERS; do old_session "mark-$k" 20 w7:p7; handoff_pointer "mark-$k"; : > "$STATE/mark-$k.$k"; done
old_session stale-request 20 w7:p7; : > "$STATE/stale-request.compact-request"
old_session parked-a 60 w2:p1; listed w2:p1 parked-a
old_session parked-b 60 w2:p2; listed w2:p2 parked-b
session_new young-a 60 w2:p3; listed w2:p3 young-a
session_new young-b 12 w2:p4; listed w2:p4 young-b
session_new young-gone 60 w7:p7
old_session waits 20 w7:p7; printf 'until=1 reset=1 human=x ts=1\n' > "$STATE/waits.limit-wait"
old_session flagged 60 w7:p7; printf 'registered pane w7:p7 is not live\n' > "$STATE/flagged.unreachable"
old_session flag-old 60 w7:p7; printf 'registered pane w7:p7 is not live\n' > "$STATE/flag-old.unreachable"; aged flag-old
old_session aborts 60 w7:p7; echo 6 > "$STATE/aborts.abort-count"
old_session both 60 w2:p5; listed w2:p5 both; printf '%%5\n' > "$STATE/both.tmux-pane"
old_session recycled 60 w2:p4
assert_eq "the folder holds 30 sessions" \
  "$(for f in "$STATE"/*-pane; do f=${f##*/}; echo "${f%.*}"; done | sort -u | wc -l | tr -d ' ')" 30

if [ -n "${SWEEP_REFERENCE:-}" ]; then
  cp "$SWEEP_REFERENCE" "$BIN/reference-sweep.sh"
else
  sed '/^  passed_by "\$sid" && continue$/d' "$BIN/auto-handoff-sweep.sh" > "$BIN/reference-sweep.sh"
  assert_eq "the reference is this sweep without its pass-by line" \
    "$(diff "$BIN/auto-handoff-sweep.sh" "$BIN/reference-sweep.sh" | grep -c '^[<>]')" 1
fi
# run_copy <name> <script>: one pass over a copy of the folder; prints the log
# without its times, the launched watchers and the files left.
run_copy() {
  cp -a "$AUTODEV_HOME" "$SB/$1"
  (
    home_at "$SB/$1"
    : > "$SB/launched.log"
    bash "$BIN/$2" </dev/null >/dev/null 2>&1
    flush_watchers
    sed "s/^[^[]*//; s|$SB/$1|HOME|g" "$LOG"
    sort "$SB/launched.log"
    cd "$SB/$1" && "$REAL_FIND" . | sort
  )
}
want=$(run_copy reference reference-sweep.sh)
got=$(run_copy this auto-handoff-sweep.sh)
assert_contains "the reference pass did its work" "$want" "[parked-a] SWEEP re-arming watcher"
assert_eq "log, watchers and files are the same" "$got" "$want"
sandbox_rm

finish
