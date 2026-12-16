#!/usr/bin/env bash
# The /usage-credits scan (usage-credits-scan.sh) and ci.sh, its caller.
#
# Owner order 2026-11-17: nothing under autodev/bin ever sends /usage-credits.
# The scan prints every hit under a bin folder; empty output means clean. Its
# greps feed pipes, so a grep that could not read a file used to leave empty
# output and exit 0, and a caller read the error as "clean" (I-1069). Here the
# scan must exit non-zero on any read error, with one stderr line that names
# the grep, and ci.sh must fail on that exit as well as on a hit, and say which.
# test-limit-resume.sh holds its own gate (the other caller) to the same two.
#
# Every case builds its own bin folder under a scratch folder; nothing reads the
# real autodev/bin except one check that it is clean.

. "$(dirname "$0")/lib.sh"

SCAN="$SKILL_DIR/test/usage-credits-scan.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/autodev-ucscan.XXXXXX")
# A case leaves mode-000 folders behind; give them back before removal.
cleanup() { chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

# run_scan <bin>: sets $out (stdout), $err (stderr) and $rc (exit status).
# A scan that blocks (a FIFO read with no writer) ends at 10 s with rc 124.
run_scan() {
  out=$(timeout 10 bash "$SCAN" "$1" 2>"$T/stderr" </dev/null); rc=$?
  err=$(cat "$T/stderr")
}
lines() { if [ -z "$1" ]; then echo 0; else printf '%s\n' "$1" | wc -l | tr -d ' '; fi; }
fresh() { # $1 = folder to (re)create empty; prints its path
  chmod -R u+rwx "$1" 2>/dev/null; rm -rf "$1"; mkdir -p "$1"; printf '%s' "$1"
}
# The two allowed lines of the root limit-banner.py, byte for byte.
# shellcheck disable=SC1112  # the curly quote is part of the allowed line
HINT='    re.compile(r"^/usage-credits to finish what you['"'"'’]re working on\.?$"),'
CREDITS='_CREDITS = r"Now using usage credits(?: · " + _GOAL + r")?"'

# A root cannot be refused a read, so mode 000 proves nothing there.
if [ "$(id -u)" -eq 0 ]; then
  CAN_DENY=0
  echo "  SKIP the mode-000 cases (running as root reads mode 000)"
else
  CAN_DENY=1
fi

echo "== a clean bin folder, and one planted hit =="
b=$(fresh "$T/clean/bin")
printf 'echo hello\n' > "$b/ok.sh"
run_scan "$b"
assert_eq "clean: exit 0" "$rc" 0
assert_eq "clean: no output" "$out" ""
assert_eq "clean: nothing on stderr" "$err" ""
printf "printf '/usage-credits'\n" > "$b/planted.sh"
run_scan "$b"
assert_eq "one planted hit: exit 0" "$rc" 0
assert_eq "one planted hit: that line, printed" "$out" "$b/planted.sh:1:printf '/usage-credits'"

echo "== the two allowed lines in the root limit-banner.py stay clean =="
b=$(fresh "$T/allowed/bin")
printf '%s\n%s\n' "$HINT" "$CREDITS" > "$b/limit-banner.py"
run_scan "$b"
assert_eq "allowed lines: exit 0" "$rc" 0
assert_eq "allowed lines: no output" "$out" ""
printf 'keys = "/usage-credits"\n' >> "$b/limit-banner.py"
run_scan "$b"
assert_eq "any other line of the root file is a hit" "$out" '3:keys = "/usage-credits"'
run_scan "$SKILL_DIR/bin"
assert_eq "the real autodev/bin: exit 0" "$rc" 0
assert_eq "the real autodev/bin: no output" "$out" ""

echo "== a missing root limit-banner.py stays allowed =="
b=$(fresh "$T/noroot/bin")
printf 'echo hello\n' > "$b/ok.sh"
run_scan "$b"
assert_eq "no root file: exit 0" "$rc" 0
assert_eq "no root file: no output" "$out" ""

echo "== a folder named limit-banner.py at the root is an error, and still scanned =="
b=$(fresh "$T/root-dir/bin"); mkdir "$b/limit-banner.py"
printf '%s\n' "$CREDITS" > "$b/limit-banner.py/inner.py"
run_scan "$b"
assert_eq "a root folder of that name is not a regular file: exit 2" "$rc" 2
assert_eq "a root folder of that name: its allowed-looking line is still a hit" "$out" \
  "$b/limit-banner.py/inner.py:1:$CREDITS"
assert_contains "a root folder of that name: stderr says it is not a regular file" "$err" \
  "$b/limit-banner.py is not a regular file"
b=$(fresh "$T/root-link-dir/bin"); mkdir "$T/root-link-dir/elsewhere"
ln -s ../elsewhere "$b/limit-banner.py"
run_scan "$b"
assert_eq "a root limit-banner.py symlink to a folder (the tree grep skips it): exit 2" "$rc" 2

echo "== a read error is never clean =="
if [ "$CAN_DENY" -eq 1 ]; then
  b=$(fresh "$T/deny-sub/bin")
  printf 'echo hello\n' > "$b/ok.sh"
  mkdir "$b/sub"; printf "printf '/usage-credits'\n" > "$b/sub/hidden.sh"; chmod 000 "$b/sub"
  run_scan "$b"
  assert_eq "an unreadable subfolder: exit 2" "$rc" 2
  assert_eq "an unreadable subfolder: no hit claimed" "$out" ""
  assert_eq "an unreadable subfolder: one stderr line" "$(lines "$err")" 1
  assert_contains "the line names the tree grep" "$err" "tree grep over $b"
  assert_contains "the line carries grep's own reason" "$err" "Permission denied"
  mkdir "$b/sub2"; chmod 000 "$b/sub2"
  run_scan "$b"
  assert_eq "two unreadable subfolders: still one stderr line" "$(lines "$err")" 1
  assert_contains "and it names both" "$err" "$b/sub2"

  b=$(fresh "$T/deny-root/bin")
  printf '%s\n' "$CREDITS" > "$b/limit-banner.py"; chmod 000 "$b/limit-banner.py"
  run_scan "$b"
  assert_eq "an unreadable root limit-banner.py: exit 2" "$rc" 2
  assert_contains "the line names the root-file grep" "$err" "grep of $b/limit-banner.py"

  # The process can enter but not list the parent: bin itself is still read.
  p=$(fresh "$T/parent-x"); mkdir "$p/bin"; printf 'echo hello\n' > "$p/bin/ok.sh"
  chmod 100 "$p"
  run_scan "$p/bin"
  assert_eq "a parent it can enter but not list: exit 0" "$rc" 0
  chmod 000 "$p"
  run_scan "$p/bin"
  assert_eq "a parent it can neither list nor enter: exit 2" "$rc" 2
  chmod 755 "$p"
fi
run_scan "$T/no-such/bin"
assert_eq "a missing bin folder: exit 2" "$rc" 2
assert_eq "a missing bin folder: one stderr line" "$(lines "$err")" 1
b=$(fresh "$T/file-bin"); printf "printf '/usage-credits'\n" > "$b/bin"
run_scan "$b/bin"
assert_eq "a bin path that is a file, not a folder: exit 2" "$rc" 2
b=$(fresh "$T/dangle-root/bin"); ln -s nowhere "$b/limit-banner.py"
run_scan "$b"
assert_eq "a dangling root limit-banner.py symlink is a read error: exit 2" "$rc" 2
b=$(fresh "$T/loop-root/bin"); ln -s limit-banner.py "$b/limit-banner.py"
run_scan "$b"
assert_eq "a root limit-banner.py symlink loop is a read error: exit 2" "$rc" 2

echo "== a FIFO, socket or device never blocks the scan =="
# The root file is checked before it is opened: anything but a regular file,
# after following a symlink, is an error. The tree grep skips such entries.
b=$(fresh "$T/fifo-root/bin"); mkfifo "$b/limit-banner.py"
run_scan "$b"
assert_eq "a FIFO as the root file: exit 2, no hang" "$rc" 2
assert_eq "a FIFO as the root file: one stderr line" "$(lines "$err")" 1
assert_contains "a FIFO as the root file: it says why" "$err" "$b/limit-banner.py is not a regular file"
b=$(fresh "$T/fifo-link-root/bin"); mkfifo "$T/fifo-link-root/pipe"
ln -s ../pipe "$b/limit-banner.py"
run_scan "$b"
assert_eq "a symlink to a FIFO as the root file: exit 2, no hang" "$rc" 2
assert_eq "a symlink to a FIFO as the root file: one stderr line" "$(lines "$err")" 1
b=$(fresh "$T/dev-root/bin"); ln -s /dev/null "$b/limit-banner.py"
run_scan "$b"
assert_eq "a symlink to a device as the root file: exit 2" "$rc" 2
b=$(fresh "$T/fifo-sub/bin"); mkdir "$b/sub"; mkfifo "$b/sub/pipe" "$b/sub/limit-banner.py"
ln -s /dev/null "$b/sub/null"; printf "printf '/usage-credits'\n" > "$b/sub/hit.sh"
run_scan "$b"
assert_eq "FIFOs and a device link in a bin subfolder: exit 0, no hang" "$rc" 0
assert_eq "FIFOs and a device link in a bin subfolder: the real hit still printed" "$out" \
  "$b/sub/hit.sh:1:printf '/usage-credits'"
assert_eq "FIFOs and a device link in a bin subfolder: nothing on stderr" "$err" ""
# A socket needs a bind, which some sandboxes refuse; skip then, and say so.
sock() { python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$1" 2>/dev/null; }
b=$(fresh "$T/sock/bin")
if sock "$b/s.sock"; then
  run_scan "$b"
  assert_eq "a socket in the bin folder: exit 0, skipped" "$rc" 0
  assert_eq "a socket in the bin folder: nothing on stderr" "$err" ""
  b=$(fresh "$T/sock-root/bin"); sock "$b/limit-banner.py"
  run_scan "$b"
  assert_eq "a socket as the root file: exit 2" "$rc" 2
  assert_contains "a socket as the root file: it says why" "$err" "is not a regular file"
else
  echo "  SKIP the socket cases (cannot bind a Unix socket here)"
fi

echo "== how the bin folder is named =="
p=$(fresh "$T/links"); mkdir "$p/real"; printf "printf '/usage-credits'\n" > "$p/real/hit.sh"
ln -s real "$p/to-dir"; ln -s nowhere "$p/dangling"; ln -s loop "$p/loop"
run_scan "$p/to-dir"
assert_eq "a symlink to a folder: exit 0" "$rc" 0
assert_eq "a symlink to a folder: its hit, under the link's name" "$out" "$p/to-dir/hit.sh:1:printf '/usage-credits'"
run_scan "$p/to-dir/"
assert_eq "a trailing slash names the same folder" "$out" "$p/to-dir/hit.sh:1:printf '/usage-credits'"
run_scan "$p/dangling"
assert_eq "a dangling symlink as bin: exit 2" "$rc" 2
run_scan "$p/loop"
assert_eq "a symlink loop as bin: exit 2" "$rc" 2
# An unexpanded ~ is a literal folder name, which does not exist here.
# shellcheck disable=SC2088  # the ~ is meant to stay unexpanded
out=$(cd "$p" && bash "$SCAN" '~/autodev/bin' 2>/dev/null </dev/null); rc=$?
assert_eq "an unexpanded ~ path: exit 2" "$rc" 2
out=$(cd "$p" && bash "$SCAN" real 2>/dev/null </dev/null); rc=$?
assert_eq "a relative path: exit 0" "$rc" 0
assert_eq "a relative path: its hit" "$out" "real/hit.sh:1:printf '/usage-credits'"
# A glob that matches nothing reaches the scan as its own literal text.
run_scan "$(printf '%s' "$p"/no-match-*)"
assert_eq "a glob that matches nothing: exit 2" "$rc" 2
b=$(fresh "$T/a b'c\"d/bin"); printf "printf '/usage-credits'\n" > "$b/x y'z\".sh"
printf '%s\n%s\n' "$HINT" "$CREDITS" > "$b/limit-banner.py"
run_scan "$b"
assert_eq "spaces and quotes in names: exit 0" "$rc" 0
assert_eq "spaces and quotes in names: the one hit, whole" "$out" "$b/x y'z\".sh:1:printf '/usage-credits'"
out=$(bash "$SCAN" 2>&1 </dev/null); rc=$?
assert_eq "no argument: exit 1" "$rc" 1
assert_contains "no argument: it prints its usage" "$out" "usage: usage-credits-scan.sh"

echo "== ci.sh fails on a scan error and on a hit, and says which =="
# A copy of ci.sh beside its own bin folder, with one passing test, so only the
# scan can fail it.
ci_tree() { # prints the bin folder the copy of ci.sh scans
  local c; c=$(fresh "$T/ci")
  mkdir "$c/test" "$c/bin"
  cp "$SKILL_DIR/test/ci.sh" "$SCAN" "$c/test/"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$c/test/test-ok.sh"
  printf 'echo hello\n' > "$c/bin/ok.sh"
  printf '%s' "$c/bin"
}
run_ci() { ci_out=$(bash "$T/ci/test/ci.sh" 2>&1 </dev/null); ci_rc=$?; }
b=$(ci_tree)
run_ci
assert_eq "ci.sh on a clean bin passes" "$ci_rc" 0
assert_not_contains "and names no scan failure" "$ci_out" "FAIL"
printf "printf '/usage-credits'\n" > "$b/planted.sh"
run_ci
assert_eq "ci.sh on a planted hit fails" "$ci_rc" 1
assert_contains "and names the hit" "$ci_out" "names /usage-credits"
assert_not_contains "and not a scan error" "$ci_out" "did not finish"
if [ "$CAN_DENY" -eq 1 ]; then
  b=$(ci_tree)
  mkdir "$b/sub"; chmod 000 "$b/sub"
  run_ci
  assert_eq "ci.sh on an unreadable subfolder fails" "$ci_rc" 1
  assert_contains "and names the scan error" "$ci_out" "did not finish (exit 2;"
  assert_not_contains "and not a hit" "$ci_out" "names /usage-credits"
fi
rm -rf "$T/ci/bin"
run_ci
assert_eq "ci.sh with no bin folder fails" "$ci_rc" 1
assert_contains "and names the scan error" "$ci_out" "did not finish (exit 2;"

finish
