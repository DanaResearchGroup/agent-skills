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
bin=${1:?usage: usage-credits-scan.sh <autodev bin dir>}
bin=${bin%/}
root="$bin/limit-banner.py"
pattern='usage[-_ ]?credits'

# Every file but the root limit-banner.py, judged by grep's file-name field
# (-Z ends it with a NUL), never by the line text.
grep -rniEZ "$pattern" "$bin" |
  while IFS= read -r -d '' file && IFS= read -r rest; do
    [ "$file" = "$root" ] || printf '%s:%s\n' "$file" "$rest"
  done

# The root limit-banner.py, minus the two allowed lines.
hint=$(cat <<'EOF'
    re.compile(r"^/usage-credits to finish what you['’]re working on\.?$"),
EOF
)
credits=$(cat <<'EOF'
_CREDITS = r"Now using usage credits(?: · " + _GOAL + r")?"
EOF
)
[ -f "$root" ] && grep -niE "$pattern" "$root" |
  while IFS= read -r hit; do
    case "${hit#*:}" in
      "$hint"|"$credits") ;;
      *) printf '%s\n' "$hit" ;;
    esac
  done
exit 0
