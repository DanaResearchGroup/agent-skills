#!/usr/bin/env bash
# usage-table.py: from the weekly usage readings to one table for each config folder and week.
#
# Every row drives the program itself, with a made-up AUTODEV_HOME and a made-up clock
# (AUTODEV_USAGE_NOW). The faults that need a moment inside the program (a kill between two
# files, a full disk at the move, a second tick just before the lock) come from audit.py below:
# it runs the unchanged program under Python's audit hook, which also lists the opened names.

. "$(dirname "$0")/lib.sh"

NOW=1900000000
HOUR=3600
DAY=86400
WEEK7=$((7 * DAY))
R=$((NOW + 4 * DAY))         # the reset time of most cases

sandbox_new
export TZ=UTC PYTHONDONTWRITEBYTECODE=1
T="$BIN/usage-table.py"

cat > "$SB/audit.py" <<'AUDIT'
"""Run usage-table.py unchanged under an audit hook: audit.py <program> <arguments>.

OPEN_LOG   append each name opened in the state folder to this file
AT_RENAME  "<target>:kill" or "<target>:full", just before the move onto <target>
AT_LOCK    a shell command that runs once, just before the lock is asked for
"""
import errno
import os
import runpy
import signal
import subprocess
import sys

state = os.path.join(os.environ["AUTODEV_HOME"], "state")
log = os.environ.get("OPEN_LOG")
log_fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600) if log else None
target, _, act = os.environ.get("AT_RENAME", "").partition(":")
at_lock = os.environ.get("AT_LOCK")
busy = False


def hook(event, args):
    global at_lock, busy
    if busy:
        return
    if event == "open" and log_fd is not None and isinstance(args[0], str):
        folder, name = os.path.split(args[0])
        if folder in ("", state) and args[0] != state:
            os.write(log_fd, (name + "\n").encode())
    elif event == "os.rename" and target and os.path.basename(args[1]) == target:
        if act == "kill":
            os.kill(os.getpid(), signal.SIGKILL)
        raise OSError(errno.ENOSPC, os.strerror(errno.ENOSPC), args[1])
    elif event == "fcntl.flock" and at_lock:
        command, at_lock, busy = at_lock, None, True
        subprocess.run(["bash", "-c", command], check=True)
        busy = False


sys.argv = sys.argv[1:]
sys.addaudithook(hook)
runpy.run_path(sys.argv[0], run_name="__main__")
AUDIT

# A new empty state folder for each case: no case sees the files of another.
CASE=0
fresh() {
  CASE=$((CASE + 1))
  export AUTODEV_HOME="$SB/home$CASE"
  STATE="$AUTODEV_HOME/state"; export STATE
  mkdir -p "$STATE"
  HIST="$STATE/usage-history.tsv" TABLE="$STATE/usage-table.json"
}
put() { printf 'pct=%s ts=%s\n' "$3" "$4" > "$STATE/usage-week.$1.$2"; }   # folder, reset, figure, time
line() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "${5:-$1}" >> "$HIST"; }  # tick, folder, reset, figure[, time]
# Run at a clock: out, err and rc of the last run are in $SB. A program that hangs ends as 124.
at() { # $1 = clock, then the program's arguments
  local clock=$1; shift
  AUTODEV_USAGE_NOW=$clock timeout 20 python3 "$T" "$@" > "$SB/out" 2> "$SB/err"
  RC=$?
}
tick() { at "$1" tick; }
good_tick() { # $1 = clock, $2 = name of the row
  tick "$1"
  if [ "$RC" = 0 ] && [ ! -s "$SB/err" ]; then _pass "$2: exit 0, nothing on stderr"
  else _fail "$2: exit 0, nothing on stderr" "exit $RC [$(cat "$SB/err")]"; fi
}
# One field of one row, as JSON; "no row" when there is none, "many" for more than one.
field() { # $1 = folder, $2 = reset, $3 = field
  jq -c --arg f "$1" --argjson r "$2" --arg k "$3" \
    '[.rows[] | select(.folder == $f and .reset == $r)] | if length == 0 then "no row" elif length > 1 then "many" else .[0][$k] end' "$TABLE" 2>&1
}
is() { assert_eq "$1" "$(field "$2" "$3" "$4")" "$5"; }   # name, folder, reset, field, wanted
rows() { jq -r '[.rows[] | "\(.folder).\(.reset)"] | join(" ")' "$TABLE" 2>&1; }
lines() { grep -c . "$HIST" 2>/dev/null; }
# Names and sums of all in the state folder, to show that nothing changed.
whole() { ( cd "$STATE" && ls -lA --time-style=full-iso && for f in * .[!.]*; do if [ -f "$f" ]; then cksum "$f"; fi; done ) 2>&1; }
one_line() { # $1 = name, $2 = wanted exit code; stderr holds one line and no traceback
  assert_eq "$1: exit $2" "$RC" "$2"
  assert_eq "$1: one line on stderr" "$(grep -c . "$SB/err")" 1
  assert_contains "$1: the line names the program" "$(cat "$SB/err")" "usage-table: "
}

echo "== one row =="
fresh
put seat-1 "$R" 30 $((NOW - 60))
good_tick "$NOW" "one reading"
assert_eq "the fields of a row, and no more" \
  "$(jq -r '.rows[0] | keys_unsorted | join(" ")' "$TABLE")" \
  "folder reset in_use used read_at week_passed pace last_day last_day_hours full_at_85 sign"
assert_eq "one reading: one row" "$(rows)" "seat-1.$R"
is "one reading: in use" seat-1 "$R" in_use true
is "one reading: its figure" seat-1 "$R" used 30
is "one reading: its time" seat-1 "$R" read_at $((NOW - 60))
is "one reading: 3 of 7 days have passed" seat-1 "$R" week_passed 42.9
is "one reading: the pace" seat-1 "$R" pace 0.7
is "one reading: no rate yet" seat-1 "$R" last_day null
is "one reading: no hours yet" seat-1 "$R" last_day_hours null
is "one reading: no time for 85 yet" seat-1 "$R" full_at_85 null
is "one reading: the sign" seat-1 "$R" sign '"normal"'
assert_eq "the table knows its own time" "$(jq .made_at "$TABLE")" "$NOW"
assert_eq "the history holds the one line" "$(cat "$HIST")" "$(printf '%s\tseat-1\t%s\t30\t%s' "$NOW" "$R" $((NOW - 60)))"
assert_eq "no other file stays but the lock" "$(cd "$STATE" && echo *)" \
  "usage-history.tsv usage-table.json usage-table.lock usage-week.seat-1.$R"

fresh
put seat-1 "$R" 30 "$NOW"
: > "$TABLE"; chmod 644 "$TABLE"
( umask 000; tick "$NOW" )
assert_eq "the table has mode 600, whatever it had and whatever the umask" "$(stat -c %a "$TABLE")" 600

fresh
good_tick "$NOW" "no reading at all"
assert_eq "no reading at all: an empty table" "$(jq -c .rows "$TABLE")" "[]"

echo "== which files it takes =="
fresh
long=$(printf 'a%.0s' {1..40})
put "$long" "$R" 10 "$NOW"
put seat_B-2 "$R" 20 "$NOW"
for n in "usage-week.$R" "usage-week.${long}a.$R" "usage-week..$R" "usage-week.a.b.$R" "usage-week.a b.$R" \
  "usage-week.é.$R" "usage-week.seat-1.$R.tmp.77" "usage-week.seat-1.0$R" "usage-week.seat-1.$R " \
  "usage-week.seat-1.${R}x" "usage-week.seat-1." "xusage-week.seat-1.$R" "usage-week.seat-1.$R"$'\n'; do
  printf 'pct=99 ts=%s\n' "$NOW" > "$STATE/$n"
done
# A file of another tool that nobody may read, and one under an old name.
printf 'private\n' > "$STATE/other-tool.json"; chmod 000 "$STATE/other-tool.json"
before=$(cd "$STATE" && ls -A | grep -c .)
good_tick $((NOW - 60)) "other names, a first tick"   # so that the next one has old files to open
put seat_B-2 "$R" 21 "$NOW"                           # and a line to add
OPEN_LOG="$SB/opened" AUTODEV_USAGE_NOW=$NOW timeout 20 python3 "$SB/audit.py" "$T" tick > "$SB/out" 2> "$SB/err"
assert_eq "other names: exit 0" "$?" 0
assert_eq "other names: only names of the form make a row" "$(rows)" "$long.$R seat_B-2.$R"
assert_eq "other names: the opened names are these and no other" "$(sort -u "$SB/opened" | tr '\n' ' ')" \
  "usage-history.tsv usage-history.tsv.tmp usage-table.json usage-table.json.tmp usage-table.lock usage-week.$long.$R usage-week.seat_B-2.$R "
assert_eq "other names: none is counted as passed over" "$(jq .readings_passed_over "$TABLE")" 0
assert_eq "other names: all still there, and three files more" "$(cd "$STATE" && ls -A | grep -c .)" $((before + 3))
chmod 600 "$STATE/other-tool.json"

# A right name, but not a file that can be a reading.
while IFS='|' read -r name make; do
  fresh
  put seat-1 "$R" 40 "$NOW"
  F="$STATE/usage-week.seat-2.$R"
  eval "$make"
  good_tick "$NOW" "fault, $name"
  assert_eq "fault, $name: only the good reading has a row" "$(rows)" "seat-1.$R"
  assert_eq "fault, $name: counted" "$(jq .readings_passed_over "$TABLE")" 1
  if [ -e "$F" ] || [ -L "$F" ]; then _pass "fault, $name: left where it is"; else _fail "fault, $name: left where it is" "gone"; fi
done <<'CASES'
a link to a good reading|printf 'pct=50 ts=%s\n' "$NOW" > "$SB/good"; ln -s "$SB/good" "$F"
a link to nothing|ln -s "$SB/nothing" "$F"
a folder|mkdir "$F"
a pipe|mkfifo "$F"
a file of 1 MB|{ printf 'pct=50 ts=%s\n' "$NOW"; head -c 1048576 /dev/zero; } > "$F"
a file of 201 bytes|printf 'pct=50 ts=%s\n%0178d' "$NOW" 0 > "$F"
rubbish|printf 'rubbish\n' > "$F"
an empty file|: > "$F"
bytes that are no text|printf '\377\000pct=50 ts=5\n' > "$F"
a figure over 100|printf 'pct=100.5 ts=%s\n' "$NOW" > "$F"
a figure below 0|printf 'pct=-1 ts=%s\n' "$NOW" > "$F"
a figure nan|printf 'pct=nan ts=%s\n' "$NOW" > "$F"
a time that is no number|printf 'pct=50 ts=soon\n' > "$F"
two lines|printf 'pct=50 ts=%s\npct=60 ts=5\n' "$NOW" > "$F"
CASES
fresh
put seat-1 "$R" 85.50000000000001 "0$NOW"
good_tick "$NOW" "many digits and a zero before the time"
is "many digits: kept" seat-1 "$R" used 85.50000000000001
is "a zero before the time: read as a decimal number" seat-1 "$R" read_at "$NOW"
fresh
put seat-1 "$R" 0.00005 "$NOW"; good_tick "$NOW" "a tiny figure"; good_tick "$NOW" "a tiny figure, again"
is "a tiny figure is 0, as in the status line" seat-1 "$R" used 0
assert_eq "a tiny figure: its history line can be read" "$(jq .history_lines_passed_over "$TABLE") $(lines)" "0 1"

# The status line itself writes the reading, in the form that the table takes.
fresh
printf '{"session_id":"77777777-7777-4777-8777-777777777777","rate_limits":{"seven_day":{"used_percentage":61.5,"resets_at":%s}}}' "$R" |
  CLAUDE_CONFIG_DIR="$SB/.seat-1/" AUTODEV_USAGE_NOW=$NOW bash "$BIN/cc-statusline.sh" > /dev/null 2>&1
good_tick "$NOW" "a reading by the status line"
is "a reading by the status line: its figure" seat-1 "$R" used 61.5
is "a reading by the status line: in use" seat-1 "$R" in_use true

echo "== open weeks, and the removal of old files =="
fresh
put seat-1 "$R" 10 "$NOW"
put seat-2 $((NOW + 1)) 20 "$NOW"
put seat-3 "$NOW" 30 $((NOW - 5))
put seat-4 $((NOW - HOUR)) 40 $((NOW - 2 * HOUR))
put seat-5 $((NOW - DAY)) 50 $((NOW - 2 * DAY))
put seat-6 $((NOW - DAY - 1)) 60 $((NOW - 2 * DAY))
printf 'pct=70 ts=5\n' > "$STATE/usage-week.$((NOW - 9 * DAY))"
printf 'pct=70 ts=5\n' > "$STATE/usage-week.seat-7.$((NOW - 9 * DAY)).tmp.5"
mkdir "$STATE/usage-week.seat-8.$((NOW - 9 * DAY))"
ln -s "$SB/nothing" "$STATE/usage-week.seat-9.$((NOW - 9 * DAY))"
head -c 201 /dev/zero > "$STATE/usage-week.seat-9b.$((NOW - 9 * DAY))"
good_tick "$NOW" "old files"
assert_file "removal: a file of more than 200 bytes is none of ours and stays" "$STATE/usage-week.seat-9b.$((NOW - 9 * DAY))"
assert_eq "a week is open until its reset time" "$(rows)" "seat-1.$R seat-2.$((NOW + 1))"
assert_eq "no history line for a week that is over" "$(cut -f2 "$HIST" | tr '\n' ' ')" "seat-1 seat-2 "
assert_file "removal: reset an hour ago, the file stays" "$STATE/usage-week.seat-4.$((NOW - HOUR))"
assert_file "removal: reset one day ago, the file stays" "$STATE/usage-week.seat-5.$((NOW - DAY))"
assert_no_file "removal: reset a day and a second ago, the file goes" "$STATE/usage-week.seat-6.$((NOW - DAY - 1))"
assert_file "removal: a name without a folder stays" "$STATE/usage-week.$((NOW - 9 * DAY))"
assert_file "removal: a temporary name stays" "$STATE/usage-week.seat-7.$((NOW - 9 * DAY)).tmp.5"
assert_eq "removal: what stays is not counted for ever" "$(jq .readings_passed_over "$TABLE")" 0
assert_eq "removal: a folder stays" "$(stat -c %F "$STATE/usage-week.seat-8.$((NOW - 9 * DAY))")" directory
assert_eq "removal: a link stays" "$(stat -c %F "$STATE/usage-week.seat-9.$((NOW - 9 * DAY))")" "symbolic link"

echo "== reset times that are one week =="
join() { # $1 = name, $2 = seconds between the two, $3 = wanted rows
  fresh
  put seat-1 "$R" 60 $((NOW - 100)); put seat-1 $((R + $2)) 50 $((NOW - 10))
  good_tick "$NOW" "join, $1"
  assert_eq "join, $1" "$(rows)" "$3"
}
join "1 second apart" 1 "seat-1.$((R + 1))"
is "join: the highest figure, not the newest" seat-1 $((R + 1)) used 60
is "join: the time at which the highest figure was read" seat-1 $((R + 1)) read_at $((NOW - 100))
join "59 minutes apart" $((59 * 60)) "seat-1.$((R + 59 * 60))"
join "an hour apart" "$HOUR" "seat-1.$R seat-1.$((R + HOUR))"
join "61 minutes apart" $((61 * 60)) "seat-1.$R seat-1.$((R + 61 * 60))"
fresh
put seat-1 "$R" 60 $((NOW - 100)); put seat-1 $((R + 1)) 60 $((NOW - 10)); put seat-2 $((R + 2)) 5 "$NOW"
good_tick "$NOW" "join, the same figure twice"
is "join: the newest time of the highest figure" seat-1 $((R + 1)) read_at $((NOW - 10))
assert_eq "join: never over two folders" "$(rows)" "seat-1.$((R + 1)) seat-2.$((R + 2))"
# The reset time moves by a second between two ticks: the week keeps its history and its sign.
fresh
H2=$((NOW + WEEK7 / 2))      # half of this week has passed at NOW
put seat-1 "$H2" 43 "$NOW"; good_tick "$NOW" "a reset time that moves, before"
is "a reset time that moves: fast before" seat-1 "$H2" sign '"fast"'
t=$((NOW + 5 * HOUR))
put seat-1 $((H2 + 1)) 43.5 "$t"; good_tick "$t" "a reset time that moves, after"
is "a reset time that moves: the points" seat-1 $((H2 + 1)) last_day 0.5
is "a reset time that moves: the hours" seat-1 $((H2 + 1)) last_day_hours 5
is "a reset time that moves: pace 0.845, and still fast" seat-1 $((H2 + 1)) sign '"fast"'
fresh
put seat-1 "$H2" 43 "$NOW"; good_tick "$NOW" "a reset time that moves by 59 minutes, before"
t=$((NOW + 5 * HOUR)) far=$((H2 + 59 * 60))
rm "$STATE/usage-week.seat-1.$H2"     # so that only the history and the old table know the first one
put seat-1 "$far" 43.5 "$t"; good_tick "$t" "a reset time that moves by 59 minutes, after"
is "a reset time that moves by 59 minutes: the hours" seat-1 "$far" last_day_hours 5
is "a reset time that moves by 59 minutes: still fast" seat-1 "$far" sign '"fast"'
put seat-1 $((far + 1)) 43.5 "$t"; good_tick "$t" "only the reset time moved"
assert_eq "only the reset time moved: a line for it" "$(cut -f3 "$HIST" | tr '\n' ' ')" "$H2 $far $((far + 1)) "

echo "== a change of account =="
fresh
A=$R B=$((NOW + 6 * DAY))
put seat-1 "$A" 50 "$NOW"; good_tick "$NOW" "account A"
t=$((NOW + HOUR))
put seat-1 "$B" 5 "$t"; good_tick "$t" "change to account B"
assert_eq "change: one folder, two weeks" "$(rows)" "seat-1.$A seat-1.$B"
is "change: A is not in use" seat-1 "$A" in_use false
is "change: B is in use, with the lower figure" seat-1 "$B" in_use true
is "change: A keeps its figure" seat-1 "$A" used 50
is "change: A keeps its time" seat-1 "$A" read_at "$NOW"
t=$((NOW + 5 * HOUR))
put seat-1 "$B" 9 "$t"; good_tick "$t" "account B goes on"
is "change: B has its own rate" seat-1 "$B" last_day 4
is "change: B has a time for 85" seat-1 "$B" full_at_85 $((t + 76 * HOUR))
is "change: A rests, and has no time for 85" seat-1 "$A" full_at_85 null
is "change: A did not fill" seat-1 "$A" last_day 0
t=$((NOW + 6 * HOUR))
put seat-1 "$A" 50 "$t"; good_tick "$t" "the way back to account A"
is "way back: A is in use" seat-1 "$A" in_use true
is "way back: B is not" seat-1 "$B" in_use false
is "way back: B keeps its figure" seat-1 "$B" used 9
fresh
put seat-1 "$R" 50 $((NOW - 2 * HOUR)); put seat-2 "$R" 50 $((NOW - 2 * HOUR - 1)); put seat-3 "$R" 50 $((NOW - 3 * HOUR))
good_tick "$NOW" "no reading for a while"
is "a reading of 2 hours ago is in use" seat-1 "$R" in_use true
is "a second more is not" seat-2 "$R" in_use false
is "no reading for 3 hours: not in use" seat-3 "$R" in_use false
is "no reading for 3 hours: the figure stays" seat-3 "$R" used 50
# The newest reading belongs to a week that is over: the account that rests is not the one in use.
fresh
put seat-1 $((NOW - 60)) 80 $((NOW - 120)); put seat-1 "$R" 30 $((NOW - HOUR))
good_tick "$NOW" "the week in use is just over"
is "the week in use is just over: the other account is not in use" seat-1 "$R" in_use false

echo "== a new week of the same account =="
fresh
E=$((NOW + HOUR))
put seat-1 "$E" 90 "$NOW"; line $((NOW - 5 * HOUR)) seat-1 "$E" 80
good_tick "$NOW" "the last hour of a week"
t=$((NOW + 2 * HOUR))
put seat-1 $((E + WEEK7)) 2 "$t"; good_tick "$t" "a new week"
assert_eq "new week: only the new one is open" "$(rows)" "seat-1.$((E + WEEK7))"
is "new week: no points of the old one" seat-1 $((E + WEEK7)) last_day null
# Two accounts of one folder at paces between 0.80 and 0.85: only the one that was fast stays so.
fresh
E=$((NOW + WEEK7 / 2)) E2=$((NOW + WEEK7 / 2 + 2 * HOUR))
put seat-1 "$E" 43 "$NOW"; good_tick "$NOW" "account A is fast"
is "account A is fast" seat-1 "$E" sign '"fast"'
t=$((NOW + 4 * HOUR))
put seat-1 "$E2" 42 "$t"; good_tick "$t" "account B comes beside it"
is "account A stays fast" seat-1 "$E" sign '"fast"'
is "account B does not take over the sign of A" seat-1 "$E2" sign '"normal"'

echo "== the last 24 hours and the time for 85 =="
fresh
line $((NOW - 2 * HOUR)) seat-1 "$R" 10; put seat-1 "$R" 20 "$NOW"
good_tick "$NOW" "history of 2 hours"
is "history of 2 hours: no points" seat-1 "$R" last_day null
is "history of 2 hours: no hours" seat-1 "$R" last_day_hours null
is "history of 2 hours: no time for 85" seat-1 "$R" full_at_85 null
fresh
line $((NOW - 3 * HOUR)) seat-1 "$R" 10; put seat-1 "$R" 20 "$NOW"
good_tick "$NOW" "history of 3 hours"
is "history of 3 hours: points" seat-1 "$R" last_day 10
is "history of 3 hours: hours" seat-1 "$R" last_day_hours 3
fresh
line $((NOW - 5 * HOUR)) seat-1 "$R" 10; put seat-1 "$R" 20 "$NOW"
line $((NOW - 20 * HOUR)) seat-2 "$R" 1; line $((NOW - 20 * HOUR)) seat-1 $((R + 2 * DAY)) 1
good_tick "$NOW" "history of 5 hours"
is "history of 5 hours: points, of this folder and week alone" seat-1 "$R" last_day 10
is "history of 5 hours: hours" seat-1 "$R" last_day_hours 5
is "history of 5 hours: 65 points at 2 an hour" seat-1 "$R" full_at_85 $((NOW + 117000))
fresh
line $((NOW - 30 * HOUR)) seat-1 "$R" 10; line $((NOW - 24 * HOUR)) seat-1 "$R" 12
line $((NOW - 10 * HOUR)) seat-1 "$R" 20; put seat-1 "$R" 30 "$NOW"
good_tick "$NOW" "history of 30 hours"
is "history of 30 hours: from the figure that held 24 hours ago" seat-1 "$R" last_day 18
is "history of 30 hours: 24 hours" seat-1 "$R" last_day_hours 24
is "history of 30 hours: 55 points at 0.75 an hour" seat-1 "$R" full_at_85 $((NOW + 264000))
# 50 points came at some time in 72 hours, as the account was used from another place.
fresh
line $((NOW - 72 * HOUR)) seat-1 "$R" 10; put seat-1 "$R" 60 "$NOW"
good_tick "$NOW" "back after 72 hours"
is "back after 72 hours: a third of the points is of the last day" seat-1 "$R" last_day 16.667
is "back after 72 hours: 24 hours" seat-1 "$R" last_day_hours 24
is "back after 72 hours: the time for 85" seat-1 "$R" full_at_85 $((NOW + 36 * HOUR))
# The first tick came long after the first reading: the hours are those of the readings.
fresh
line $((NOW - 3 * HOUR)) seat-1 "$R" 10 $((NOW - 20 * HOUR)); put seat-1 "$R" 20 "$NOW"
good_tick "$NOW" "a first tick long after the reading"
is "a first tick long after the reading: the hours" seat-1 "$R" last_day_hours 20
# Read half an hour ago, and no whole number of hours: 61 points at 4 an hour, from now on.
fresh
line $((NOW - 9000 - 1800)) seat-1 "$R" 10 $((NOW - 9000)); line $((NOW - 9000)) seat-1 "$R" 10 $((NOW - 12600))
put seat-1 "$R" 24 $((NOW - 1800))
good_tick "$NOW" "a reading of half an hour ago"
is "a reading of half an hour ago: the hours are to now" seat-1 "$R" last_day_hours 3.5
is "a reading of half an hour ago: 61 points at 4 an hour, counted from now" seat-1 "$R" full_at_85 $((NOW + 54900))
# 65 points at 2 an hour are 117000 seconds: the reset is at that second, or one before.
for d in 117000 116999; do
  fresh
  line $((NOW - 5 * HOUR)) seat-1 $((NOW + d)) 10; put seat-1 $((NOW + d)) 20 "$NOW"
  good_tick "$NOW" "85 at the reset, $d"
  if [ "$d" = 117000 ]; then want=$((NOW + d)); else want='"not this week"'; fi
  is "85 at the reset, $d" seat-1 $((NOW + d)) full_at_85 "$want"
done
# Somebody removed the reading, and the next one is lower than the history.
fresh
line $((NOW - 5 * HOUR)) seat-1 "$R" 30; put seat-1 "$R" 20 "$NOW"
good_tick "$NOW" "a figure below the history"
is "a figure below the history: no points, never fewer" seat-1 "$R" last_day 0
fresh
line $((NOW - 10 * HOUR)) seat-1 "$R" 20; put seat-1 "$R" 21 "$NOW"
good_tick "$NOW" "a slow week"
is "a slow week: 85 comes after the reset" seat-1 "$R" full_at_85 '"not this week"'
fresh
line $((NOW - 10 * HOUR)) seat-1 "$R" 20; put seat-1 "$R" 20 "$NOW"
good_tick "$NOW" "a week that does not fill"
is "a week that does not fill: no points" seat-1 "$R" last_day 0
is "a week that does not fill: 85 is not this week" seat-1 "$R" full_at_85 '"not this week"'

echo "== the signs =="
# 7 days less a minute have passed, so the pace is the figure / 100 and never over 0.85 below 85.
while read -r used sign full; do
  fresh
  put seat-1 $((NOW + 60)) "$used" "$NOW"
  good_tick "$NOW" "sign at $used"
  is "sign at $used" seat-1 $((NOW + 60)) sign "\"$sign\""
  is "sign at $used: the time for 85" seat-1 $((NOW + 60)) full_at_85 "$full"
done <<'CASES'
84.9 normal null
85 high "now"
94.9 high "now"
95 stop "now"
100 stop "now"
CASES
fresh
put seat-1 "$R" 90 $((NOW - 3 * HOUR)); good_tick "$NOW" "a full week at rest"
is "a full week at rest: high" seat-1 "$R" sign '"high"'
is "a full week at rest: no time for 85" seat-1 "$R" full_at_85 null

# The pace falls while the figure stays at 43: the week goes on. $1 = percent of the week x 100.
fresh
S=$NOW E=$((NOW + WEEK7))
when() { echo $((S + WEEK7 * $1 / 10000)); }
pace() { # $1 = percent of the week x 100, $2 = figure, $3 = wanted pace, $4 = wanted sign, $5 = name
  t=$(when "$1"); put seat-1 "$E" "$2" "$t"; good_tick "$t" "$5"
  is "$5: pace" seat-1 "$E" pace "$3"; is "$5: sign" seat-1 "$E" sign "\"$4\""
}
pace 5000 42.5 0.85 normal "pace 0.85"
pace 5000 43 0.86 fast "pace 0.86"
pace 5244 43 0.82 fast "pace 0.82 after fast"
pace 5375 43 0.8 fast "pace 0.80 after fast"
pace 5443 43 0.79 normal "pace 0.79 after fast"
pace 5443 44.6326 0.82 normal "pace 0.82 after normal"
fresh
# A pace of exactly 0.80 that is 0.7999999999999999 in floating point.
put seat-1 "$E" 9.5 "$((S + 65772))"; tick "$((S + 65772))"
is "8.7 after 65772 s: fast before" seat-1 "$E" sign '"fast"'
put seat-1 "$E" 8.7 "$((S + 65772))"; good_tick "$((S + 65772))" "8.7 after 65772 s"
is "8.7 after 65772 s: the pace is 0.80, still fast" seat-1 "$E" sign '"fast"'
fresh
pace 999 50 null normal "the first 10 percent of a week: no pace"
pace 1000 50 5 fast "10 percent of a week"
fresh
put seat-1 $((NOW + 8 * DAY)) 50 "$NOW"; good_tick "$NOW" "a reset time 8 days ahead"
is "a reset time 8 days ahead: nothing has passed" seat-1 $((NOW + 8 * DAY)) week_passed 0

echo "== the history =="
fresh
put seat-1 "$R" 10 "$NOW"; put seat-2 "$R" 10 "$NOW"
good_tick "$NOW" "first tick"; good_tick $((NOW + 1800)) "second tick, nothing new"
assert_eq "no line when nothing changed" "$(lines)" 2
put seat-1 "$R" 10 $((NOW + 1900)); good_tick $((NOW + 3600)) "a later reading of the same figure"
assert_eq "a line for the later reading, of that week alone" "$(tail -n 1 "$HIST")" "$(printf '%s\tseat-1\t%s\t10\t%s' $((NOW + 3600)) "$R" $((NOW + 1900)))"
assert_eq "three lines in all" "$(lines)" 3
fresh
line $((NOW - 15 * DAY)) seat-1 $((NOW - 14 * DAY)) 12 $((NOW - 15 * DAY - 9))
line $((NOW - 15 * DAY - 1)) seat-1 $((NOW - 14 * DAY)) 11; line $((NOW - 15 * DAY)) seat-1 $((NOW - 14 * DAY)) 12
good_tick "$NOW" "lines of 15 days"
assert_eq "lines older than 15 days go, by the time of their tick, the others stay" "$(cut -f4 "$HIST" | tr '\n' ' ')" "12 12 "
fresh
line $((NOW - 5 * HOUR)) seat-1 "$R" 10; printf 'rubbish\n\377\376\t\n' >> "$HIST"; line $((NOW - 4 * HOUR)) seat-1 "$R" 101
line $((NOW - 4 * HOUR)) seat-1 "$R" 15; put seat-1 "$R" 20 "$NOW"
good_tick "$NOW" "a history with rubbish"
assert_eq "a history with rubbish: three lines counted" "$(jq .history_lines_passed_over "$TABLE")" 3
is "a history with rubbish: the good lines are used" seat-1 "$R" last_day 10
assert_eq "a history with rubbish: the good lines stay" "$(cut -f4 "$HIST" | tr '\n' ' ')" "10 15 20 "
# A cut last line can still look whole: its time has lost its last digits.
fresh
line $((NOW - 5 * HOUR)) seat-1 "$R" 10
printf '%s\tseat-1\t%s\t20\t%s' $((NOW - HOUR)) "$R" 19000 >> "$HIST"; put seat-1 "$R" 20 "$NOW"
good_tick "$NOW" "a history with a cut last line"
assert_eq "a cut last line: counted" "$(jq .history_lines_passed_over "$TABLE")" 1
assert_eq "a cut last line: the next line does not stick to it" "$(cut -f1,5 "$HIST")" \
  "$(printf '%s\t%s\n%s\t%s' $((NOW - 5 * HOUR)) $((NOW - 5 * HOUR)) "$NOW" "$NOW")"

echo "== a clock that went back =="
fresh
line $((NOW - 5 * HOUR)) seat-1 "$R" 10; put seat-1 "$R" 30 "$NOW"; good_tick "$NOW" "before the clock goes back"
t=$((NOW - HOUR)); good_tick "$t" "the clock went back an hour"
assert_eq "clock back: no second line" "$(lines)" 2
is "clock back an hour: still in use" seat-1 "$R" in_use true
is "clock back: hours up to this clock" seat-1 "$R" last_day_hours 4
put seat-1 "$R" 31 "$t"; good_tick "$t" "a reading by the new clock"
is "clock back: the new reading is taken" seat-1 "$R" used 31
assert_eq "clock back: and has its line" "$(lines)" 3
put seat-1 "$R" 31 $((NOW + 2 * DAY)); good_tick "$NOW" "a reading from far ahead, alone"
is "a reading from 2 days ahead is not in use" seat-1 "$R" in_use false
put seat-1 $((R + DAY)) 5 "$NOW"; good_tick "$NOW" "a reading from far ahead and a real one"
is "a reading from 2 days ahead does not hide the real one" seat-1 $((R + DAY)) in_use true
put seat-1 "$R" 31 $((NOW + 50 * 60)); good_tick "$NOW" "a reading from 50 minutes ahead"
is "a reading from 50 minutes ahead does not hide the real one" seat-1 $((R + DAY)) in_use true
put seat-1 "$R" 31 $((NOW + 2)); good_tick "$NOW" "a reading from 2 seconds ahead"
is "a reading written while the tick began is the newest" seat-1 "$R" in_use true
# 30 was read by a clock that ran 6 hours ahead, 40 after it was put right.
fresh
line "$NOW" seat-1 "$R" 30 $((NOW + 6 * HOUR)); line $((NOW + 5 * HOUR)) seat-1 "$R" 40
t=$((NOW + 30 * HOUR)); put seat-1 "$R" 50 "$t"; good_tick "$t" "24 hours after a clock that was ahead"
is "24 hours after a clock that was ahead: from 40, not from 30" seat-1 "$R" last_day 10

echo "== faults =="
for old in 'rubbish' '' '[]' '{"rows":5}' '{"rows":[5,{"folder":["a"]},{"folder":"seat-1","reset":"x","sign":"fast"}]}' '{"rows":[{"sign":'; do
  fresh
  put seat-1 "$R" 30 "$NOW"; printf '%s' "$old" > "$TABLE"
  good_tick "$NOW" "an old table [$old]"
  is "an old table [$old]: replaced" seat-1 "$R" used 30
done
fresh
put seat-1 "$R" 30 "$NOW"; head -c 200000 /dev/zero | tr '\0' '[' > "$TABLE"
good_tick "$NOW" "an old table of 200000 brackets"
is "an old table of 200000 brackets: replaced" seat-1 "$R" used 30

# Old files with something in them, a reading that is new, and one file that is to be removed.
ready() {
  fresh
  line $((NOW - 5 * HOUR)) seat-1 "$R" 10; put seat-1 "$R" 20 $((NOW - HOUR)); tick $((NOW - HOUR))
  put seat-1 "$R" 30 "$NOW"; put seat-1 $((NOW - 2 * DAY)) 99 $((NOW - 3 * DAY))
}
ready; chmod 500 "$STATE"
if [ -w "$STATE" ]; then
  _skip "fault, a state folder that cannot be written" "this user can write into a folder of mode 500"
else
  before=$(whole); tick "$NOW"
  one_line "fault, a state folder that cannot be written" 1
  assert_eq "fault, a state folder that cannot be written: all as it was" "$(whole)" "$before"
  chmod 700 "$STATE"; fresh; put seat-1 "$R" 20 "$NOW"; chmod 500 "$STATE"; tick "$NOW"
  one_line "fault, a state folder that cannot be written, no lock file yet" 1
fi
chmod 700 "$STATE"
fresh; rmdir "$STATE"; tick "$NOW"
one_line "fault, no state folder" 1
if [ -e "$STATE" ]; then _fail "fault, no state folder: none is made" "it is there"; else _pass "fault, no state folder: none is made"; fi
ready; before=$(whole); tick 'x[1]'
one_line "fault, a clock that is no number" 1
assert_eq "fault, a clock that is no number: all as it was" "$(whole)" "$before"
ready; rm "$HIST"; mkdir "$HIST"; before=$(whole); tick "$NOW"
one_line "fault, a folder in the history's place" 1
assert_eq "fault, a folder in the history's place: all as it was" "$(whole)" "$before"

audited() { AUTODEV_USAGE_NOW=$NOW timeout 20 python3 "$SB/audit.py" "$T" tick > "$SB/out" 2> "$SB/err"; RC=$?; }
gone=usage-week.seat-1.$((NOW - 2 * DAY))
ready; before=$(whole); AT_RENAME=usage-history.tsv:full audited
one_line "fault, full disk at the history's move" 1
assert_eq "fault, full disk at the history's move: all as it was" "$(whole)" "$before"
ready; before=$(cat "$TABLE"); AT_RENAME=usage-table.json:full audited
one_line "fault, full disk at the table's move" 1
assert_eq "fault, full disk at the table's move: the old table is whole" "$(cat "$TABLE")" "$before"
assert_eq "fault, full disk at the table's move: no temporary file stays" "$(cd "$STATE" && echo *.tmp)" "*.tmp"
assert_file "fault, full disk at the table's move: nothing is removed" "$STATE/$gone"
# A write that the system itself refuses: no file may grow, so stderr goes through a pipe.
ready; before=$(whole)
said=$( ulimit -f 0; AUTODEV_USAGE_NOW=$NOW timeout 20 python3 "$T" tick 2>&1 ); RC=$?
assert_eq "fault, no room for a byte: exit 1" "$RC" 1
assert_contains "fault, no room for a byte: one line" "$said" "usage-table: "
assert_eq "fault, no room for a byte: and no more" "$(printf '%s\n' "$said" | grep -c .)" 1
assert_eq "fault, no room for a byte: all as it was" "$(whole)" "$before"

ready; before=$(cat "$TABLE"); AT_RENAME=usage-table.json:kill audited
assert_eq "killed between history and table: it was killed" "$RC" 137
assert_eq "killed between: the history has its line" "$(tail -n 1 "$HIST" | cut -f1,4)" "$(printf '%s\t30' "$NOW")"
assert_eq "killed between: the old table is whole" "$(cat "$TABLE")" "$before"
held_lines=$(lines)
good_tick $((NOW + 60)) "killed between, the next tick"
assert_eq "killed between, the next tick: no line twice" "$(lines)" "$held_lines"
is "killed between, the next tick: the figure" seat-1 "$R" used 30
is "killed between, the next tick: the points" seat-1 "$R" last_day 20
assert_eq "killed between, the next tick: no temporary file stays" "$(cd "$STATE" && echo *.tmp)" "*.tmp"
assert_no_file "killed between, the next tick: the old file is gone" "$STATE/$gone"

echo "== two ticks at once =="
ready; before=$(whole)
exec 8<> "$STATE/usage-table.lock"; flock -n 8
tick "$NOW"
one_line "a second tick" 75
assert_eq "a second tick changes nothing" "$(whole)" "$before"
exec 8>&-
good_tick "$NOW" "control: with the lock free"
is "control: with the lock free it is written" seat-1 "$R" used 30
# All is read under the lock: a whole tick of another process, then a new reading, come just before it.
ready; export T R NOW
AT_LOCK='AUTODEV_USAGE_NOW=$NOW python3 "$T" tick && printf "pct=33 ts=%s\n" "$NOW" > "$STATE/usage-week.seat-1.$R"' audited
assert_eq "a tick just before the lock: exit 0" "$RC [$(cat "$SB/err")]" "0 []"
assert_eq "a tick just before the lock: its line stays, and ours comes after it" "$(cut -f4 "$HIST" | tr '\n' ' ')" "10 20 30 33 "
is "a tick just before the lock: the newest figure" seat-1 "$R" used 33

echo "== show =="
ready; good_tick "$NOW" "a table to show"
put seat-2 $((R + 90)) 97 $((NOW - 4 * HOUR)); tick "$NOW"
before=$(whole)
at $((NOW + 720)) show
assert_eq "show: exit 0, nothing on stderr" "$RC [$(cat "$SB/err")]" "0 []"
assert_contains "show: how old the table is" "$(head -n 1 "$SB/out")" "12 minutes old"
assert_not_contains "show: not old" "$(cat "$SB/out")" "OLD"
assert_eq "show: a head line, the names of the fields and one line for each row" "$(grep -c . "$SB/out")" 4
row=$(grep '^seat-1 ' "$SB/out" | tr -s ' ')
assert_contains "show: the row in use" "$row" "seat-1 yes 30% $(date -d "@$NOW" '+%m-%d %H:%M') $(date -d "@$R" '+%m-%d %H:%M')"
assert_contains "show: the points and hours" "$row" "+20 in 5h"
assert_contains "show: the time for 85" "$row" "$(date -d "@$((NOW + 49500))" '+%m-%d %H:%M')"
assert_contains "show: the row at rest, with its sign" "$(grep '^seat-2 ' "$SB/out" | tr -s ' ')" "seat-2 no 97%"
assert_contains "show: the sign" "$(grep '^seat-2 ' "$SB/out")" "stop"
at $((NOW + 2 * HOUR)) show
assert_contains "show, 2 hours: not old yet" "$(cat "$SB/out")" "2.0 hours old"
assert_not_contains "show, 2 hours: no word OLD" "$(cat "$SB/out")" "OLD"
at $((NOW + 2 * HOUR + 1)) show
assert_eq "show, a second more: the first word is OLD" "$(head -n 1 "$SB/out" | cut -d' ' -f1)" OLD
at $((NOW - 600)) show
assert_contains "show, a clock that went back" "$(head -n 1 "$SB/out")" "ahead of this clock"
at "$NOW" show --json
if cmp -s "$SB/out" "$TABLE"; then _pass "show --json: the file, byte for byte"; else _fail "show --json: the file, byte for byte" "$(head -c 300 "$SB/out")"; fi
assert_eq "show changes nothing" "$(whole)" "$before"
OPEN_LOG="$SB/opened-show" AUTODEV_USAGE_NOW=$NOW timeout 20 python3 "$SB/audit.py" "$T" show > "$SB/out" 2> "$SB/err"
assert_eq "show opens the table and no other file of the folder" "$(sort -u "$SB/opened-show")" "usage-table.json"
fresh; at "$NOW" show
one_line "show without a table" 1
for bad in 'rubbish' '[]' '{}' '{"made_at":5,"rows":[{}]}'; do
  fresh; printf '%s' "$bad" > "$TABLE"; at "$NOW" show
  one_line "show, a table that is none [$bad]" 1
  assert_eq "show, a table that is none [$bad]: nothing on stdout" "$(cat "$SB/out")" ""
done
fresh; tick "$NOW"; at "$NOW" show
assert_contains "show, no open week" "$(cat "$SB/out")" "no open week"
at "$NOW"; assert_eq "no command: exit 2" "$RC" 2

sandbox_rm
finish
