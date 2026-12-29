#!/usr/bin/env bash
# A Persona seat hands off at a fixed token count, not at 35%.
#
# A Persona is an always-on Claude seat working under ~/Persona/<name>/. On a
# 1M-token window 35% is 350k, far past the 200k a Persona seat must hand off at.
# threshold-lib.sh gives such a session a 200,000-token line (overridable by
# `compact_at_tokens` in <root>/<name>/PI/model.toml); every other session keeps
# the 35% line. This file pins:
#   - the token line itself (default, override, malformed/unreadable fallback),
#   - the status line recording tok=/win= between pct= and ts=, and the workdir,
#   - the watcher, the sweep and the Stop-hook fallback all applying it,
#   - the 35% rule surviving for a 200k-window seat and for a .ctx with no tok=,
#   - the token line (20% of 1M) firing before the cold-cache branch (25%),
#   - the busy-deferral re-check under the cycle lock seeing a reading that
#     moved while the watcher waited for the lock.

. "$(dirname "$0")/lib.sh"

SID=44444444-4444-4444-4444-444444444444
export SID
export AUTODEV_SETTLE=0 AUTODEV_POLL=1

LOGF() { echo "$AUTODEV_HOME/logs/auto-handoff.log"; }
log_contains()     { grep -qF -- "$2" "$(LOGF)" 2>/dev/null && _pass "$1" || _fail "$1" "log does not contain [$2]: $(cat "$(LOGF)" 2>/dev/null)"; }
log_not_contains() { grep -qF -- "$2" "$(LOGF)" 2>/dev/null && _fail "$1" "log unexpectedly contains [$2]: $(cat "$(LOGF)" 2>/dev/null)" || _pass "$1"; }

# A Persona root inside the sandbox; the real ~/Persona is never read.
persona_env() {
  export AUTODEV_PERSONA_ROOT="$SB/Persona"
  mkdir -p "$AUTODEV_PERSONA_ROOT/method/PI" "$SB/elsewhere"
}

# $1 = workdir (persona|other|<path>), $2 = pct, $3 = tok (or -), $4 = win (or -)
ctx_set() {
  local wd=$1
  case "$wd" in
    persona) wd="$AUTODEV_PERSONA_ROOT/method" ;;
    other) wd="$SB/elsewhere" ;;
  esac
  printf '%s\n' "$wd" > "$STATE/$SID.workdir"
  if [ "$3" = - ]; then
    printf 'pct=%s ts=%s\n' "$2" "$(date +%s)" > "$STATE/$SID.ctx"
  else
    printf 'pct=%s tok=%s win=%s ts=%s\n' "$2" "$3" "$4" "$(date +%s)" > "$STATE/$SID.ctx"
  fi
}

setup_watch() {
  sandbox_new; stub_mux; persona_env
  session_new "$SID" 0 "w1:p1"
  export MUX_LIVE_PANES="w1:p1" MUX_BUSY=0
}
setup_sweep() { setup_watch; stub_watcher; arm; }
run_watch() { bash "$BIN/auto-handoff-watch.sh" "$SID" >/dev/null 2>&1; }
sweep()     { bash "$BIN/auto-handoff-sweep.sh" >/dev/null 2>&1; }
line_for()  ( . "$BIN/threshold-lib.sh"; autodev_token_line "$1" )

echo "== threshold-lib.sh: the token line =="
sandbox_new; persona_env
P=$AUTODEV_PERSONA_ROOT
assert_eq "Persona seat, no model.toml: 200000 from code" "$(line_for "$P/method")" 200000
assert_eq "any depth under the Persona folder" "$(line_for "$P/method/aide/x y/z")" 200000
assert_eq "non-Persona session has no token line" "$(line_for "$SB/elsewhere")" ""
assert_eq "the Persona root itself is not a seat" "$(line_for "$P")" ""
assert_eq "a sibling folder sharing the prefix is not a seat" "$(line_for "${P}2/method")" ""
assert_eq "no working folder: no token line" "$(line_for "")" ""
printf 'model = "x"\ncompact_at_tokens = 300_000  # owner 2026-11-16\n' > "$P/method/PI/model.toml"
assert_eq "compact_at_tokens overrides the default" "$(line_for "$P/method")" 300000
for bad in '"abc"' '0' '-5' '"300000"' '' '1e6' '99999999999999'; do
  printf 'compact_at_tokens = %s\n' "$bad" > "$P/method/PI/model.toml"
  assert_eq "malformed compact_at_tokens [$bad] falls back to 200000" "$(line_for "$P/method")" 200000
done
printf '[other]\ncompact_at_tokens = 300000\n' > "$P/method/PI/model.toml"
assert_eq "a key inside a [table] is not the top-level setting" "$(line_for "$P/method")" 200000
printf 'compact_at_tokens = 300000\n' > "$P/method/PI/model.toml"
chmod 000 "$P/method/PI/model.toml"
if [ -r "$P/method/PI/model.toml" ]; then
  _pass "unreadable model.toml (skipped: running as a user who can read mode 000)"
else
  assert_eq "unreadable model.toml falls back to 200000" "$(line_for "$P/method")" 200000
fi
chmod 600 "$P/method/PI/model.toml"
sandbox_rm

echo "== cc-statusline.sh records tokens, window and working folder =="
sandbox_new; persona_env
render() { printf '%s' "$1" | bash "$BIN/cc-statusline.sh" >/dev/null 2>&1; }
render "$(jq -nc --arg sid "$SID" --arg wd "$AUTODEV_PERSONA_ROOT/method" \
  '{session_id:$sid,context_window:{used_percentage:20,total_input_tokens:9999999,context_window_size:1000000,
    current_usage:{input_tokens:1000,cache_creation_input_tokens:9000,cache_read_input_tokens:190000}},
    workspace:{project_dir:$wd,current_dir:"/somewhere/else"}}')"
ctx=$(cat "$STATE/$SID.ctx")
assert_line_start "pct= stays first and unchanged" "$ctx" "pct=20 tok=200000 win=1000000 ts="
assert_contains "token count is current_usage, not cumulative total_input_tokens" "$ctx" " tok=200000 "
case "$ctx" in *' ts='[0-9]*) ts_tail=${ctx##* ts=} ;; *) ts_tail="" ;; esac
case "$ts_tail" in ''|*[!0-9]*) _fail "ts= stays the last field" "$ctx" ;; *) _pass "ts= stays the last field" ;; esac
assert_eq "working folder is the session's project_dir" "$(cat "$STATE/$SID.workdir")" "$AUTODEV_PERSONA_ROOT/method"
render "$(jq -nc --arg sid "$SID" '{session_id:$sid,context_window:{used_percentage:20.5,context_window_size:1000000}}')"
assert_line_start "no current_usage: tok from used_percentage x size" "$(cat "$STATE/$SID.ctx")" "pct=20.5 tok=205000 win=1000000 ts="
render "$(jq -nc --arg sid "$SID" '{session_id:$sid,context_window:{used_percentage:20}}')"
assert_not_contains "no window size: no tok= field" "$(cat "$STATE/$SID.ctx")" "tok="
sandbox_rm

echo "== auto-handoff-watch.sh: the gate test =="
# GATE: a Persona seat at 200,000 tokens of a 1M window hands off.
setup_watch
ctx_set persona 20 200000 1000000
run_watch
log_contains "Persona seat at 200k of 1M triggers a handoff" "TRIGGER (threshold)"
sandbox_rm

# GATE: the same reading in an ordinary session does not.
setup_watch
ctx_set other 20 200000 1000000
run_watch
log_not_contains "non-Persona session at 200k of 1M does not hand off" "TRIGGER"
sandbox_rm

setup_watch
ctx_set persona 19.99 199999 1000000
run_watch
log_not_contains "Persona seat one token below the line does not hand off" "TRIGGER"
sandbox_rm

setup_watch
printf 'compact_at_tokens = 300000\n' > "$AUTODEV_PERSONA_ROOT/method/PI/model.toml"
ctx_set persona 25 250000 1000000
run_watch
log_not_contains "compact_at_tokens = 300000 holds a seat at 250k" "TRIGGER"
sandbox_rm

echo "== auto-handoff-watch.sh: where the 35% rule still governs =="
# A 200k-window Persona seat: the window is not larger than the line, so 35%.
setup_watch
ctx_set persona 34 68000 200000
run_watch
log_not_contains "200k-window Persona seat at 34% keeps waiting for 35%" "TRIGGER"
sandbox_rm
setup_watch
ctx_set persona 36 72000 200000
run_watch
log_contains "200k-window Persona seat past 35% hands off by percent" "TRIGGER (threshold)"
sandbox_rm

# A .ctx with no tok= (older status line, Codex hook) falls back to percent.
setup_watch
ctx_set persona 20 - -
run_watch
log_not_contains "Persona .ctx without tok= at 20% does not hand off" "TRIGGER"
sandbox_rm
setup_watch
ctx_set persona 40 - -
run_watch
log_contains "Persona .ctx without tok= past 35% hands off by percent" "TRIGGER (threshold)"
sandbox_rm

echo "== the token line comes before the cold-cache branch =="
# COLD_MIN stays 25. On a 1M window the 200k line is 20%, so a Persona seat
# hands off on the token line while the cold branch still cannot fire.
setup_watch
ctx_set persona 20 200000 1000000
printf '%s\n' "$(( $(date +%s) - 900 ))" > "$STATE/$SID.idle"
run_watch
log_contains "idle Persona seat at 20% fires on the token line" "TRIGGER (threshold)"
log_not_contains "not on the cold-cache branch" "TRIGGER (cold-cache)"
sandbox_rm

echo "== auto-handoff-sweep.sh: a parked seat =="
setup_sweep
ctx_set persona 20 200000 1000000
sweep
assert_launched "parked Persona seat past its token line is driven" "$SID"
sandbox_rm
setup_sweep
ctx_set other 20 200000 1000000
sweep
assert_not_launched "parked non-Persona session at 200k of 1M is left alone" "$SID"
sandbox_rm
setup_sweep
ctx_set persona 20 200000 1000000
: > "$STATE/disable-auto-compact"
sweep
assert_not_launched "the kill switch still beats the token line" "$SID"
sandbox_rm

echo "== cc-stop-hook.sh: the in-session fallback =="
stop_out() {
  jq -nc --arg sid "$SID" '{session_id:$sid,hook_event_name:"Stop",stop_hook_active:false}' |
    AUTODEV_NO_WATCHERS=1 bash "$BIN/cc-stop-hook.sh"
}
setup_watch; arm
export MUX_LIVE_PANES=""          # the watcher cannot reach this pane
ctx_set persona 20 200000 1000000
out=$(stop_out)
assert_contains "unreachable Persona seat at 200k is told to hand off" "$out" '"decision":"block"'
sandbox_rm
setup_watch; arm
export MUX_LIVE_PANES=""
ctx_set other 20 200000 1000000
out=$(stop_out)
assert_eq "unreachable non-Persona session at 200k of 1M is not blocked" "$out" ""
sandbox_rm

echo "== busy deferrals: the below-line check is repeated under the cycle lock =="
# Wrap the lock so that publishing it moves the reading past the line, as a
# status-line write landing while the watcher waits for the lock would.
lock_flip_shim() {
  cat >> "$BIN/lock-lib.sh" <<'SHIM'
eval "orig_$(declare -f autodev_lock_publish)"
autodev_lock_publish() {
  if [ -f "$SB/flip-on-lock" ]; then
    rm -f "$SB/flip-on-lock"
    printf 'pct=25 tok=250000 win=1000000 ts=1\n' > "$STATE/$SID.ctx"
  fi
  orig_autodev_lock_publish "$@"
}
SHIM
}
setup_watch
lock_flip_shim
export MUX_LIVE_PANES=""          # stop before any cycle: only the deferral clear runs
ctx_set persona 15 150000 1000000
printf '2\n' > "$STATE/$SID.busy-deferrals"
run_watch
assert_no_file "control: below the token line clears busy deferrals" "$STATE/$SID.busy-deferrals"
sandbox_rm
setup_watch
lock_flip_shim
export MUX_LIVE_PANES=""
ctx_set persona 15 150000 1000000
printf '2\n' > "$STATE/$SID.busy-deferrals"
: > "$SB/flip-on-lock"
run_watch
assert_no_file "the shim fired while the lock was taken" "$SB/flip-on-lock"
assert_file "reading past the line under the lock keeps busy deferrals" "$STATE/$SID.busy-deferrals"
sandbox_rm

echo "== a Persona session that works in a repository: the lane registry names it (I-1485) =="
# Two seats work from a repository, not from the Persona root, so they ran to 35% of 1M.
# The lane registry's record persona.<name>.json holds the session id of such a seat.
OTHER=55555555-5555-5555-5555-555555555555
MK=zebracorn   # stands in each record below; it must reach no output
REG() { echo "$AUTODEV_HOME/lane/registry"; }
rec() { # $1 = persona name, $2 = session id
  mkdir -p "$(REG)"
  jq -n --arg s "$2" --arg m "$MK" '{v: 1, pane: "w1:p1", session: $s, note: $m}' > "$(REG)/persona.$1.json"
}
reading() { # $1 = session, $2 = working folder, $3 = pct, $4 = tok, $5 = win
  printf '%s\n' "$2" > "$STATE/$1.workdir"
  printf 'pct=%s tok=%s win=%s ts=1\n' "$3" "$4" "$5" > "$STATE/$1.ctx"
}
# "<exit code> <rule> <line>" of a session's reading; what is said on stderr goes to $SB/err.
# shellcheck disable=SC1090,SC2154  # the library under test, or its mutant; it sets ctx_*
over() ( . "${LIB:-$BIN/threshold-lib.sh}"; autodev_ctx_over "$STATE" "$1" gt 2>> "$SB/err"
         echo "$? $ctx_rule $ctx_line" )
# What the four functions say of session $1 in folder $2.
# shellcheck disable=SC1090  # the same
answers() ( . "${LIB:-$BIN/threshold-lib.sh}"
  echo "$(autodev_persona_name "$2" "$1")|$(autodev_token_line "$2" "$1")|$(
    autodev_persona_seat "$STATE" "$1" && echo seat)|$(autodev_ctx_lines "$STATE" "$1")" )
sandbox_new; persona_env; : > "$SB/err"
REPO="$SB/elsewhere"
rec archive "$SID"; rec method "44444444-0000-0000-0000-000000000000"
reading "$SID" "$REPO" 20 200000 1000000
assert_eq "a recorded session outside the Persona root: over at 200000 tokens" "$(over "$SID")" "0 tokens 200000"
reading "$SID" "$REPO" 19.99 199999 1000000
assert_eq "a recorded session outside the Persona root: below at 199999" "$(over "$SID")" "1 tokens 200000"
assert_eq "the four functions agree on a recorded session" "$(answers "$SID" "$REPO")" \
  "archive|200000|seat|200000 35"
reading "$OTHER" "$REPO" 34 340000 1000000
assert_eq "a second session in the same folder keeps 35%: below at 34%" "$(over "$OTHER")" "1 percent 35"
reading "$OTHER" "$REPO" 36 360000 1000000
assert_eq "a second session in the same folder keeps 35%: over at 36%" "$(over "$OTHER")" "0 percent 35"
assert_eq "the four functions agree on the second session" "$(answers "$OTHER" "$REPO")" "|||- 35"
reading "$SID" "$REPO" 34 68000 200000
assert_eq "a recorded session with a window of 200k keeps the percent line" "$(over "$SID")" "1 percent 35"
reading "$SID" "$REPO" 36 72000 200000
assert_eq "a recorded session with a window of 200k: over by percent" "$(over "$SID")" "0 percent 35"
mkdir -p "$AUTODEV_PERSONA_ROOT/archive/PI"
printf 'compact_at_tokens = 300000\n' > "$AUTODEV_PERSONA_ROOT/archive/PI/model.toml"
reading "$SID" "$REPO" 25 250000 1000000
assert_eq "compact_at_tokens of the recorded name overrides" "$(over "$SID")" "1 tokens 300000"
reading "$SID" "$AUTODEV_PERSONA_ROOT/method" 20 200000 1000000
assert_eq "the folder rule stays first: the folder's name, not the record's" \
  "$(answers "$SID" "$AUTODEV_PERSONA_ROOT/method")" "method|200000|seat|200000 35"
rm "$STATE/$SID.workdir"
assert_eq "a recorded session with no working folder on file" "$(over "$SID")" "1 tokens 300000"
rm "$AUTODEV_PERSONA_ROOT/archive/PI/model.toml"

# Each record that does not name this session, as today: the percent line.
rec archive "$OTHER"
reading "$SID" "$REPO" 20 200000 1000000
assert_eq "a record of an old session" "$(over "$SID")" "1 percent 35"
bad() { # $1 = name; the record is made
  assert_eq "$1: as with no record" "$(over "$SID")" "1 percent 35"
  assert_eq "$1: the four functions agree" "$(answers "$SID" "$REPO" 2>> "$SB/err")" "|||- 35"
}
R="$(REG)/persona.archive.json"
text() { printf '%s' "$2" > "$R"; bad "$1"; }
rm "$R"; bad "no record"
text "an empty record" ""
text "a record cut short" "{\"note\": \"$MK\", \"session\": \"$SID\""
text "a record with a second document" "{\"session\": \"$SID\"} {\"note\": \"$MK\"}"
text "a record that is a list" "[\"$SID\"]"
text "a record that is a string" "\"$SID\""
text "the id under another key" "{\"session\": \"$OTHER\", \"note\": \"$SID\"}"
text "the id deeper in the record" "{\"session\": null, \"owner\": {\"session\": \"$SID\"}}"
text "a longer id that holds this one" "{\"session\": \"$SID-2\", \"note\": \"$MK\"}"
text "the id in a list" "{\"session\": [\"$SID\"]}"
printf '{"session": "%s"}\0' "$SID" > "$R"; bad "a record with a NUL at its end"
rec archive "$SID"; mv "$R" "$SB/good.json"
ln -s "$SB/good.json" "$R"; bad "a symbolic link to a good record"; rm "$R"
mkdir "$R"; bad "a folder in the record's place"; rmdir "$R"
cp "$SB/good.json" "$(REG)/persona...json"; bad "a name that is a path"; rm "$(REG)/persona...json"
cp "$SB/good.json" "$(REG)/owned.archive.json"; bad "a record of another kind"; rm "$(REG)/owned.archive.json"
cp "$SB/good.json" "$R"; chmod 000 "$R"
if [ -r "$R" ]; then
  _pass "an unreadable record (skipped: running as a user who can read mode 000)"
else
  bad "an unreadable record"
fi
chmod 600 "$R"
assert_eq "control: the same record, readable" "$(over "$SID")" "0 tokens 200000"
printf '{"session": "%s", ' "$SID" > "$(REG)/persona.aa.json"
assert_eq "a bad record before a good one" "$(over "$SID")" "0 tokens 200000"
rm "$(REG)/persona.aa.json"
assert_eq "no record says a word on stderr" "$(cat "$SB/err")" ""

# One pass over the records, and no process for each: jq runs once at most.
mkdir -p "$SB/fakebin"; REAL_JQ=$(command -v jq)
# shellcheck disable=SC2016  # $SB and $@ are for the fake jq to expand
printf '#!/usr/bin/env bash\necho x >> "$SB/jq-runs"\nexec "%s" "$@"\n' "$REAL_JQ" > "$SB/fakebin/jq"
chmod +x "$SB/fakebin/jq"
for i in $(seq 12); do rec "seat$i" "66666666-0000-0000-0000-0000000000$((i + 10))"; done
runs() { : > "$SB/jq-runs"; ( PATH="$SB/fakebin:$PATH"; over "$1" ) > /dev/null; grep -c x "$SB/jq-runs"; }
assert_eq "14 records, a recorded session: jq runs once" "$(runs "$SID")" 1
assert_eq "14 records, another session: jq does not run" "$(runs "$OTHER")" 0

# Mutant: any session in the folder of a recorded seat counts.
LIB="$SB/mutant.sh"
cat > "$SB/any-session" <<'MUTANT'
  local s
  for s in "$STATE"/*.workdir; do
    [ -z "$_ap" ] && [ "$(head -n1 "$s")" = "$1" ] || continue
    s=${s##*/}; _autodev_recorded_persona "${s%.workdir}"
  done
MUTANT
sed -e "/|| _autodev_recorded_persona /{r $SB/any-session" -e 'd;}' "$BIN/threshold-lib.sh" > "$LIB"
! cmp -s "$LIB" "$BIN/threshold-lib.sh" || _fail "the mutant's patch did not apply" ""
reading "$OTHER" "$REPO" 20 200000 1000000
assert_eq "mutant, any session in a recorded seat's folder: the second session is over" \
  "$(over "$OTHER")" "0 tokens 200000"
unset LIB
assert_eq "control: without the mutant it is not" "$(over "$OTHER")" "1 percent 35"
sandbox_rm

# Through the watcher, and what it writes to its log.
setup_watch; rec archive "$SID"
ctx_set other 20 200000 1000000
run_watch
log_contains "watcher: a recorded seat in a repository hands off at 200k of 1M" "TRIGGER (threshold)"
log_not_contains "watcher: no content of the record in the log" "$MK"
log_not_contains "watcher: no name of the record in the log" "archive"
sandbox_rm
setup_watch; rec archive "$OTHER"
ctx_set other 20 200000 1000000
run_watch
log_not_contains "watcher: a session that the record does not name is left alone" "TRIGGER"
sandbox_rm

finish
