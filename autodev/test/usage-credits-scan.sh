#!/usr/bin/env bash
# Owner order 2026-11-17: nothing under autodev/bin ever sends /usage-credits.
# Prints every line under the bin directory ($1) that names it, minus the
# allowed lines; empty output means clean. ci.sh and test-limit-resume.sh both
# call this, so the allowlist lives in one place.
#
# Allowed: two lines of the root file <bin>/limit-banner.py, each only when the
# whole line equals its text below, byte for byte:
# - the pattern for the limit banner's own hint line;
# - the _CREDITS definition (Methods 875), for the status-row credits notice
#   (I-1061).
# Both are read off the screen, never sent. Any other hit is a failure: extra
# text before or after an allowed line, and a limit-banner.py anywhere but the
# root of bin/, are scanned like any other line and file.
#
# Fails closed (I-1069): a grep that cannot read a file or folder prints nothing
# to stdout, so empty output alone would read an error as "clean". Each grep's
# own exit status is kept; 0 (hits) and 1 (no hit) are fine, anything else makes
# the scan exit 2 after one stderr line per failed grep, naming it and carrying
# grep's own reason. A missing or unreadable bin folder is such an error; a
# missing root limit-banner.py is not (the file is optional). Callers must fail
# on a non-zero exit as well as on any output.
#
# Never blocks: a FIFO with no writer would hang a read for ever, so the root
# file is checked before it is opened, and both greps skip FIFOs, sockets and
# devices (-D skip) rather than read them.
bin=${1:?usage: usage-credits-scan.sh <autodev bin dir>}
bin=${bin%/}
root="$bin/limit-banner.py"
pattern='usage[-_ ]?credits'
status=0
me=usage-credits-scan

# A missing or unreachable path, or a file, is not a bin folder.
if [ ! -d "$bin" ]; then
  printf '%s: %s is missing, unreachable or not a folder, so the scan is not clean\n' "$me" "$bin" >&2
  exit 2
fi
errf=$(mktemp "${TMPDIR:-/tmp}/$me.XXXXXX") || {
  printf '%s: cannot make a temp file, so the scan is not clean\n' "$me" >&2
  exit 2
}
trap 'rm -f "$errf"' EXIT
# check <which grep> <its exit status>: one stderr line, grep's messages folded in.
check() {
  [ "$2" -le 1 ] && return 0
  local why
  why=$(tr '\n' ' ' <"$errf")
  printf '%s: the %s exited %s, so the scan is not clean: %s\n' \
    "$me" "$1" "$2" "${why% }" >&2
  status=2
}

# Every file but the root limit-banner.py, judged by grep's file-name field
# (-Z ends it with a NUL), never by the line text.
# -r follows no symlink below $bin; -D skip passes over FIFOs, sockets and
# devices in the tree without opening them.
grep -rniEZ -D skip "$pattern" "$bin" 2>"$errf" |
  while IFS= read -r -d '' file && IFS= read -r rest; do
    [ "$file" = "$root" ] || printf '%s:%s\n' "$file" "$rest"
  done
check "tree grep over $bin" "${PIPESTATUS[0]}"

# The root limit-banner.py, minus the two allowed lines.
hint=$(cat <<'EOF'
    re.compile(r"^/usage-credits to finish what you['’]re working on\.?$"),
EOF
)
credits=$(cat <<'EOF'
_CREDITS = r"Now using usage credits(?: · " + _GOAL + r")?"
EOF
)
# Absent is allowed. Anything else that is not a regular file once a symlink is
# followed (a dangling or looped link, a folder, a FIFO, a socket, a device) is
# an error, reported without opening it. The tree grep has still scanned a real
# folder of that name.
if { [ -L "$root" ] || [ -e "$root" ]; } && [ ! -f "$root" ]; then
  printf '%s: %s is not a regular file (a broken link, folder, FIFO, socket or device), so the scan is not clean\n' \
    "$me" "$root" >&2
  status=2
elif [ -f "$root" ]; then
  # -D skip: should the file turn into a FIFO after the check, skip it, never block.
  grep -niE -D skip "$pattern" "$root" 2>"$errf" |
    while IFS= read -r hit; do
      case "${hit#*:}" in
        "$hint"|"$credits") ;;
        *) printf '%s\n' "$hit" ;;
      esac
    done
  check "grep of $root" "${PIPESTATUS[0]}"
fi
exit "$status"
