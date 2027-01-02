#!/usr/bin/env bash
# The status line leaves the weekly usage reading in
# state/usage-week.<config folder>.<resets_at>.
#
# cc-statusline.sh gets `rate_limits.seven_day` on stdin in some sessions. This
# file pins what it does with it:
#   - which readings count, and the file's one line `pct=<number> ts=<seconds>`,
#   - the config folder's short name, which never holds a dot or a slash,
#   - one file for each folder and reset time, never a lower figure, no needless rewrite,
#   - every fault of a step leaves the status line, its exit code and stderr alone,
#   - no program more is started when nothing is written, two at most when it is.
#
# The clock is made up (AUTODEV_USAGE_NOW). With USAGE_BASE=<an older
# cc-statusline.sh> the same inputs also go through that script, and stdout,
# stderr and exit code must be the same bytes.
# shellcheck disable=SC2016  # stand-ins and rubbish hold $ signs that stay as they are

. "$(dirname "$0")/lib.sh"

SID=77777777-7777-4777-8777-777777777777
NOW=1900000000
DAY=86400
WEEK=$((NOW + 3 * DAY))      # the reset time of most cases

sandbox_new
export AUTODEV_USAGE_NOW=$NOW
export CLAUDE_CONFIG_DIR="$SB/.seat-1"
FOLDER=seat-1                # what the file name holds of it
NEW="$BIN/cc-statusline.sh"
BASE=""
if [ -n "${USAGE_BASE:-}" ]; then
  BASE="$BIN/cc-statusline-base.sh"   # beside the libraries that it sources
  cp "$USAGE_BASE" "$BASE"
fi

# A status line input; $1 = the JSON of rate_limits, or "" for none; $2 = session id.
input() {
  local rl=""
  [ -n "$1" ] && rl="\"rate_limits\":$1,"
  printf '{"session_id":"%s",%s"model":{"display_name":"Claude"},"context_window":{"used_percentage":20.5,"total_input_tokens":1234,"context_window_size":1000000}}' \
    "${2-$SID}" "$rl"
}
week() { printf '{"seven_day":{"used_percentage":%s,"resets_at":%s}}' "$1" "${2:-$WEEK}"; }

# Run a script on an input; the three results go to $SB/<name>.{out,err,rc}.
# A script that hangs (on a pipe in the file's place) ends as exit 124.
run() { # $1 = name, $2 = script, $3 = input
  printf '%s' "$3" | timeout 20 bash "$2" > "$SB/$1.out" 2> "$SB/$1.err"
  printf '%s\n' "$?" > "$SB/$1.rc"
}
feed() { run new "$NEW" "$(input "$(week "$1" "${2:-$WEEK}")")"; }
held() { cat "$STATE/usage-week.$FOLDER.${1:-$WEEK}" 2>/dev/null; }
files() { local f; for f in "$STATE"/usage-week.*; do if [ -e "$f" ] || [ -L "$f" ]; then printf '%s ' "${f##*/}"; fi; done; }
clear_week() { rm -f "$STATE"/usage-week.*; }

# The line of an input without the fields: what every other input must show.
run plain "$NEW" "$(input "")"
assert_contains "control: the line is drawn with the context percentage" "$(cat "$SB/plain.out")" "(20.5%)"
# Every later exit code is compared with this one, so this one is pinned to 0.
assert_eq "control: the exit code without a reading is 0" "$(cat "$SB/plain.rc")" 0

same_line() { # $1 = name; compares the last run of the new script
  if cmp -s "$SB/new.out" "$SB/plain.out" && cmp -s "$SB/new.rc" "$SB/plain.rc" && [ ! -s "$SB/new.err" ]; then
    _pass "$1: same line, same exit code, nothing on stderr"
  else
    _fail "$1: same line, same exit code, nothing on stderr" \
      "line [$(cat "$SB/new.out")] exit $(cat "$SB/new.rc") stderr [$(cat "$SB/new.err")]"
  fi
}
same_as_base() { # $1 = name, $2 = input
  [ -n "$BASE" ] || return 0
  run base "$BASE" "$2"
  if cmp -s "$SB/new.out" "$SB/base.out" && cmp -s "$SB/new.err" "$SB/base.err" && cmp -s "$SB/new.rc" "$SB/base.rc"; then
    _pass "$1: byte for byte the base's stdout, stderr and exit code"
  else
    _fail "$1: byte for byte the base's stdout, stderr and exit code" \
      "base [$(cat "$SB/base.out")|$(cat "$SB/base.err")|$(cat "$SB/base.rc")]"
  fi
}

echo "== which readings count =="
# jq 1.6 refuses the bare literal nan, newer versions take it. Where it is refused the
# whole input is no JSON, for the script and for the base: nothing is written, not even
# the context percentage, and jq's own words on stderr are the base's too.
nan_row="percentage nan" nan_want=-
if ! input "$(week nan)" | jq . > /dev/null 2>&1; then
  nan_row="percentage nan, this jq refuses nan" nan_want=refused
fi
# name | rate_limits | the file's line, - for no file, refused for no JSON | reset time
while IFS='|' read -r name rl want reset; do
  clear_week
  rm -f "$STATE/$SID.ctx"   # else the file of the row before passes for this row's
  i=$(input "$rl")
  run new "$NEW" "$i"
  if [ "$want" = refused ]; then
    assert_eq "$name: no file" "$(files)" ""
    assert_no_file "$name: no context percentage either" "$STATE/$SID.ctx"
    same_as_base "$name" "$i"
    continue
  fi
  same_line "$name"
  assert_contains "$name: the context percentage is kept" "$(cat "$STATE/$SID.ctx" 2>/dev/null)" "pct=20.5 tok="
  if [ "$want" = - ]; then
    assert_eq "$name: no file" "$(files)" ""
  else
    assert_eq "$name: one file, named by the folder and the reset time" "$(files)" "usage-week.$FOLDER.$reset "
    assert_eq "$name: its line" "$(held "$reset")" "$want"
  fi
  same_as_base "$name" "$i"
done <<CASES
both fields|$(week 84.9)|pct=84.9 ts=$NOW|$WEEK
no rate_limits||-|
no percentage|{"seven_day":{"resets_at":$WEEK}}|-|
no reset time|{"seven_day":{"used_percentage":50}}|-|
a string for the percentage|$(week '"50"')|-|
a string for the reset time|$(week 50 "\"$WEEK\"")|-|
percentage 0|$(week 0)|pct=0 ts=$NOW|$WEEK
percentage 100|$(week 100)|pct=100 ts=$NOW|$WEEK
percentage 100.5|$(week 100.5)|-|
percentage -1|$(week -1)|-|
$nan_row|$(week nan)|$nan_want|
percentage 9e1|$(week 9e1)|pct=90 ts=$NOW|$WEEK
percentage 1e-7|$(week 1e-7)|pct=0 ts=$NOW|$WEEK
reset time in the past|$(week 50 $((NOW - 1)))|-|
reset time now|$(week 50 "$NOW")|pct=50 ts=$NOW|$NOW
reset time 8 days ahead|$(week 50 $((NOW + 8 * DAY)))|pct=50 ts=$NOW|$((NOW + 8 * DAY))
reset time 8 days and a second ahead|$(week 50 $((NOW + 8 * DAY + 1)))|-|
reset time 9 days ahead|$(week 50 $((NOW + 9 * DAY)))|-|
reset time not whole|$(week 50 "$WEEK.5")|-|
only the five hour window|{"five_hour":{"used_percentage":50,"resets_at":$WEEK}}|-|
rate_limits is text|"50"|-|
seven_day is a list|{"seven_day":[50,$WEEK]}|-|
CASES

# The session's first call has no context percentage yet, and can have a reading.
clear_week
rm -f "$STATE/$SID.ctx"
i=$(printf '{"session_id":"%s","rate_limits":%s,"model":{"display_name":"Claude"}}' "$SID" "$(week 84.9)")
run new "$NEW" "$i"
assert_eq "no context percentage: the reading is written" "$(held)" "pct=84.9 ts=$NOW"
assert_no_file "no context percentage: no context file" "$STATE/$SID.ctx"
assert_eq "no context percentage: exit code 0" "$(cat "$SB/new.rc")" 0
assert_eq "no context percentage: nothing on stderr" "$(cat "$SB/new.err")" ""
assert_contains "no context percentage: the line is drawn" "$(cat "$SB/new.out")" "Claude"
assert_not_contains "no context percentage: no percentage in the line" "$(cat "$SB/new.out")" "%)"
same_as_base "no context percentage" "$i"

echo "== the config folder's name in the file name =="
# $1 = name of the row, $2 = CLAUDE_CONFIG_DIR, or "unset"; $3 = the folder field
named() {
  clear_week
  if [ "$2" = unset ]; then ( unset CLAUDE_CONFIG_DIR; feed 50 ); else CLAUDE_CONFIG_DIR=$2 feed 50; fi
  assert_eq "folder, $1" "$(files)" "usage-week.$3.$WEEK "
  same_line "folder, $1"
}
long=$(printf 'a%.0s' {1..40})
named "no variable" unset claude
named "an empty variable" "" claude
named "the default folder by name" "$SB/.claude" claude
named "a plain name" "$SB/seat-7" seat-7
named "a dot at the start" "$SB/.seat_B-2" seat_B-2
named "a slash at the end" "$SB/seat-3/" seat-3
named "three slashes at the end" "$SB/seat-3///" seat-3
named "a name with no path" seat-4 seat-4
named "a blank" "$SB/my seat" other
named "a dot in the middle" "$SB/seat.5" other
named "two dots at the start" "$SB/..seat" other
named "a line break" "$SB/seat"$'\n'"6" other
named "a line break at the end" "$SB/seat"$'\n' other
named "40 signs" "$SB/$long" "$long"
named "41 signs" "$SB/${long}a" other
named "a dot and 40 signs" "$SB/.$long" "$long"
named "the folder above" "$SB/.." other
named "this folder" "$SB/." other
named "the root folder" / other
named "a letter that is not ASCII" "$SB/séat" other
named "a star" "$SB/*" other
named "text that looks like a command" "$SB/\$(touch x)" other

clear_week
CLAUDE_CONFIG_DIR="$SB/.seat-1" feed 90
CLAUDE_CONFIG_DIR="$SB/.seat-2" feed 12
assert_eq "two folders with the same reset time keep two files" "$(files)" "usage-week.seat-1.$WEEK usage-week.seat-2.$WEEK "
assert_eq "two folders: the first figure stays" "$(cat "$STATE/usage-week.seat-1.$WEEK")" "pct=90 ts=$NOW"
assert_eq "two folders: the lower second figure is written" "$(cat "$STATE/usage-week.seat-2.$WEEK")" "pct=12 ts=$NOW"

echo "== the real clock, when none is made up =="
clear_week
real=$(date +%s)
( unset AUTODEV_USAGE_NOW; feed 42 "$((real + DAY))" )
got=$(held "$((real + DAY))")
case "$got" in
  'pct=42 ts='[0-9]*)
    if [ "${got##*ts=}" -ge "$real" ] && [ "${got##*ts=}" -le "$(date +%s)" ]; then
      _pass "ts is the time of the reading"
    else
      _fail "ts is the time of the reading" "$got"
    fi ;;
  *) _fail "ts is the time of the reading" "got [$got]" ;;
esac

echo "== one file for each reset time =="
clear_week
feed 90; feed 12 "$((WEEK + 4 * DAY))"
assert_eq "a second reset time has its own file" "$(files)" "usage-week.$FOLDER.$WEEK usage-week.$FOLDER.$((WEEK + 4 * DAY)) "
assert_eq "reset time in the key: the first figure stays" "$(held)" "pct=90 ts=$NOW"
assert_eq "reset time in the key: the lower second figure is written" "$(held "$((WEEK + 4 * DAY))")" "pct=12 ts=$NOW"

echo "== when a file is written again =="
at() { AUTODEV_USAGE_NOW=$((NOW + $1)) feed "$2"; }
again() { # $1 = name, $2 = seconds later, $3 = percentage, $4 = wanted line; the file holds 85.5
  clear_week; feed 85.5; at "$2" "$3"; assert_eq "$1" "$(held)" "$4"; same_line "$1"
}
again "same figure, 299 s old: left alone" 299 85.5 "pct=85.5 ts=$NOW"
again "same figure, 300 s old: ts renewed" 300 85.5 "pct=85.5 ts=$((NOW + 300))"
again "same figure in another form: left alone" 10 85.50 "pct=85.5 ts=$NOW"
again "a higher figure: written at once" 1 85.6 "pct=85.6 ts=$((NOW + 1))"
again "a higher figure with more digits" 1 85.50000000000001 "pct=85.50000000000001 ts=$((NOW + 1))"
again "never lower: a lower figure does not replace it" 1 85.4 "pct=85.5 ts=$NOW"
again "never lower: nor does it renew ts when the file is old" 3000 9 "pct=85.5 ts=$NOW"
again "the clock went back: the same figure is written" -60 85.5 "pct=85.5 ts=$((NOW - 60))"
clear_week; feed 9.5; at 1 10
assert_eq "10 is more than 9.5: compared as numbers, not as text" "$(held)" "pct=10 ts=$((NOW + 1))"

echo "== the faults: the line stays, stderr stays empty =="
F="$STATE/usage-week.$FOLDER.$WEEK"
# A stand-in for one program: $1 = its name, the body comes on stdin.
mkdir -p "$SB/fake"
fake() { { printf '#!/bin/bash\n'; cat; } > "$SB/fake/$1"; chmod +x "$SB/fake/$1"; }
fake_feed() { PATH="$SB/fake:$PATH" feed "$1"; }

clear_week; run new "$NEW" "$(input "")"
same_line "fault, fields absent"

clear_week; mkdir "$F"; feed 86
same_line "fault, a folder in the file's place"
assert_eq "fault, a folder in the file's place: nothing is put into it" "$(ls -A "$F")" ""
assert_eq "fault, a folder in the file's place: no temporary file stays" "$(files)" "usage-week.$FOLDER.$WEEK "
rmdir "$F"

# The folder comes after the check: only the move itself can refuse it then.
REAL_FLOCK=$(command -v flock) REAL_MV=$(command -v mv)
export REAL_FLOCK REAL_MV F
fake mv <<'FAKE'
case "$*" in *usage-week.*) mkdir "$F" ;; esac
exec "$REAL_MV" "$@"
FAKE
clear_week; fake_feed 86
same_line "fault, a folder that comes just before the move"
assert_eq "fault, a folder that comes just before the move: nothing is put into it" "$(ls -A "$F")" ""
assert_eq "fault, a folder that comes just before the move: no temporary file stays" "$(files)" "usage-week.$FOLDER.$WEEK "
rmdir "$F"

fake mv <<'FAKE'
case "$*" in *usage-week.*) : > "$SB/move-refused"; echo "mv: No space left on device" >&2; exit 1 ;; esac
exec "$REAL_MV" "$@"
FAKE
clear_week; feed 85; fake_feed 86
assert_file "control: the move was tried and refused" "$SB/move-refused"
same_line "fault, full disk at the move"
assert_eq "fault, full disk at the move: the old file stays" "$(held)" "pct=85 ts=$NOW"
assert_eq "fault, full disk at the move: no temporary file stays" "$(files)" "usage-week.$FOLDER.$WEEK "
rm "$SB/fake/mv"

# flock is started by the script itself, so its parent's id is in the temporary name.
fake flock <<'FAKE'
ln -s /dev/full "$F.tmp.$PPID"
: > "$SB/full-armed"
exec "$REAL_FLOCK" "$@"
FAKE
clear_week; feed 85; fake_feed 86
assert_file "control: the full disk was in place" "$SB/full-armed"
same_line "fault, full disk at the write"
assert_eq "fault, full disk at the write: the old file stays" "$(held)" "pct=85 ts=$NOW"
assert_eq "fault, full disk at the write: no temporary file stays" "$(files)" "usage-week.$FOLDER.$WEEK "
rm "$SB/fake/flock"

clear_week
for junk in 'rubbish' '' 'pct= ts=' 'pct=9..9 ts=5' 'pct=999 ts=1900000000' 'pct=99 ts=abc' 'pct=99' '\0\377\0pct=99' 'pct=$(id) ts=1'; do
  printf '%b' "$junk" > "$F"; feed 86
  same_line "fault, an old file with rubbish [$junk]"
  assert_eq "fault, an old file with rubbish [$junk]: replaced by the reading" "$(held)" "pct=86 ts=$NOW"
done

# A zero in front and an 8 or 9 in it: no octal number, but a time like any other.
clear_week
early="0${NOW/19/18}"
printf 'pct=86 ts=%s\n' "0$((NOW - 1))" > "$F"; feed 86
same_line "a stored time with a zero in front, 1 s old"
assert_eq "a stored time with a zero in front, 1 s old: left alone" "$(held)" "pct=86 ts=0$((NOW - 1))"
printf 'pct=86 ts=%s\n' "$early" > "$F"; feed 86
same_line "a stored time $early"
assert_eq "a stored time $early: old, so ts is renewed" "$(held)" "pct=86 ts=$NOW"

clear_week; mkfifo "$F"; feed 86
same_line "fault, a pipe in the file's place"
rm "$F"

# A session id would make older steps of the script write, and these speak on
# stderr in a read-only folder at the base too. Without one only the reading writes.
chmod 500 "$STATE"
if [ -w "$STATE" ]; then
  _skip "fault, the state folder read-only" "this user can write into a folder of mode 500"
else
  i=$(input "$(week 86)" "")
  run new "$NEW" "$i"
  chmod 700 "$STATE"; assert_eq "fault, the state folder read-only: no file" "$(files)" ""; chmod 500 "$STATE"
  same_as_base "fault, the state folder read-only" "$i"
  cp "$SB/plain.out" "$SB/keep.out"
  run plain "$NEW" "$(input "" "")"
  same_line "fault, the state folder read-only"
  mv "$SB/keep.out" "$SB/plain.out"
  # With a session id: the reading adds no word to what the older steps say.
  run new "$NEW" "$(input "$(week 86)")"
  assert_not_contains "fault, the state folder read-only, with a session: no word on the reading" \
    "$(cat "$SB/new.err")" "usage-week"
  assert_eq "fault, the state folder read-only, with a session: same line" "$(cat "$SB/new.out")" "$(cat "$SB/plain.out")"
fi
chmod 700 "$STATE"
run plain "$NEW" "$(input "")"

AUTODEV_USAGE_NOW='x[$(touch "$SB/ran")]' feed 86
same_line "fault, a clock that is no number"
assert_no_file "fault, a clock that is no number: not evaluated" "$SB/ran"

echo "== two sessions at the same moment =="
# The check is made again under the lock: a higher figure lands in between.
fake flock <<'FAKE'
printf 'pct=92 ts=%s\n' "$AUTODEV_USAGE_NOW" > "$F"
exec "$REAL_FLOCK" "$@"
FAKE
clear_week; feed 80; fake_feed 86
assert_eq "never lower: a higher figure that came before the lock stays" "$(held)" "pct=92 ts=$NOW"
same_line "a higher figure that came before the lock"
rm "$SB/fake/flock"
clear_week; feed 80
fake flock <<'FAKE'
printf '%s\n' "$*" > "$SB/flock-args"
exec "$REAL_FLOCK" "$@"
FAKE
exec 8< "$STATE"; "$REAL_FLOCK" -n 8
fake_feed 86
assert_eq "another session writes: this one leaves it" "$(held)" "pct=80 ts=$NOW"
assert_eq "another session writes: the lock is asked for without waiting" "$(cat "$SB/flock-args")" "-n 9"
same_line "another session writes"
rm "$SB/fake/flock"
exec 8<&-
feed 86
assert_eq "control: with the lock free it is written" "$(held)" "pct=86 ts=$NOW"

echo "== the programs that the script starts =="
# Only stand-ins are on the PATH, each one counts itself and runs the real one.
mkdir -p "$SB/count"
for p in awk basename bash cat cut date dirname env flock git grep head jq mkdir mv readlink rm sed setsid sleep sort stat tail tr wc; do
  real=$(type -P "$p") || continue
  printf '#!/bin/bash\nprintf "%%s\\n" %s >> "$SB/started"\nexec %s "$@"\n' "$p" "$real" > "$SB/count/$p"
  chmod +x "$SB/count/$p"
done
count() { # $1 = script, $2 = input; prints the count, or what went wrong
  : > "$SB/started"
  printf '%s' "$2" | PATH="$SB/count" /bin/bash "$1" > /dev/null 2> "$SB/count.err"
  if [ -s "$SB/count.err" ]; then cat "$SB/count.err"; else grep -c . "$SB/started"; fi
}
clear_week
none=$(count "$NEW" "$(input "")")
case "$none" in ''|*[!0-9]*|0) _fail "control: programs are counted" "$none" ;; *) _pass "control: programs are counted ($none)" ;; esac
wrote=$(count "$NEW" "$(input "$(week 86)")")
assert_eq "control: that run wrote a reading" "$(held)" "pct=86 ts=$NOW"
assert_eq "at most two more when a reading is written" "$((wrote - none <= 2))" 1
assert_eq "none more when the file holds it" "$(count "$NEW" "$(input "$(week 86)")")" "$none"
assert_eq "none more for a lower figure" "$(count "$NEW" "$(input "$(week 50)")")" "$none"
assert_eq "none more for no reading" "$(count "$NEW" "$(input "$(week 101)")")" "$none"
if [ -n "$BASE" ]; then
  base_none=$(count "$BASE" "$(input "")")   # an older base names its file in another way, and would write
  assert_eq "the base starts as many when nothing is written" "$none" "$base_none"
fi

echo "== no flock on the machine: no lock, so no reading =="
# The same PATH as above, with and then without flock.
limit=$(type -P timeout)   # not on that PATH
bare() { # $1 = name, $2 = input; like run, for the new script
  printf '%s' "$2" | PATH="$SB/count" "$limit" 20 /bin/bash "$NEW" > "$SB/$1.out" 2> "$SB/$1.err"
  printf '%s\n' "$?" > "$SB/$1.rc"
}
clear_week; bare new "$(input "$(week 86)")"
assert_eq "control: this PATH with flock writes the reading" "$(held)" "pct=86 ts=$NOW"
rm "$SB/count/flock"
bare plain "$(input "")"
assert_contains "control: the line is drawn without flock" "$(cat "$SB/plain.out")" "(20.5%)"
assert_eq "control: the exit code without flock is 0" "$(cat "$SB/plain.rc")" 0
clear_week; bare new "$(input "$(week 86)")"
assert_eq "no flock: no reading is written" "$(held)" ""
assert_eq "no flock: the folder holds no file of the week, no temporary one either" "$(files)" ""
same_line "no flock"
clear_week; feed 80; cp "$F" "$SB/lower"
bare new "$(input "$(week 86)")"
if cmp -s "$F" "$SB/lower"; then _pass "no flock: a lower figure stays byte for byte"
else _fail "no flock: a lower figure stays byte for byte" "got [$(held)]"; fi
assert_eq "no flock, a lower figure is there: no temporary file stays" "$(files)" "usage-week.$FOLDER.$WEEK "
same_line "no flock, a lower figure is there"
# Bash calls this function for a missing program: it speaks on stdout and ends with 0.
clear_week
( command_not_found_handle() { echo "no $1 here"; }
  export -f command_not_found_handle
  bare new "$(input "$(week 86)")" )
assert_eq "no flock, a handler for missing commands: no reading is written" "$(files)" ""
same_line "no flock, a handler for missing commands"

sandbox_rm
finish
