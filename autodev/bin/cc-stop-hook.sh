#!/usr/bin/env bash
# Claude Code Stop hook: fires when an assistant turn fully completes.
# Marks the session idle and launches the (detached) auto-handoff watcher.
# Normally silent. Single exception: at threshold, when the watcher cannot drive
# this session, block once to request an in-session handoff (or human /compact).
# Active Stop continuations (including /goal) use the same 900-second cooldown
# and once-per-request compact notice, so crossing threshold mid-loop is covered.
# Second exception: a refused herdr pane with a pending request gets the gate's
# AskUserQuestion instruction instead of the prose fallback: once if no tool call
# gave it, once more if the turn ended without the question (cc-handoff-gate.sh --stop).
# Never two blocks one after the other (I-1485): the Stop that ends a turn which our
# own block continued is silent, whatever is pending. See own_block below.
input=$(cat)
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${AUTODEV_HOME:=$HOME/agents}"; export AUTODEV_HOME
STATE="$AUTODEV_HOME/state"
mkdir -p "$STATE" 2>/dev/null

# Multiplexer abstraction (herdr | tmux) for pane registration.
[ -f "$HERE/mux-lib.sh" ] && . "$HERE/mux-lib.sh"
# limit-lib.sh: whether a session's usage-limit wait is still active (a stale
# <sid>.limit-wait is ignored and removed). Without it, fall back to presence.
[ -f "$HERE/limit-lib.sh" ] && . "$HERE/limit-lib.sh"
command -v autodev_limit_wait_active >/dev/null 2>&1 ||
  autodev_limit_wait_active(){ [ -f "$1/$2.limit-wait" ]; }

sid=$(printf '%s' "$input" | jq -r '.session_id // empty')
tpath=$(printf '%s' "$input" | jq -r '.transcript_path // empty')
[ -z "$sid" ] && [ -n "$tpath" ] && sid=$(basename "$tpath" .jsonl)
case "$sid" in ""|*[!A-Za-z0-9._-]*|.|..) exit 0 ;; esac

printf '%s\n' "$(date +%s)" > "$STATE/$sid.idle" 2>/dev/null
# Redundant pane capture (Stop hook inherits CC's herdr/tmux env).
if command -v mux_register >/dev/null 2>&1; then
  mux_register "$sid"
elif [ -n "${TMUX_PANE:-}" ]; then
  printf '%s\n' "$TMUX_PANE" > "$STATE/$sid.tmux-pane" 2>/dev/null
fi

# This path works inside the background worker even when no terminal hosts it.
# Serialize with watcher cycles; re-read context, reachability, requests, and
# cooldown AFTER taking the lock so overlapping Stops cannot double-block.

# Refused herdr pane (<sid>.unreachable) with a pending request: the PreToolUse
# gate owns the user instruction (exit 3), an AskUserQuestion notice instead of
# the fallback's prose "type /compact". If no tool call gave the notice yet, this
# Stop gives it; if one did and the turn ended without the question, it is
# repeated once; otherwise the Stop is silent. Any other exit: fallback as before.
gate_stop() {
  gate_out=$(printf '%s' "$input" | bash "$HERE/cc-handoff-gate.sh" --stop 2>/dev/null)
  gate_rc=$?
}

# One line in the handoff log, the watcher's format.
fallback_log(){
  mkdir -p "$AUTODEV_HOME/logs" 2>/dev/null
  printf '%s [%s] %s\n' "$(date +'%Y.%m.%d %H.%M.%S')" "$sid" "$1" >> "$AUTODEV_HOME/logs/auto-handoff.log"
}

stop_fallback() (
  [ -f "$STATE/auto-handoff.armed" ] || return 1
  [ -f "$STATE/disable-auto-compact" ] && return 1
  autodev_limit_wait_active "$STATE" "$sid" && return 1
  [ -f "$HERE/lock-lib.sh" ] && . "$HERE/lock-lib.sh" || return 1
  [ -f "$HERE/threshold-lib.sh" ] && . "$HERE/threshold-lib.sh" || return 1
  local lock="$STATE/$sid.cycle.lock" busy_n=0 failed=0 now last=0 key="" kind f
  local pending=0 fresh_keys="" receipts="$STATE/$sid.fallback-request"
  autodev_lock_publish "$lock" "$$" || return 1
  trap 'autodev_lock_release_owned "$lock" "$$"' EXIT
  [ -f "$STATE/auto-handoff.armed" ] || return 1
  [ -f "$STATE/disable-auto-compact" ] && return 1
  autodev_limit_wait_active "$STATE" "$sid" && return 1
  [ "$STATE/$sid.compacted" -nt "$STATE/$sid.ctx" ] && return 1
  # Past the line: pct >= 35, or a Persona seat's token line (threshold-lib.sh).
  autodev_ctx_over "$STATE" "$sid" ge || {
    rm -f "$STATE/$sid.busy-deferrals" 2>/dev/null
    return 1
  }
  # why: the reason the watcher cannot drive this session, logged and put in
  # the block reason, so the seat knows why it is told to type /compact (I-1009).
  local why="" ureason=""
  if ! mux_session_reachable "$sid"; then
    failed=1
    ureason=$(head -n1 "$STATE/$sid.unreachable" 2>/dev/null | tr -d '\000-\037\177' | cut -c1-160)
    why="pane unreachable (${ureason:-${MUX_UNREACHABLE_KIND:-unknown}})"
  fi
  # A "screen presence unproved" flag is not trusted as it stands: re-check the
  # screen now (a clear, live composer drops it). One still standing counts as
  # a failure only while it is younger than one sweep interval, and then only
  # for the in-session /handoff fallback below, never for an instruction to the
  # human: an older one has outlived a sweep's own re-check, and a covered
  # screen is the sweep's to report (needs-owner.list, one Slack line).
  presence_only=0
  if grep -q '^screen presence unproved:' "$STATE/$sid.unreachable" 2>/dev/null; then
    command -v mux_presence_flag_recheck >/dev/null 2>&1 &&
      mux_presence_flag_recheck "$sid" >/dev/null 2>&1
    if [ -f "$STATE/$sid.unreachable" ] &&
       [ $(( $(date +%s) - $(date -r "$STATE/$sid.unreachable" +%s 2>/dev/null || echo 0) )) -lt "${AUTODEV_SWEEP_INTERVAL:-180}" ]; then
      [ "$failed" = 1 ] || presence_only=1
      failed=1
      [ -n "$why" ] || why="screen presence unproved (its composer is not proved on screen)"
    fi
  fi
  if [ -f "$STATE/$sid.busy-deferrals" ] &&
     ! [ "$STATE/$sid.compacted" -nt "$STATE/$sid.busy-deferrals" ]; then
    busy_n=$(cat "$STATE/$sid.busy-deferrals" 2>/dev/null)
  fi
  case "$busy_n" in ''|*[!0-9]*) busy_n=0 ;; esac
  [ "$failed" = 1 ] || [ "$busy_n" -ge 3 ] || return 1
  if [ "$busy_n" -ge 3 ]; then
    why="${why:+$why; }the pane was busy at $busy_n idle checks in a row"
  fi

  # Once a request exists, repeating /handoff would feed the pending-request
  # tool gate and /goal loop. One human instruction per request, independent of
  # the ordinary fallback cooldown; receipts prevent repeated continuation blocks.
  for kind in handoff-request compact-request; do
    f="$STATE/$sid.$kind"
    if [ -f "$f" ] && ! [ "$STATE/$sid.compacted" -nt "$f" ]; then
      pending=1
      key="$kind:$(date -r "$f" +%s%N 2>/dev/null)"
      if ! grep -qxF "$key" "$receipts" 2>/dev/null; then
        fresh_keys="$fresh_keys$key"$'\n'
      fi
    fi
  done
  if [ "$pending" = 1 ]; then
    # A covered screen alone never asks for /compact to be typed: the pane is
    # live and ours, the watcher retries it, and the sweep reports a cover.
    [ "$presence_only" = 1 ] && return 1
    # The reachability check above may have just refused the pane (a worker
    # with no herdr env registers nothing earlier): consult the gate again.
    gate_stop
    if [ "$gate_rc" = 3 ]; then
      [ -n "$gate_out" ] || return 1
      printf '%s\n' "$gate_out"
      return 0
    fi
    [ -n "$fresh_keys" ] || return 1
    # Keep receipts for earlier requests too: a superseding sibling marker
    # disappearing must not re-arm the notice for an already reported marker.
    { [ ! -f "$receipts" ] || cat "$receipts"; printf '%s' "$fresh_keys"; } > "$receipts.tmp.$$" &&
      mv "$receipts.tmp.$$" "$receipts" || return 1
    fallback_log "FALLBACK type /compact: $why"
    jq -nc --arg reason "type /compact — auto-handoff cannot drive this session: $why" \
      '{decision:"block",reason:$reason}'
    return 0
  fi

  now=$(date +%s)
  [ -f "$STATE/$sid.fallback-cooldown" ] && last=$(cat "$STATE/$sid.fallback-cooldown" 2>/dev/null)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ "$(( now - last ))" -ge 900 ] || return 1
  printf '%s\n' "$now" > "$STATE/$sid.fallback-cooldown.tmp.$$" &&
    mv "$STATE/$sid.fallback-cooldown.tmp.$$" "$STATE/$sid.fallback-cooldown" || return 1
  local hf="$AUTODEV_HOME/handoffs/handoff-$sid.md" command
  printf -v command '%q %q --compact-only --handoff %q' "$HERE/request-handoff.sh" "$sid" "$hf"
  fallback_log "FALLBACK in-session handoff: $why"
  jq -nc --arg reason "Auto-handoff cannot drive this session ($why). Run /handoff to write $hf, then run $command." \
    '{decision:"block",reason:$reason}'
)
# <sid>.stop-block: the last Stop of this session was blocked by this hook. Claude
# Code says in stop_hook_active that a Stop hook continued the turn, but not which
# one: a /goal loop has it true at every Stop. The file tells the two apart. It is
# written with each block and taken away by the next Stop, so it speaks only of the
# Stop just before. Then: active and the file there = our own block continued this
# turn, and a second block in a row is what Claude Code overrides; active without
# the file = another hook continued it, and the cooldown and the receipts decide as
# before; not active = a new turn of the user, which can be blocked again.
own_block="$STATE/$sid.stop-block"
own_chain=0
[ -f "$own_block" ] && [ "$(printf '%s' "$input" | jq -r '.stop_hook_active == true' 2>/dev/null)" = true ] && own_chain=1
rm -f "$own_block" 2>/dev/null
# Put the block on record and print it. It is printed without a record too: its
# receipt is written by now, so the instruction would never come again, and a second
# block in a row is the smaller harm.
emit_block(){ # $1 = the block's JSON
  if [ -d "$own_block" ] ||
     ! { printf '%s\n' "$(date +%s)" > "$own_block.tmp.$$" && mv -f "$own_block.tmp.$$" "$own_block"; } 2>/dev/null; then
    rm -f "$own_block.tmp.$$" 2>/dev/null
    fallback_log "WARN cannot write $own_block — this block is given with no record, so the next Stop can block again"
  fi
  printf '%s\n' "$1"
}
if [ "$own_chain" = 1 ]; then
  fallback_log "STOP silent: this hook's own block continued the turn; no second block in a row"
else
  gate_stop
  if [ "$gate_rc" = 3 ]; then
    [ -n "$gate_out" ] && emit_block "$gate_out" && exit 0
  elif fallback_out=$(stop_fallback) && emit_block "$fallback_out"; then exit 0; fi
fi

# Test seam shared with the Codex Stop hook; production launches normally.
[ "${AUTODEV_NO_WATCHERS:-0}" = 1 ] && exit 0

# Launch the watchers fully detached so they survive this hook returning and can
# poll for later turns. Each self-gates (threshold, lock, cooldown, arm).
#  - auto-handoff-watch: context-% threshold -> handoff/compact/reload.
#  - session-resume-watch (Phoenix): usage/session-limit banner -> wait for the
#    reset -> continue.
#  - cache-warm-watch: prompt-cache TTL -> countdown in the tab label. Turn end is
#    exactly when the cache starts ageing unobserved, because the status line
#    stops being rendered the moment CC goes idle.
setsid "$HERE/auto-handoff-watch.sh" "$sid" </dev/null >/dev/null 2>&1 &
setsid "$HERE/session-resume-watch.sh" "$sid" </dev/null >/dev/null 2>&1 &
setsid "$HERE/cache-warm-watch.sh" "$sid" "$tpath" </dev/null >/dev/null 2>&1 &
exit 0
