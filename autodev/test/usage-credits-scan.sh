#!/usr/bin/env bash
# Owner order 2026-11-17: nothing under autodev/bin ever sends /usage-credits.
# Prints every line under the bin directory ($1) that names it, minus the
# allowed lines; empty output means clean. ci.sh and test-limit-resume.sh both
# call this, so the allowlist lives in one place.
#
# Allowed, in limit-banner.py only, each matched by its own shape:
# - the pattern for the limit banner's own hint line;
# - the _CREDITS definition, by name (Methods 875), for the status-row credits
#   notice (I-1061). No exemption matches the notice's words alone.
# Both are read off the screen, never sent. Any other hit is a failure.
bin=${1:?usage: usage-credits-scan.sh <autodev bin dir>}
grep -rniE 'usage[-_ ]?credits' "$bin" | grep -vF "limit-banner.py:"
grep -niE 'usage[-_ ]?credits' "$bin/limit-banner.py" |
  grep -vF 're.compile(r"^/usage-credits to finish what you' |
  grep -vE '^[0-9]+:_CREDITS = r"Now using usage credits'
exit 0
