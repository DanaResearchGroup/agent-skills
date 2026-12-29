#!/usr/bin/env bash
# Auto-handoff watcher. Launched (detached) by the Stop hook once per turn.
# Conservative + reversible by design:
#   - Global kill switch:  ~/agents/state/disable-auto-compact   (present => off)
#   - Arming:              ~/agents/state/auto-handoff.armed      (absent  => dry-run)
#   - Per-session pane:    ~/agents/state/<sid>.{herdr,tmux}-pane (required to act)
#   - Cycle lock + cooldown prevent recursion / double-sends.
#   - IDLE GATE: never send keys into a busy agent (which would queue them instead of
#     running the command). Confirms the pane is at an idle prompt first.
#   - Every decision and action is logged to ~/agents/logs/auto-handoff.log
#
# Sequence when triggered (armed, idle): handoff skill -> wait idle -> /compact -> wait
# compaction -> "read <handoff> and continue execution" at once -> (tmux only, after
# that turn) /rename <session name> (re-assert the display name, which compaction can
# reset). A pane that goes busy before /compact turns the cycle compact-only instead
# of aborting it (I-1009).
# A .compact-request marker triggers a COMPACT-ONLY variant: the handoff step is
# skipped (a handoff is already written) and the cycle starts at /compact.
# Triggers: context past its line (threshold-lib.sh: pct > 35, or a Persona
# seat's token line) | pct > COLD_MIN and idle >= CACHE_TTL (cold-cache) |
# .handoff-request (full cycle) | .compact-request (compact-only).
sid="$1"
[ -n "$sid" ] || exit 0
# sid is used to build state-file paths (incl. `rm -rf` of the cycle lock), so
# reject anything that could escape $STATE via path traversal before any such use.
case "$sid" in */*|*..*) exit 0 ;; esac

: "${AUTODEV_HOME:=$HOME/agents}"; export AUTODEV_HOME
STATE="$AUTODEV_HOME/state"
LOGDIR="$AUTODEV_HOME/logs"
LOG="$LOGDIR/auto-handoff.log"
mkdir -p "$STATE" "$LOGDIR" 2>/dev/null

# Multiplexer abstraction (herdr | tmux). Provides mux_init/mux_pane_live/
# mux_busy/mux_send_line/mux_session_name. Absent => watcher safely no-ops.
_HERE="$(cd "$(dirname "$0")" && pwd)"
[ -f "$_HERE/lock-lib.sh" ] && . "$_HERE/lock-lib.sh" || exit 0
[ -f "$_HERE/mux-lib.sh" ] && . "$_HERE/mux-lib.sh"
# Every line this watcher types is one it owes the seat (the reload, /handoff,
# /compact). A scrolled herdr pane alone does not refuse them: an unfocused one
# whose live bottom reads clear and quiet twice still takes them (I-1023).
# Set after sourcing mux-lib.sh (which drops any inherited copy) and never
# exported: no child of this watcher inherits the opt-in.
# shellcheck disable=SC2034  # read by mux-lib.sh
MUX_SCROLLED_OK=1
[ -f "$_HERE/request-lib.sh" ] && . "$_HERE/request-lib.sh"
[ -f "$_HERE/threshold-lib.sh" ] && . "$_HERE/threshold-lib.sh" || exit 0
# limit-lib.sh: whether a session's usage-limit wait is still active (a stale
# <sid>.limit-wait is ignored and removed). Without it, fall back to presence.
[ -f "$_HERE/limit-lib.sh" ] && . "$_HERE/limit-lib.sh"
command -v autodev_limit_wait_active >/dev/null 2>&1 ||
  autodev_limit_wait_active(){ [ -f "$1/$2.limit-wait" ]; }
# Never let a missing lib make every request look stale: fall back to "exists".
command -v request_valid >/dev/null 2>&1 || request_valid(){ [ -f "${5:-$1/$3.$4}" ]; }
command -v remove_stale_request >/dev/null 2>&1 || remove_stale_request(){ return 1; }
# The reload line lives in request-lib.sh, beside the code that reads it back,
# and so do the reader and the remover of a session's own pointer. Without it the
# watcher has no line to type after a compaction, so it exits; it logs which
# functions are missing first, since a new watcher beside an old
# request-lib.sh otherwise stops every handoff with no trace.
_missing=""
for _f in reload_line_for reload_line_none pointer_handoff drop_spent_pointer; do
  command -v "$_f" >/dev/null 2>&1 || _missing="$_missing $_f"
done
if [ -n "$_missing" ]; then
  printf '%s [%s] %s\n' "$(date +'%Y.%m.%d %H.%M.%S')" "$sid" \
    "ERROR request-lib.sh lacks${_missing} (missing or older lib beside this watcher) — exiting without acting" \
    >> "$LOG" 2>/dev/null
  exit 0
fi
unset _missing _f

# The handoff line (35%, or a Persona seat's token line) lives in threshold-lib.sh.
# Opportunistic "compact while the cache is already cold" trigger. Compaction
# always pays a full prompt-prefix rewrite; whether that rewrite is expensive
# depends entirely on WHEN it happens. Compact while the cache is warm and you
# discard a live prefix and pay to rewrite the new one. Compact after the cache
# has already expired and the next turn owed a full rewrite of the WHOLE
# context anyway — compacting first makes the rewrite it owes a rewrite of the
# small compacted context instead of the large one, and the saving is the
# difference between those two sizes. Measured across 4,625 transcripts:
# writes following a gap of 5-60 minutes are 18.5% of all cache-write volume,
# $7,409 — and they are rewrites of full-size contexts. The 5-minute ephemeral
# TTL is what makes 300s the threshold below.
COLD_MIN=25          # only contexts big enough for the saved rewrite to be worth a cycle
CACHE_TTL=300        # the 5m ephemeral prompt-cache TTL
# Wait timings are env-overridable so the tests can drive a whole cycle in
# seconds. COOLDOWN, COLD_MIN and CACHE_TTL deliberately are NOT —
# auto-handoff-sweep.sh hard-codes the same values, and a divergence between
# the two would be silent. The handoff line itself is shared through
# threshold-lib.sh, so it cannot diverge.
SETTLE=${AUTODEV_SETTLE:-2}              # settle before the first idle check
POLL=${AUTODEV_POLL:-3}                  # poll interval while waiting
PRECHECK=${AUTODEV_PRECHECK:-45}         # max seconds to wait for an idle window before deferring
WAIT_IDLE=${AUTODEV_WAIT_IDLE:-420}      # max seconds to wait for the /handoff turn to finish
# Max seconds to wait for the compaction to complete. A large context can take
# longer than 5 minutes to compact; a wait that ends first leaves <sid>.reload-owed
# (I-1201), so the reload still goes in first once the compaction ends.
WAIT_COMPACT=${AUTODEV_WAIT_COMPACT:-900}
COMPACT_IDLE_WAIT=${AUTODEV_COMPACT_IDLE_WAIT:-60} # max seconds to wait for idle before /compact
# The compaction stamp is polled this fast, so the reload line follows /compact
# with no gap another sender's line could fill first (I-1009).
COMPACT_POLL=${AUTODEV_COMPACT_POLL:-0.2}
# The post-compaction redraw retry (I-1090). The pane redraws after /compact
# (the status row drops to the compacted size), and the send guard reads that
# change between its two reads as a key pressed (why=changed). A refusal of
# that one kind, within RELOAD_REDRAW_WINDOW seconds of the compaction, is
# retried in this cycle: up to RELOAD_REDRAW_TRIES tries, RELOAD_REDRAW_GAP
# seconds apart, and no retry's keys land more than RELOAD_REDRAW_SPAN seconds
# after the refusal. A try sends only once the pane has settled: herdr reports
# it idle (or done, the same state unseen) and two screen reads
# RELOAD_SETTLE_GAP seconds apart match. Each send still runs the whole guard,
# whose quiet wait (RELOAD_SEND_WAIT: MUX_QUIET_S, plus the 1 s staged-text
# settle that only tmux spends) comes before the keys. So a try starts only
# when GAP + SETTLE_GAP + SEND_WAIT still fit before the deadline, and sends
# only when SEND_WAIT still does. Those estimates count only the sleeps, so the
# guard also takes the deadline (MUX_SEND_DEADLINE) and refuses after its
# quiet wait, just before the keys, once it has passed. Past the limit the
# reload is left to the sweep, as before. These knobs feed shell arithmetic, where a bad value
# aborts the whole watcher mid-cycle, so each is read as whole seconds: a
# decimal is cut to its integer part, anything else takes the default.
_whole(){ # $1 = value, $2 = default
  case "${1%%.*}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "${1%%.*}" ;; esac
}
RELOAD_REDRAW_WINDOW=$(_whole "${AUTODEV_RELOAD_REDRAW_WINDOW:-}" 120)
RELOAD_REDRAW_TRIES=$(_whole "${AUTODEV_RELOAD_REDRAW_TRIES:-}" 6)
RELOAD_REDRAW_SPAN=$(_whole "${AUTODEV_RELOAD_REDRAW_SPAN:-}" 60)
RELOAD_REDRAW_GAP=$(_whole "${AUTODEV_RELOAD_REDRAW_GAP:-}" 10)
RELOAD_SETTLE_GAP=$(_whole "${AUTODEV_RELOAD_SETTLE_GAP:-}" 3)
RELOAD_SEND_WAIT=$(_whole "${AUTODEV_RELOAD_SEND_WAIT:-}" $(( ${MUX_QUIET_S:-30} + ${MUX_STAGE_SETTLE_S:-1} )))
COOLDOWN=900        # suppress re-trigger after a cycle (success OR abort)
HEARTBEAT_EVERY=600 # emit at most one HEARTBEAT log line per this many seconds
# (requests never expire by age — see request-lib.sh for when one is stale)

log(){ printf '%s [%s] %s\n' "$(date +'%Y.%m.%d %H.%M.%S')" "$sid" "$*" >> "$LOG"; }

# This session's own handoff pointer: the only pointer this watcher ever reads.
per="$AUTODEV_HOME/handoffs/.latest.$sid"

prepare_reload_line(){
  local hf
  if hf=$(pointer_handoff "$per"); then
    pending_reload_line=$(reload_line_for "$hf")
    reload_has_handoff=1
  else
    pending_reload_line=$(reload_line_none "$AUTODEV_HOME/handoffs")
    reload_has_handoff=0
  fi
}

# <sid>.last-abort: "<epoch> <why>", the latest reason a cycle stopped short of
# its compaction (an abort or a deferral). The sweep's overshoot alarm names it.
# Removed when a cycle completes.
note_last_abort(){ # $1 = why
  local tmp="$STATE/$sid.last-abort.tmp.$$"
  { printf '%s %s\n' "$(date +%s)" "$1" > "$tmp" && mv -f "$tmp" "$STATE/$sid.last-abort"; } 2>/dev/null ||
    rm -f "$tmp" 2>/dev/null
  return 0
}

# Abandon this cycle. Stamps the cooldown and bumps the consecutive-abort
# counter that auto-handoff-sweep.sh reads to tell "retry it" from "this session
# is wedged — stop typing at it and flag it". Cleared on a completed cycle.
# Only real failures call this; a withdrawn request is not an abort.
bump_abort_count(){ # sets abort_n to the new count
  abort_n=0
  [ -f "$STATE/$sid.abort-count" ] && abort_n=$(cat "$STATE/$sid.abort-count" 2>/dev/null || echo 0)
  case "$abort_n" in ''|*[!0-9]*) abort_n=0 ;; esac
  abort_n=$(( abort_n + 1 ))
  printf '%s\n' "$abort_n" > "$STATE/$sid.abort-count" 2>/dev/null
}
abort_cycle(){ # $1 = what failed
  note_last_abort "$1"
  bump_abort_count
  log "ABORT $1 (consecutive aborts: $abort_n)"
  date +%s > "$cdf"
  exit 0
}

# --- global kill switch ---
if [ -f "$STATE/disable-auto-compact" ]; then exit 0; fi

# --- defer while Phoenix is handling a usage/session limit for this session ---
# (sending /handoff or /compact into a limited session would just be blocked/queued).
# Only while the wait is active: a stale limit-wait (past its until=, or older
# than the session's last completed turn) is removed and the cycle proceeds.
LIMIT_WAIT_REAPED=0
if autodev_limit_wait_active "$STATE" "$sid"; then log "SKIP session-limit resume pending"; exit 0; fi
[ "$LIMIT_WAIT_REAPED" = 1 ] && log "DROP stale limit-wait (its wait is over); proceeding"

# --- arm state: absent => dry-run (log only, never send keys) ---
DRY=1
[ -f "$STATE/auto-handoff.armed" ] && DRY=0

reload_marker="$STATE/$sid.reload-pending"
reload_attempt="$STATE/$sid.reload-attempt"
# An owed reload (request-lib.sh, reload_owed_status) is judged and acted on
# only under the cycle lock, after the pane-owner gate; until then it only
# makes this run reach that lock.
reload_owed="$STATE/$sid.reload-owed"
reload_retry=0
reload_superseded=0
if [ -f "$reload_marker" ]; then
  if ! command -v reload_marker_retire_reason >/dev/null 2>&1; then
    log "SKIP reload-pending: request-lib retirement check unavailable"
    exit 0
  fi
  # Retirement is a mutation too. Never erase a reload belonging to an
  # in-flight cycle based on a pre-lock idle/handoff observation.
  reload_cleanup_lock="$STATE/$sid.cycle.lock"
  retired=$(reload_marker_retire_reason "$STATE" "$AUTODEV_HOME/handoffs" "$sid" "$reload_marker" || true)
  if [ -z "$retired" ]; then
    reload_retry=1
  elif autodev_lock_publish "$reload_cleanup_lock" "$$"; then
    if [ -f "$reload_marker" ]; then
      # The pre-lock observation only selected this cleanup path; it cannot
      # authorize deletion of a marker the current cycle replaced meanwhile.
      retired=$(reload_marker_retire_reason "$STATE" "$AUTODEV_HOME/handoffs" "$sid" "$reload_marker" || true)
      case "$retired" in
        new-handoff-request)
          rm -f "$reload_marker" 2>/dev/null
          log "DROP reload-pending: a newer handoff request superseded it"
          ;;
        new-handoff|completed-turn)
          rm -f "$reload_marker" 2>/dev/null
          reload_superseded=1
          log "DROP reload-pending: superseded by $retired"
          ;;
        *) reload_retry=1 ;;
      esac
    fi
    autodev_lock_release_owned "$reload_cleanup_lock" "$$" || true
  else
    # The ordinary lock path below can reclaim a dead owner. It will repeat
    # retirement checks under that lock before sending any pending reload.
    reload_retry=1
  fi
fi

# --- read context % written by the statusline ---
ctxf="$STATE/$sid.ctx"
if [ "$reload_retry" = 1 ] || [ -f "$reload_owed" ]; then
  pct="unknown"
  [ -f "$ctxf" ] && pct=$(sed -n 's/^pct=\([0-9.]*\).*/\1/p' "$ctxf")
  [ -n "$pct" ] || pct="unknown"
else
  [ -f "$ctxf" ] || exit 0
  pct=$(sed -n 's/^pct=\([0-9.]*\).*/\1/p' "$ctxf")
  [ -n "$pct" ] || exit 0
fi
# Below the line (ge: pct < 35, or tok < token line) clears busy deferrals,
# re-checked under the cycle lock.
autodev_ctx_over "$STATE" "$sid" ge; below_rc=$?
if [ "$pct" != unknown ] && [ "$below_rc" = 1 ] &&
   autodev_lock_publish "$STATE/$sid.cycle.lock" "$$"; then
  autodev_ctx_over "$STATE" "$sid" ge; below_rc=$?
  if [ "$below_rc" = 1 ]; then
    rm -f "$STATE/$sid.busy-deferrals" 2>/dev/null
  fi
  autodev_lock_release_owned "$STATE/$sid.cycle.lock" "$$" || true
fi

# A missing runtime tag means a pre-upgrade Claude Code session. Codex writes
# its tag from the Stop hook and uses the host's explicit `$skill` syntax.
runtime=claude
[ -s "$STATE/$sid.runtime" ] && runtime=$(cat "$STATE/$sid.runtime" 2>/dev/null)
case "$runtime" in
  codex) handoff_cmd='$handoff' ;;
  *) runtime=claude; handoff_cmd='/handoff' ;;
esac

# --- heartbeat (throttled) ---
# Proves the watcher is alive during quiet, BELOW-threshold periods, where every
# gate below exits silently. Without this a benign "nothing to do" is
# indistinguishable from a dead watcher — which is exactly what made past silence
# impossible to diagnose. Throttled to one line per HEARTBEAT_EVERY per session.
hbf="$STATE/$sid.heartbeat"; hb_now=$(date +%s)
hb_last=0; [ -f "$hbf" ] && hb_last=$(cat "$hbf" 2>/dev/null || echo 0)
if [ $(( hb_now - hb_last )) -ge "$HEARTBEAT_EVERY" ]; then
  idle_age="?"
  [ -f "$STATE/$sid.idle" ] && idle_age=$(( hb_now - $(cat "$STATE/$sid.idle" 2>/dev/null || echo "$hb_now") ))s
  autodev_ctx_over "$STATE" "$sid" gt
  log "HEARTBEAT pct=$pct thr=${ctx_line:-?}${ctx_tok:+ tok=$ctx_tok} idle_age=$idle_age armed=$([ "$DRY" = 0 ] && echo 1 || echo 0)"
  printf '%s\n' "$hb_now" > "$hbf" 2>/dev/null
fi

# --- trigger gate: pending reload OR over threshold / explicit request ---
# A quiesced session that knows its NEXT phase is heavy can drop
# $STATE/$sid.handoff-request to hand off at THIS clean boundary even below
# threshold (e.g. holding at a phase boundary at 22%). A session that has ALREADY
# written its own handoff can instead drop $STATE/$sid.compact-request, which
# triggers a COMPACT-ONLY cycle: skip /handoff, go straight to /compact -> reload
# (no redundant second handoff). Both bypass ONLY this gate — every safety gate
# below (cooldown, pane live/owned, cycle lock, idle) still applies, so they fire
# only when genuinely quiesced and safe.
req="$STATE/$sid.handoff-request"
creq="$STATE/$sid.compact-request"
reason=""
compact_only=0
if [ "$reload_retry" = 1 ]; then
  reason="pending reload"
elif request_valid "$STATE" "$AUTODEV_HOME/handoffs" "$sid" handoff-request; then
  reason=requested
elif remove_stale_request "$STATE" "$AUTODEV_HOME/handoffs" "$sid" handoff-request; then
  log "SKIP stale handoff-request (a compaction is newer than it) — removed (pct=$pct)"
fi
# Here a handoff-request comes first; a valid compact-request still turns the
# cycle compact-only just before the TRIGGER line (I-1473).
if [ -z "$reason" ]; then
  if request_valid "$STATE" "$AUTODEV_HOME/handoffs" "$sid" compact-request; then
    reason=compact-requested; compact_only=1
  elif remove_stale_request "$STATE" "$AUTODEV_HOME/handoffs" "$sid" compact-request; then
    log "SKIP stale compact-request (its pointer names no handoff or predates the last compaction) — removed (pct=$pct)"
  fi
fi
if [ -z "$reason" ]; then
  if autodev_ctx_over "$STATE" "$sid" gt; then
    reason=threshold
  elif [ ! -f "$STATE/disable-cold-cache-compact" ] && awk "BEGIN{exit !($pct > $COLD_MIN)}" \
       && [ -f "$STATE/$sid.idle" ]; then
    idle_age=$(( $(date +%s) - $(cat "$STATE/$sid.idle" 2>/dev/null || echo "$(date +%s)") ))
    [ "$idle_age" -ge "$CACHE_TTL" ] && reason=cold-cache
  fi
  [ -n "$reason" ] || [ ! -f "$reload_owed" ] || reason="reload owed"
  [ -n "$reason" ] || exit 0
fi

# --- cooldown gate ---
cdf="$STATE/$sid.cooldown"
cooldown_active(){
  local last now
  [ -f "$cdf" ] || return 1
  last=$(cat "$cdf" 2>/dev/null || echo 0); now=$(date +%s)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $(( now - last )) -lt "$COOLDOWN" ]
}
# The timeout that writes an owed reload stamps the cooldown; serving it must
# not wait that out. A run let past here only by the marker checks the cooldown
# again under the lock unless it serves the reload, whatever became of the file.
owed_seen=0
[ -f "$reload_owed" ] && owed_seen=1
owed_passed_cooldown=0
if [ "$reload_retry" != 1 ] && cooldown_active; then
  [ "$owed_seen" = 1 ] || { log "SKIP cooldown active (pct=$pct)"; exit 0; }
  owed_passed_cooldown=1
fi

# --- pane registration gate (herdr preferred, tmux fallback) ---
if ! command -v mux_init >/dev/null 2>&1 || ! mux_init "$sid"; then
  mux_mark_unreachable "$sid" "no pane registered (pct=$pct)"
  exit 0
fi
if [ "$MUX" = herdr ]; then
  if ! mux_session_reachable "$sid" &&
     { [ -z "${MUX_OWNER:-}" ] || [ "$MUX_OWNER" = "$sid" ]; }; then exit 0; fi
fi
pane="$PANE"
if ! mux_pane_live; then
  log "SKIP pane $pane ($MUX) not live (pct=$pct)"; exit 0
fi
# --- pane-OWNERSHIP gate ---
# A live pane is NOT proof it is still ours: herdr/tmux recycle pane ids, so the
# pane our stale registration points at may now host a DIFFERENT, live session.
# Injecting here would land /handoff+/compact in someone else's conversation.
# Refuse, and self-heal by dropping our stale pane binding. A failed owner read
# is unknown: no drop, no drive (I-903).
if ! owner=$(mux_pane_owner); then
  log "SKIP pane $pane owner could not be read (pct=$pct)"; exit 0
fi
if [ -n "$owner" ] && [ "$owner" != "$sid" ]; then
  if [ "$MUX" = herdr ]; then
    # A genuine owner change can retire retry state, but only under the cycle
    # lock and after repeating the evidence check. Unproved ownership retains it.
    reused_lock="$STATE/$sid.cycle.lock"
    if autodev_lock_publish "$reused_lock" "$$"; then
      # Registration may have recovered onto another pane while we waited.
      mux_init "$sid" || true
      owner_now=$(mux_pane_owner) || owner_now=""
      if [ -n "$owner_now" ] && [ "$owner_now" != "$sid" ]; then
        if [ -f "$reload_marker" ] || [ -f "$reload_attempt" ]; then
          rm -f "$reload_marker" "$reload_attempt" 2>/dev/null
          log "DROP reload-pending: pane is now owned by session $owner_now"
        fi
        if [ -f "$reload_owed" ]; then
          rm -f "$reload_owed" 2>/dev/null
          log "DROP reload-owed: pane is now owned by session $owner_now"
        fi
      fi
      autodev_lock_release_owned "$reused_lock" "$$" || true
    else
      log "SKIP reload cleanup: cycle lock held"
    fi
    exit 0
  fi
  log "SKIP pane $pane reused by session $owner (not ours) — cleared stale binding (pct=$pct)"
  if [ -f "$reload_marker" ] || [ -f "$reload_attempt" ]; then
    rm -f "$reload_marker" "$reload_attempt" 2>/dev/null
    log "DROP reload-pending: pane is now owned by session $owner"
  fi
  if [ -f "$reload_owed" ]; then
    rm -f "$reload_owed" 2>/dev/null
    log "DROP reload-owed: pane is now owned by session $owner"
  fi
  rm -f "$STATE/$sid.$MUX-pane" 2>/dev/null
  exit 0
fi
# Stable label to re-assert after compaction (tmux session name; empty under herdr).
SESSION_NAME=$(mux_session_name)

# --- cycle lock (atomic owner-bearing symlink; blocks recursion + concurrent cycles) ---
# A stale lock is removed only while holding a separate reclaim mutex, so a live
# cycle lock always remains visible to other watchers and the sweeper.
lock="$STATE/$sid.cycle.lock"
handoff_phase="$STATE/$sid.cycle-handoff"
reclaim_mutex="$lock.reclaim"
lock_stale_after=$(( WAIT_IDLE + WAIT_COMPACT ))
reclaim_mutex_stale_after=60

lock_directory_mtime(){ # $1 = lock directory; print mtime in epoch seconds
  local mtime
  mtime=$(stat -c '%Y' "$1" 2>/dev/null) \
    || mtime=$(stat -f '%m' "$1" 2>/dev/null) || return 1
  case "$mtime" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$mtime"
}

lock_directory_signature(){ # $1 = lock path; lstat identity, type, size, and mtime
  autodev_lock_object_signature "$1"
}

lock_pid_file_signature(){ # $1 = lock path; snapshot its owner representation without following links
  autodev_lock_owner_signature "$1"
}

lock_snapshot_matches(){ # path, pid, readable, directory signature, pid-file signature
  local path=$1 expected_pid=$2 expected_readable=$3 expected_dir_sig=$4 expected_pid_sig=$5
  local current_dir_sig current_pid_sig
  autodev_lock_path_present "$path" || return 1
  if [ -L "$path" ]; then :; else [ -d "$path" ] || return 1; fi
  current_dir_sig=$(lock_directory_signature "$path") || return 1
  [ "$current_dir_sig" = "$expected_dir_sig" ] || return 1
  current_pid_sig=$(lock_pid_file_signature "$path") || return 1
  [ "$current_pid_sig" = "$expected_pid_sig" ] || return 1
  read_lock_pid "$path"
  [ "$lock_pid_readable" = "$expected_readable" ] && [ "$lock_pid" = "$expected_pid" ]
}

lock_directory_age(){ # $1 = lock directory, optional $2 = snapshotted mtime
  local mtime now
  mtime=${2:-}
  [ -n "$mtime" ] || mtime=$(lock_directory_mtime "$1") || return 1
  now=$(date +%s 2>/dev/null) || return 1
  printf '%s\n' "$(( now - mtime ))"
}

read_lock_pid(){ # sets lock_pid and lock_pid_readable for a symlink or legacy directory
  autodev_lock_read_owner "$1"
  lock_pid_readable=$lock_owner_readable
  if [ "$lock_owner_kind" = symlink ]; then
    lock_pid=$lock_owner_pid
  else
    lock_pid=$lock_owner_value
  fi
}

publish_and_verify_lock(){ # publish and verify the owner-bearing symlink at $1
  local rc
  autodev_lock_publish "$1" "$$"; rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  if [ ! -L "$1" ] || [ "$(readlink "$1" 2>/dev/null || true)" != "$(autodev_lock_token "$$")" ]; then
    return 2
  fi
  return 0
}

release_reclaim_mutex(){
  [ "${reclaim_mutex_owned:-0}" = 1 ] || return 0
  autodev_lock_release_owned "$reclaim_mutex" "$$" || true
  reclaim_mutex_owned=0
}

release_cycle_lock(){
  # Clear our phase while we still exclude successors. A stale owner must never
  # remove a marker belonging to the watcher that replaced it.
  autodev_lock_read_owner "$lock"
  if [ "$lock_owner_pid" = "$$" ] &&
     [ "$(cat "$handoff_phase" 2>/dev/null)" = "$$" ]; then
    rm -f "$handoff_phase" 2>/dev/null
  fi
  autodev_lock_release_owned "$lock" "$$" || true
}

take_reclaim_mutex(){
  local mutex_pid mutex_pid_readable mutex_dir_sig mutex_pid_sig mutex_age rc
  publish_and_verify_lock "$reclaim_mutex"; rc=$?
  if [ "$rc" -eq 0 ]; then
    return 0
  fi
  [ "$rc" -eq 2 ] && return 2
  autodev_lock_path_present "$reclaim_mutex" || return 1
  if [ -L "$reclaim_mutex" ]; then :; else [ -d "$reclaim_mutex" ] || return 1; fi

  read_lock_pid "$reclaim_mutex"
  mutex_pid=$lock_pid
  mutex_pid_readable=$lock_pid_readable
  mutex_dir_sig=$(lock_directory_signature "$reclaim_mutex") || return 1
  mutex_pid_sig=$(lock_pid_file_signature "$reclaim_mutex") || return 1
  if [ "$mutex_pid_readable" = 1 ] && autodev_lock_pid_is_canonical "$mutex_pid"; then
    if kill -0 "$mutex_pid" 2>/dev/null; then
      return 1
    fi
    # A normal reclaimer removes its mutex before exiting. If its PID is dead,
    # the same recorded PID and directory must remain, or a replacement owner
    # acquired the mutex during this check.
  fi
  mutex_age=$(lock_directory_age "$reclaim_mutex" "${mutex_dir_sig##*:}") || return 1
  [ "$mutex_age" -ge "$reclaim_mutex_stale_after" ] || return 1
  if ! lock_snapshot_matches "$reclaim_mutex" "$mutex_pid" "$mutex_pid_readable" \
      "$mutex_dir_sig" "$mutex_pid_sig"; then
    return 1
  fi
  # Concurrent stale-mutex recovery can race while removing/recreating the mutex.
  # That second-order window requires a prior reclaimer crash to leave it stale;
  # normal reclaim takes milliseconds, so the mutex is otherwise live and protected.
  if [ -L "$reclaim_mutex" ]; then
    rm -f "$reclaim_mutex" 2>/dev/null || return 1
  else
    rm -rf "$reclaim_mutex" 2>/dev/null || return 1
  fi
  publish_and_verify_lock "$reclaim_mutex"
}

publish_and_verify_lock "$lock"
lock_publish_rc=$?
if [ "$lock_publish_rc" -eq 0 ]; then
  :
else
  if [ "$lock_publish_rc" -eq 2 ]; then
    log "SKIP cycle lock ownership changed after atomic publication (pct=$pct)"; exit 0
  fi
  take_reclaim_mutex
  mutex_acquire_rc=$?
  if [ "$mutex_acquire_rc" -ne 0 ]; then
    if [ "$mutex_acquire_rc" -eq 2 ]; then
      log "SKIP reclaim mutex ownership could not be verified (pct=$pct)"
    else
      log "SKIP cycle already in progress or reclaim mutex held (pct=$pct)"
    fi
    exit 0
  fi
  reclaim_mutex_owned=1
  trap 'release_reclaim_mutex' EXIT

  stale_lock=0
  if autodev_lock_path_present "$lock"; then
    if [ -L "$lock" ]; then :; else
      if [ ! -d "$lock" ]; then
        log "SKIP cycle lock path is not a legacy directory (pct=$pct)"; exit 0
      fi
    fi
    read_lock_pid "$lock"
    lpid=$lock_pid
    lpid_readable=$lock_pid_readable
    lock_dir_sig=$(lock_directory_signature "$lock") || {
      log "SKIP cycle lock identity unavailable (pct=$pct)"; exit 0;
    }
    lock_pid_sig=$(lock_pid_file_signature "$lock") || {
      log "SKIP cycle lock PID identity unavailable (pct=$pct)"; exit 0;
    }
    if [ "$lpid_readable" = 1 ] && autodev_lock_pid_is_canonical "$lpid"; then
      if kill -0 "$lpid" 2>/dev/null; then
        log "SKIP cycle already in progress (pid $lpid, pct=$pct)"; exit 0
      fi
      # A normal owner removes its own lock before exiting. If its PID is now
      # dead but this same directory still names it, it was left by a crash;
      # with reclaimers excluded by the mutex and the sweeper never deleting an
      # unowned lock, nothing can replace it between this recheck and rm.
      if ! lock_snapshot_matches "$lock" "$lpid" "$lpid_readable" \
          "$lock_dir_sig" "$lock_pid_sig"; then
        log "SKIP cycle lock changed during stale recheck (pct=$pct)"; exit 0
      fi
      stale_lock=1
    else
      lock_age=$(lock_directory_age "$lock" "${lock_dir_sig##*:}") || {
        log "SKIP cycle lock age unavailable (pct=$pct)"; exit 0;
      }
      if [ "$lock_age" -ge "$lock_stale_after" ]; then
        if ! lock_snapshot_matches "$lock" "$lpid" "$lpid_readable" \
            "$lock_dir_sig" "$lock_pid_sig"; then
          log "SKIP cycle lock changed during stale recheck (pct=$pct)"; exit 0
        fi
        stale_lock=1
      else
        log "SKIP cycle in progress (legacy lock, age ${lock_age}s, pct=$pct)"; exit 0
      fi
    fi

    if [ "$stale_lock" = 1 ]; then
      lock_holder=$lpid
      if [ "$lpid_readable" != 1 ]; then lock_holder=unreadable
      elif ! autodev_lock_pid_is_canonical "$lpid"; then lock_holder=none
      fi
      log "reclaim stale cycle lock (holder $lock_holder, age ${lock_age:-unknown}, pct=$pct)"
      # The mutex is the sole authority to remove a rechecked stale cycle lock.
      if [ -L "$lock" ]; then
        rm -f "$lock" 2>/dev/null || {
          log "SKIP cycle lock reclaim failed (pct=$pct)"; exit 0;
        }
      else
        rm -rf "$lock" 2>/dev/null || {
          log "SKIP cycle lock reclaim failed (pct=$pct)"; exit 0;
        }
      fi
    fi
  fi

  # A fast-path watcher or the sweeper may win after removal; only ln's winner
  # proceeds, and owner readback below confirms the path still belongs to us.
  publish_and_verify_lock "$lock"
  lock_publish_rc=$?
  if [ "$lock_publish_rc" -ne 0 ]; then
    if [ "$lock_publish_rc" -eq 2 ]; then
      log "SKIP cycle lock ownership changed after reclaim (pct=$pct)"
    else
      log "SKIP cycle lock race after reclaim (pct=$pct)"
    fi
    exit 0
  fi
  release_reclaim_mutex
  trap - EXIT
fi

trap 'release_cycle_lock' EXIT

# Ownership can change while we wait for the lock. Never drive a pre-lock snapshot.
if [ "$MUX" = herdr ]; then
  mux_session_reachable "$sid" || exit 0
  pane="$PANE"
fi

# --- owed reload (I-1201), judged under the cycle lock ----------------------
# Everything above was read before this lock, and a watcher whose compaction
# wait ended may have written <sid>.reload-owed since. Here no other watcher can
# write, promote or serve it, so it is read again here, before anything is sent.
compaction_since(){ # $1 = epoch; 0 when <sid>.compacted holds a later time
  local cv
  cv=$(cat "$STATE/$sid.compacted" 2>/dev/null || echo 0)
  [ "${cv:-0}" -gt "$1" ] 2>/dev/null
}
# reload-owed -> reload-pending. The pending marker is in place before the owed
# one goes, so no moment has neither; a watcher that dies between the two
# leaves both, and the next one finds the pending marker and drops the owed
# one. The pending marker keeps the owed marker's mtime: a handoff filed or
# written since the timeout then retires it as it would the owed one.
promote_reload_owed(){
  local line tmp="$reload_marker.tmp.$$"
  if [ -f "$reload_marker" ]; then
    rm -f "$reload_owed" 2>/dev/null
    log "DROP reload-owed: reload-pending already holds the reload"
    return 0
  fi
  line=$(sed -n 2p "$reload_owed" 2>/dev/null) || line=""
  if [ -z "$line" ] || ! reload_line_handoff "$line" >/dev/null; then
    prepare_reload_line
    line=$pending_reload_line
    log "WARN reload-owed line 2 is not a reload line; promoting this session's own reload line"
  fi
  { printf '%s\n' "$line" > "$tmp" && touch -r "$reload_owed" "$tmp" &&
    mv -f "$tmp" "$reload_marker"; } 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  rm -f "$reload_owed" 2>/dev/null
}
settle_reload_owed(){ # sets owed_outcome: none | waiting | promoted | dropped | expired
  local st
  owed_outcome=none
  st=$(reload_owed_status "$STATE" "$AUTODEV_HOME/handoffs" "$sid") || return 0
  _reload_owed_read "$reload_owed" || return 0
  case "$st" in
    compacted)
      if promote_reload_owed; then
        owed_outcome=promoted
        log "RELOAD-OWED promoted to reload-pending: the compaction ended after the /compact sent at ${owed_since:-?}"
      else
        owed_outcome=waiting
        log "ERROR could not promote reload-owed to reload-pending; marker kept"
      fi ;;
    new-handoff-request|new-handoff)
      rm -f "$reload_owed" 2>/dev/null
      owed_outcome=dropped
      log "DROP reload-owed: superseded by $st" ;;
    expired)
      # The compaction never ended: this, not the timeout, is the failed cycle.
      rm -f "$reload_owed" 2>/dev/null
      owed_outcome=expired
      note_last_abort "/compact sent at ${owed_since:-?} never completed within ${RELOAD_OWED_TTL}s"
      bump_abort_count
      log "DROP reload-owed: no compaction within ${RELOAD_OWED_TTL}s of the /compact sent at ${owed_since:-?} (consecutive aborts: $abort_n)" ;;
    *) owed_outcome=waiting ;;
  esac
}
if [ -f "$reload_owed" ]; then
  settle_reload_owed
  case "$owed_outcome" in
    waiting)
      log "SKIP reload-owed: the /compact sent at ${owed_since:-?} has not completed; no /handoff or /compact until it does (pct=$pct)"
      exit 0 ;;
    promoted) reload_retry=1 ;;
    expired)
      # The run that counts the abort sends nothing more: the requests go
      # through the sweep's gates next time, its abort limit among them.
      exit 0 ;;
  esac
elif [ "$owed_seen" = 1 ] && [ "$reload_retry" != 1 ] && [ -f "$reload_marker" ]; then
  # Another watcher promoted the marker since this run saw it, and its reload
  # is still pending: it goes in before any request, at the next run.
  log "SKIP reload-owed became reload-pending under another watcher; it goes in first (pct=$pct)"
  exit 0
fi
# The marker let this run past the cooldown gate and gave it no reload to send
# (it was served, superseded or unreadable meanwhile): the cooldown the
# timeout stamped holds for the requests.
if [ "$owed_passed_cooldown" = 1 ] && [ "$reload_retry" != 1 ] && cooldown_active; then
  log "SKIP cooldown active (pct=$pct)"; exit 0
fi
# Woken only for the owed reload, and it is gone or settled with nothing to
# send: any request runs at the next Stop or sweep, through every gate above.
[ "$reason" = "reload owed" ] && [ "$reload_retry" != 1 ] && exit 0

# A staged tmux literal locks every send for this session, even if a newer
# request superseded the reload marker. Only a completed turn that is strictly
# newer than the attempt proves the input was consumed and releases the lock.
clear_reload_attempt_if_consumed(){
  [ "$MUX" = tmux ] || return 0
  [ -f "$reload_attempt" ] && [ -f "$STATE/$sid.idle" ] || return 0
  if [ "$STATE/$sid.idle" -nt "$reload_attempt" ]; then
    rm -f "$reload_attempt" 2>/dev/null
    log "CLEAR tmux staged-input lock: newer idle turn consumed prior input"
  fi
}
refile_consumed_request(){ # [force]: re-file even after a send landed
  { [ "$landed" = 0 ] || [ "${1:-}" = force ]; } && [ -n "${consumed:-}" ] || return 0
  # Never overwrite a request filed in the meantime; that one is newer.
  if [ ! -e "$consumed" ]; then
    rtmp="$consumed.refile.$$"
    { : > "$rtmp" && touch -d "@$consumed_mtime" "$rtmp" && mv -n "$rtmp" "$consumed"; } 2>/dev/null
    rm -f "$rtmp" 2>/dev/null
  fi
}
# A send was refused while a request holds this session's tools (I-1485): keep the
# time of the first refusal for each pending request, and what the last one saw,
# in <sid>.gate-refused.<key> (request-lib.sh). The gate reads it and releases the
# request 15 min after the first one. Call it after the request is back in place.
# A pane that is only busy refuses no send and does not come here.
note_refused_send(){ # $1 = the guard that refused
  local what="class=$1 len=0" now k f first
  [ "$DRY" = 0 ] && command -v gate_refused_write >/dev/null 2>&1 || return 0
  [ "$1" = composer-busy ] && what=${MUX_COMPOSER_CLASS:-class=${MUX_COMPOSER_WHY:-unknown} len=0}
  now=$(date +%s)
  for k in $(pending_request_keys "$STATE" "$sid"); do
    f="$STATE/$sid.gate-refused.$k"
    first=$(gate_refused_since "$f" "$now") || first=$now
    gate_refused_write "$f" "$first" "$what" ||
      log "WARN cannot write $f — the gate does not know of this refused send"
  done
}
forget_refused_sends(){ # a send landed: the count of refused ones is over
  local f
  gate_markers "$STATE" "$sid" gate-refused 2>/dev/null | while IFS= read -r f; do rm -f "$f" 2>/dev/null; done
}
defer_staged_input(){ # $1 = action blocked by a prior possibly staged literal
  local kept=""
  if [ "$compact_owed" = 1 ]; then
    if keep_compact_request; then kept=" — compact-request $KEPT_HOW; cycle is compact-only"; fi
  else
    refile_consumed_request
  fi
  note_refused_send staged-input
  : > "$STATE/$sid.deferred" 2>/dev/null
  log "DEFER $1: tmux staged-input lock is active; refusing every send until a newer idle turn or pane-owner change$kept"
  exit 0
}
clear_reload_attempt_if_consumed
if [ -f "$reload_attempt" ]; then
  note_refused_send staged-input
  log "DEFER tmux staged-input lock: inspect the pane; no session sends are allowed"
  exit 0
fi
if [ "$reload_superseded" = 1 ]; then exit 0; fi

# --- idle helpers (pre-send safety gate; avoids queuing into a busy agent) ---
# 0 = busy (herdr agent_status, or tmux visible-pane scrape). A busy pane is no
# pane sitting still: it restarts the scrolled pane's still-offset clock (I-1023 r5).
pane_busy(){
  mux_busy || return 1
  _mux_still_reset || true
  return 0
}
wait_pane_idle(){ # $1 timeout; 0 when idle (confirmed twice), 1 on timeout
  local deadline=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if ! pane_busy; then sleep 1; pane_busy || return 0; fi
    sleep "$POLL"
  done
  return 1
}
# A compact-only cycle owes one keystroke and no turn of its own, so it needs no
# idle window: it goes at the first idle or done reading. The composer guard at
# the keystroke (a quiet window, then no turn started) and the awaiting-human
# guard still hold. Two reads a second apart lost every idle moment to a lane
# line that took it first (I-1009 scope addition).
wait_first_idle(){ # $1 timeout; 0 at the first reading that is not busy, 1 on timeout
  local deadline=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    sleep "$POLL"
    pane_busy || return 0
  done
  return 1
}
# Look first, then test the deadline: a watcher descheduled past its deadline
# (a loaded or suspended host) still gets one look, so a turn that already ended
# is never reported as timed out (I-1119). The compaction wait below does the same.
wait_turn_done(){ # $1 = since epoch, $2 = timeout: idle marker newer AND pane idle
  local since="$1" deadline=$(( $(date +%s) + $2 )) v
  while :; do
    if [ -f "$STATE/$sid.idle" ]; then
      v=$(cat "$STATE/$sid.idle" 2>/dev/null || echo 0)
      if [ "${v:-0}" -gt "$since" ] 2>/dev/null && ! pane_busy; then return 0; fi
    fi
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep "$POLL"
  done
}

# The pane is showing a question or prompt put to the HUMAN. Typing now would
# answer it, so stand down exactly as for a busy pane: no cooldown, no abort
# count, and the sweeper re-invokes us later. Nothing here ever escalates into
# sending anyway. If nothing has reached the pane yet this cycle, re-file the
# request marker consumed at TRIGGER (with its original age), so the refusal
# costs a retry, not the request.
landed=0
# 1 from the moment this cycle's handoff is done until /compact lands: the
# compaction is owed, and no refusal in that span may drop it (I-1009).
compact_owed=0
post_compaction=0
pending_reload_line=""
save_reload_pending(){
  local tmp="$reload_marker.tmp.$$"
  [ -n "$pending_reload_line" ] || return 1
  printf '%s\n' "$pending_reload_line" > "$tmp" 2>/dev/null &&
    mv -f "$tmp" "$reload_marker" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}
save_reload_owed(){ # $1 = epoch the /compact was sent; format in request-lib.sh
  local tmp="$reload_owed.tmp.$$"
  [ -n "$pending_reload_line" ] || return 1
  printf '%s\n%s\n' "$1" "$pending_reload_line" > "$tmp" 2>/dev/null &&
    mv -f "$tmp" "$reload_owed" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}
save_reload_attempt(){ # $1 = attempting|staged; atomically persist ambiguous send state
  local value=$1 tmp="$reload_attempt.tmp.$$"
  printf '%s\n' "$value" > "$tmp" 2>/dev/null &&
    mv -f "$tmp" "$reload_attempt" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}
# --- covered-pane episode (autodev_cover_record in mux-lib.sh) ---------------
# A send refused by a covered screen (an open dialog, or no proof that the
# composer is on screen) is recorded in <sid>.covered, with what covers it.
COVER_LOGIN_RE='/login|login method|log in to|sign in|oauth|api key|authenticat|not logged in'
cover_kind(){ # $1 = guard (dialog | presence); prints menu | login | other
  local cover_text=""  # not "text": mux_read_screen has a local of that name
  if [ "$1" = presence ]; then
    cover_text=$(cat "$STATE/$sid.unreachable-screen" 2>/dev/null)
  elif command -v mux_read_screen >/dev/null 2>&1; then
    mux_read_screen 80 cover_text 2>/dev/null || cover_text=""
  fi
  # A login picker is a dialog too, so it is named first.
  if printf '%s\n' "$cover_text" | awk 'NF' | tail -n 15 | grep -Eiq "$COVER_LOGIN_RE"; then
    echo login
  elif [ "$1" = dialog ]; then
    echo menu
  else
    echo other
  fi
}
cover_note(){ # $1 = guard; other guards (ownership, staged input) are not a covered screen
  case "$1" in dialog|presence) ;; *) return 0 ;; esac
  command -v autodev_cover_record >/dev/null 2>&1 || return 0
  autodev_cover_record "$sid" "$(cover_kind "$1")" || true
}
# A landed send ends the episode, and with it the session's needs-owner.list
# line: the sweep's alert_episode_end never runs once <sid>.covered is gone,
# and a menu-only refusal leaves no presence flag whose clearing would drop it.
# It also ends the count of refused sends (note_refused_send).
cover_clear(){
  rm -f "$STATE/$sid.covered" 2>/dev/null
  forget_refused_sends
  command -v autodev_needs_owner_clear >/dev/null 2>&1 && autodev_needs_owner_clear "$STATE" "$sid"
  return 0
}

defer_awaiting(){ # $1 = where
  local guard=${MUX_REFUSAL_REASON:-dialog}
  _mux_refused_reset   # a dialog seen here restarts the still-offset clock (I-1023 r5)
  note_last_abort "$guard guard refused ($1)"
  cover_note "$guard"
  if [ "$post_compaction" = 1 ]; then
    if save_reload_pending; then
      log "RELOAD-PENDING saved after $1"
    else
      log "ERROR could not save reload-pending after $1"
    fi
  fi
  local kept=""
  if [ "$compact_owed" = 1 ]; then
    # The handoff landed and /compact did not: the compaction is owed, so the
    # refusal keeps it as compact-only (I-1009), the same as a busy pane does.
    if keep_compact_request; then
      kept=" — compact-request $KEPT_HOW; cycle is compact-only (no cooldown, no abort counted)"
    else
      kept=" — no handoff pointer for this session, so the full cycle retries"
    fi
  else
    refile_consumed_request
  fi
  note_refused_send "$guard"
  if [ "$guard" = composer-busy ]; then
    # The person is typing in this seat: nothing pages (I-970). mux-lib leaves
    # the seat one lane notice after 10 min of these; the sweeper's stuck page
    # (an only-deferred request) is for a seat nobody is at.
    rm -f "$STATE/$sid.deferred" 2>/dev/null
  else
    : > "$STATE/$sid.deferred" 2>/dev/null   # the sweeper pages on a long-pending, only-deferred request
  fi
  local why=""
  # A composer refusal names why, and for text the class of the row read as
  # text and its length (never the text), so the next cause shows here (I-1046),
  # then the same in words, for the person who reads the log.
  [ "$guard" = composer-busy ] &&
    why=" why=${MUX_COMPOSER_WHY:-unknown}${MUX_COMPOSER_CLASS:+ $MUX_COMPOSER_CLASS}${MUX_COMPOSER_SAW:+ ($MUX_COMPOSER_SAW)}"
  if [ "$guard" = dialog ]; then
    log "DEFER awaiting-human ($1): pane shows an open question/permission prompt pct=$pct — retry next sweep$kept"
  else
    log "DEFER $guard ($1): send guard refused$why pct=$pct — retry next sweep$kept"
  fi
  exit 0
}

# 0 when the guard's last refusal was a change between two clear reads of the
# composer (why=changed), with nothing staged: a redraw, or a key pressed and
# erased. Typed text (why=text, any class), a turn that started, a dialog, an
# unowned or scrolled pane are not this, and are never retried here.
refused_as_redraw(){
  [ "${MUX_REFUSAL_REASON:-}" = composer-busy ] && [ "${MUX_COMPOSER_WHY:-}" = changed ] &&
    [ "${MUX_LINE_STAGED:-0}" != 1 ]
}

# 0 when the pane has settled: not busy, herdr says idle (or done), and two
# reads of its screen RELOAD_SETTLE_GAP seconds apart match. This only decides
# when to try again; the send that follows runs the full guard.
pane_settled(){
  local a b st
  pane_busy && return 1
  if [ "$MUX" = herdr ]; then
    st=$(mux_status)
    case "$st" in idle|done) ;; *) return 1 ;; esac
  fi
  mux_read_screen 200 a || return 1
  sleep "$RELOAD_SETTLE_GAP"
  mux_read_screen 200 b || return 1
  [ -n "$a" ] && [ "$a" = "$b" ]
}

send(){ # send one literal line + Enter to the registered pane (via herdr/tmux)
  local text="$1" rc track_reload=0 track_tmux=0
  if [ "$DRY" = 1 ]; then
    log "DRY would send: [$text]"
  else
    # This runs under the cycle lock. Repeat the staged-input check here so a
    # watcher that passed the pre-lock observation cannot append after another
    # watcher staged a literal in the intervening window.
    clear_reload_attempt_if_consumed
    [ "$MUX" != tmux ] || [ ! -f "$reload_attempt" ] || defer_staged_input "send [$text] refused"
    if [ "$post_compaction" = 1 ]; then
      if ! save_reload_pending; then
        abort_cycle "could not persist reload before post-compaction send"
      fi
      track_reload=1
    fi
    if [ "$MUX" = tmux ]; then
      if ! save_reload_attempt attempting; then
        abort_cycle "could not persist tmux send state"
      fi
      track_tmux=1
      MUX_ATTEMPT_SEND=1
    fi
    mux_send_line "$text" 2>>"$LOG"; rc=$?
    MUX_ATTEMPT_SEND=0
    if [ "$track_tmux" = 1 ]; then
      if [ "$rc" = 0 ]; then
        rm -f "$reload_attempt" 2>/dev/null
        [ "$track_reload" = 0 ] || rm -f "$reload_marker" 2>/dev/null
      elif [ "${MUX_LINE_STAGED:-0}" = 1 ]; then
        save_reload_attempt staged || log "ERROR could not update tmux reload-send state; retaining attempting state"
        log "TMUX input may contain staged text; every session send is locked pending inspection"
      else
        rm -f "$reload_attempt" 2>/dev/null
        log "TMUX send returned without staging; input lock cleared"
      fi
    elif [ "$track_reload" = 1 ] && [ "$rc" = 0 ]; then
      rm -f "$reload_marker" 2>/dev/null
    fi
    if [ "$rc" = "${MUX_REFUSED:-3}" ]; then
      # The caller retries a redraw itself (send_reload); any other refusal,
      # and a redraw outside that caller, defers as before.
      # A retry stopped by its own deadline (MUX_SEND_DEADLINE) returns to it too.
      [ "${send_redraw_ok:-0}" = 1 ] &&
        { refused_as_redraw || [ "${MUX_REFUSAL_REASON:-}" = deadline ]; } && return 3
      defer_awaiting "refused [$text]"
    fi
    [ "$rc" = 0 ] || abort_cycle "send failed for [$text]"
    landed=1
    cover_clear   # a send landed: the covered-pane episode, if any, is over
    log "SENT: [$text]"
  fi
}

# The sweep re-arms this watcher for a refused reload. Retry under the same
# cycle lock and pane-owner check as a normal cycle, and through mux_send_line's
# last-moment human-input guard. Do not queue behind an active turn: once it
# completes, its newer .idle marker retires this stale reload instead.
if [ "$reload_retry" = 1 ]; then
  retired=$(reload_marker_retire_reason "$STATE" "$AUTODEV_HOME/handoffs" "$sid" "$reload_marker" || true)
  case "$retired" in
    new-handoff-request)
      rm -f "$reload_marker" 2>/dev/null
      log "DROP reload-pending: a newer handoff request superseded it"
      exit 0
      ;;
    new-handoff|completed-turn)
      rm -f "$reload_marker" 2>/dev/null
      log "DROP reload-pending: superseded by $retired"
      exit 0
      ;;
  esac
  [ -f "$reload_marker" ] || exit 0
  stored_reload_line=$(cat "$reload_marker" 2>/dev/null) || stored_reload_line=""
  prepare_reload_line
  case "$stored_reload_line" in *$'\n'*) log "DEFER reload-pending: malformed marker has multiple lines"; exit 0 ;; esac
  if [ -z "$stored_reload_line" ] || [ "$stored_reload_line" != "$pending_reload_line" ]; then
    log "DEFER reload-pending: malformed or superseded payload; retaining it"
    exit 0
  fi
  if [ "$DRY" = 1 ]; then
    log "DRY would retry reload-pending"
    exit 0
  fi
  if pane_busy; then
    log "DEFER reload-pending: ${MUX_BUSY_REASON:-busy} guard refused; marker retained"
    exit 0
  fi
  clear_reload_attempt_if_consumed
  if [ -f "$reload_attempt" ]; then
    defer_staged_input "reload retry refused"
  fi
  if [ "$MUX" = tmux ] && ! save_reload_attempt attempting; then
    log "DEFER reload-pending: could not persist tmux send state; marker retained"
    exit 0
  fi
  [ "$MUX" != tmux ] || MUX_ATTEMPT_SEND=1
  mux_send_line "$pending_reload_line" 2>>"$LOG"; rc=$?
  MUX_ATTEMPT_SEND=0
  if [ "$MUX" = tmux ]; then
    if [ "$rc" = 0 ]; then
      rm -f "$reload_marker" "$reload_attempt" 2>/dev/null
    elif [ "${MUX_LINE_STAGED:-0}" = 1 ]; then
      save_reload_attempt staged || log "ERROR could not update tmux reload-send state; retaining attempting state"
      log "DEFER reload-pending: prior tmux send may have left text staged; inspect the pane before retrying"
    else
      rm -f "$reload_attempt" 2>/dev/null
      log "DEFER reload-pending: tmux send returned without staging; retry is safe"
    fi
  fi
  if [ "$rc" = 0 ]; then
    rm -f "$reload_marker" "$reload_attempt" 2>/dev/null
    forget_refused_sends
    date +%s > "$cdf" 2>/dev/null
    rm -f "$STATE/$sid.abort-count" "$STATE/$sid.stuck" 2>/dev/null
    log "RELOAD retry sent"
  elif [ "$rc" = "${MUX_REFUSED:-3}" ]; then
    note_refused_send "${MUX_REFUSAL_REASON:-unknown}"   # a request waits behind this reload
    log "DEFER reload-pending: ${MUX_REFUSAL_REASON:-unknown} guard refused (reload retry); marker retained"
  else
    log "DEFER reload retry send failed rc=$rc; marker retained"
  fi
  exit 0
fi

sleep "$SETTLE"

# --- Pre-send gate: never answer the human's open question. Checked before the
# busy gate because waiting it out is pointless: it clears only when the human
# answers, and mux_busy would report it as busy and then log the wrong reason.
if [ "$DRY" = 0 ] && mux_awaiting_human; then defer_awaiting "pre-send"; fi

# --- Pre-send idle gate: never inject into a busy session (it would queue). ---
if [ "$DRY" = 0 ] && pane_busy; then
  if [ "$compact_only" = 1 ]; then wait_first_idle "$PRECHECK"; else wait_pane_idle "$PRECHECK"; fi
  idle_rc=$?
  if [ "$idle_rc" != 0 ]; then
    : > "$STATE/$sid.deferred" 2>/dev/null
    # Serialized by the cycle lock. Three consecutive failed idle windows hand
    # control back to the session's Stop hook instead of waiting forever.
    busy_n=$(cat "$STATE/$sid.busy-deferrals" 2>/dev/null || echo 0)
    [ "$STATE/$sid.compacted" -nt "$STATE/$sid.busy-deferrals" ] && busy_n=0
    case "$busy_n" in ''|*[!0-9]*) busy_n=0 ;; esac
    busy_n=$(( busy_n < 3 ? busy_n + 1 : 3 ))
    printf '%s\n' "$busy_n" > "$STATE/$sid.busy-deferrals"
    note_last_abort "busy pane at the pre-send idle gate"
    log "DEFER busy pane (agents/turn/queued input) pct=$pct — retry next idle turn"
    exit 0    # no cooldown: a genuine idle Stop will retry cleanly
  fi
fi

# Re-check for a session-limit resume that Phoenix may have registered in the race window
# between our top-of-script check and now (both watchers launch on the same Stop).
if autodev_limit_wait_active "$STATE" "$sid"; then log "SKIP session-limit resume pending (late)"; exit 0; fi

# Honor a late cancel: reason=requested was latched before the idle-gate wait, so
# request-handoff.sh --cancel (or a manual rm) may have removed the marker in the
# window since. Re-check right before we commit; if it's gone, the request was
# withdrawn — abort without a cooldown stamp (nothing failed, nothing to suppress).
if [ "$reason" = requested ] && [ ! -f "$req" ]; then
  log "ABORT handoff-request withdrawn before trigger (pct=$pct)"; exit 0
fi
if [ "$reason" = compact-requested ] && [ ! -f "$creq" ]; then
  log "ABORT compact-request withdrawn before trigger (pct=$pct)"; exit 0
fi

# The reason was latched before the lock and the idle wait, and the session may
# have filed its own handoff since. Look once more, under the lock: a second
# /handoff would only repeat the first (I-1473). request_valid reads the pointer
# as the reload will read it, so a request whose pointer counts as none does not
# replace a full cycle by a compaction with no handoff.
if [ "$compact_only" = 0 ] &&
   request_valid "$STATE" "$AUTODEV_HOME/handoffs" "$sid" compact-request; then
  log "cycle ($reason) turns compact-only: this session has filed its own handoff and a compact-request"
  reason=compact-requested; compact_only=1
fi

rm -f "$STATE/$sid.busy-deferrals" 2>/dev/null
rm -f "$STATE/$sid.deferred" 2>/dev/null   # committed to the cycle: no longer merely deferring
autodev_ctx_over "$STATE" "$sid" gt
log "TRIGGER ($reason) pct=$pct thr=${ctx_line:-?}${ctx_tok:+ tok=$ctx_tok} pane=$pane dry=$DRY"
# Consume an explicit request NOW that we're committed to the cycle — before any
# send. A post-send abort (/handoff or /compact may already have landed) must NOT
# leave the marker to re-fire on the reloaded, already-compacted session; a fresh
# request is required to retry. Only touch the marker when it is what triggered us,
# so a request dropped DURING a threshold cycle survives to be honored next idle.
consumed=""
if [ "$reason" = requested ]; then
  consumed="$req"; consumed_mtime=$(date -r "$req" +%s.%N 2>/dev/null || date +%s)
  rm -f "$req" 2>/dev/null
  [ -f "$req" ] && log "WARN could not remove handoff-request $req — may re-fire after cooldown"
elif [ "$reason" = compact-requested ]; then
  consumed="$creq"; consumed_mtime=$(date -r "$creq" +%s.%N 2>/dev/null || date +%s)
  rm -f "$creq" 2>/dev/null
  [ -f "$creq" ] && log "WARN could not remove compact-request $creq — may re-fire after cooldown"
fi

# 0 when this session's own handoff pointer was written at or after $1 and
# names a file that exists: the handoff of the turn we drove has landed.
handoff_written_since(){ # $1 = epoch
  pointer_handoff "$per" >/dev/null || return 1
  [ "$(date -r "$per" +%s 2>/dev/null || echo 0)" -ge "$1" ]
}

# Keep the owed compaction as compact-only: put back a consumed compact-request,
# keep one the session filed during the handoff turn, or file one (the handoff
# helper files none while it sees this watcher's lock). A filed request takes
# the consumed request's age, so the 30-minute alarm counts from the first ask.
# Sets KEPT_HOW (kept | filed). 1 when this session has no handoff pointer to
# compact onto; a consumed handoff-request is then put back, also with its age.
KEPT_HOW=""
keep_compact_request(){
  local tmp="$creq.keep.$$"
  refile_consumed_request
  if request_valid "$STATE" "$AUTODEV_HOME/handoffs" "$sid" compact-request; then
    KEPT_HOW=kept; return 0
  fi
  # ln never replaces a request the session filed meanwhile.
  if : > "$tmp" 2>/dev/null &&
     { [ -z "${consumed:-}" ] || touch -d "@$consumed_mtime" "$tmp" 2>/dev/null; } &&
     request_valid "$STATE" "$AUTODEV_HOME/handoffs" "$sid" compact-request "$tmp"; then
    ln "$tmp" "$creq" 2>/dev/null
    rm -f "$tmp" 2>/dev/null
    [ -f "$creq" ] && { KEPT_HOW=filed; return 0; }
  fi
  rm -f "$tmp" 2>/dev/null
  [ "$reason" = requested ] && refile_consumed_request force
  return 1
}

# A pane that went busy between the handoff turn and /compact (a message
# started a new turn) is not a failed cycle (I-1009). The handoff is written, so
# the cycle turns compact-only: a compact-request is kept or filed, and the next
# idle Stop hook or sweep, whichever comes first, retries /compact until it
# lands. No cooldown and no abort count: either one dropped the compaction for
# 15 minutes and ~30k tokens, cycle after cycle.
keep_compaction(){
  local why="pane busy before /compact"
  note_last_abort "$why"
  if [ "$DRY" = 1 ]; then
    log "DRY $why: would keep the compaction as compact-only (no compact-request filed in dry-run); no cooldown stamped, no abort counted"
    exit 0
  fi
  if keep_compact_request; then
    : > "$STATE/$sid.deferred" 2>/dev/null
    if [ "$KEPT_HOW" = kept ]; then
      log "DEFER $why pct=$pct — compact-request kept; cycle is compact-only, retry at the next idle Stop or sweep (no cooldown, no abort counted)"
    else
      log "DEFER $why pct=$pct — cycle turns compact-only (compact-request filed); retry at the next idle Stop or sweep (no cooldown, no abort counted)"
    fi
    exit 0
  fi
  # No handoff of this session's own to compact onto: the full cycle retries.
  log "DEFER $why pct=$pct — no handoff pointer for this session, so the full cycle retries at the next idle Stop or sweep (no cooldown, no abort counted)"
  exit 0
}

# 1) handoff — skipped in compact-only mode (a handoff is already written).
if [ "$compact_only" = 1 ]; then
  log "compact-only: skipping handoff (already written by session)"
else
  t0=$(date +%s)
  # A live cycle lock alone also describes housekeeping. Mark the handoff phase
  # before sending so its tool calls cannot start delegated/background work.
  if [ "$DRY" = 0 ] && ! printf '%s\n' "$$" > "$handoff_phase"; then
    refile_consumed_request
    abort_cycle "could not record handoff phase"
  fi
  send "$handoff_cmd"
  if [ "$DRY" = 0 ]; then
    if ! wait_turn_done "$t0" "$WAIT_IDLE"; then
      mux_awaiting_human && defer_awaiting "after /handoff"
      # The handoff is written (this session's pointer is newer than our send)
      # but the turn goes on: a /goal-style Stop check continued it. The pane is
      # busy after the handoff turn, so the cycle keeps the compaction (I-1009).
      if handoff_written_since "$t0"; then
        log "handoff written, pane still busy after ${WAIT_IDLE}s (a continued turn)"
        keep_compaction
      fi
      abort_cycle "handoff did not complete within ${WAIT_IDLE}s"
    fi
    log "handoff turn completed"
  fi
  # The handoff skill records this session's own pointer itself. When the turn
  # wrote none, an own pointer that still stands (own_pointer_stands) is as good:
  # its age against our /handoff says nothing, since the session may have written
  # its handoff just before. Any other goes, and the reload says that there is no
  # handoff. No other file is looked at: the shared .latest names whichever
  # session handed off last (I-1473).
  drop_spent_pointer "$STATE" "$AUTODEV_HOME/handoffs" "$sid"
  case $? in
    0) log "WARN no handoff of its own: .latest.$sid is missing, names no handoff, or is older than the last compaction — dropped" ;;
    2) log "WARN no handoff of its own: .latest.$sid is not a plain file — left where it is" ;;
  esac
fi

# The handoff is done (or was written by the session): from here until /compact
# lands, the compaction is owed.
compact_owed=1

# 2) compact (only when idle). The awaiting-human deferral comes first, as before.
# A compact-only cycle has just read the pane idle at the pre-send gate and ran
# no turn since: it does not read again, and the composer guard covers the gap.
compact_busy=0
if [ "$DRY" = 1 ]; then
  pane_busy && compact_busy=1   # one read, no wait, so the log shows what armed would do
elif [ "$compact_only" = 0 ]; then
  wait_pane_idle "$COMPACT_IDLE_WAIT" || compact_busy=1
fi
if [ "$compact_busy" = 1 ]; then
  [ "$DRY" = 0 ] && mux_awaiting_human && defer_awaiting "before /compact"
  keep_compaction
fi
t1=$(date +%s)
send "/compact"
compact_owed=0
if [ "$DRY" = 0 ]; then
  # Codex versions that present a compact confirmation remain idle/blocked at a
  # prompt rather than emitting SessionStart. Confirm only when the visible pane
  # contains an explicit compact/summarize question; never send Enter blindly.
  if [ "$runtime" = codex ]; then
    confirm_deadline=$(( $(date +%s) + ${AUTODEV_CODEX_CONFIRM_WAIT:-5} ))
    while [ "$(date +%s)" -lt "$confirm_deadline" ]; do
      [ -f "$STATE/$sid.compacted" ] && break
      compact_prompt=$(mux_capture | tail -30)
      if printf '%s\n' "$compact_prompt" | grep -Eiq \
        'confirm.*compact|compact.*context|summari[sz]e.*(chat|context)|press enter.*compact'; then
        mux_send_key --own-prompt Enter   # the dialog our own /compact just opened
        log "confirmed Codex /compact prompt"
        break
      fi
      sleep 1
    done
  fi
  # The deadline counts from t1, before the send: a slow send can use it all up.
  # Look once even then (see wait_turn_done).
  deadline=$(( t1 + WAIT_COMPACT )); ok=0
  while :; do
    compaction_since "$t1" && { ok=1; break; }
    [ "$(date +%s)" -lt "$deadline" ] || break
    sleep "$COMPACT_POLL"
  done
  # The wait ended before the compaction did. The compaction may still end, and
  # then the reload must be the first line in (I-1201): leave <sid>.reload-owed,
  # which the next watcher promotes to reload-pending once <sid>.compacted is
  # newer than t1. This timeout is not counted as an abort: the seat is slow,
  # not wedged, and a count that reached MAX_ABORTS would stop the sweep
  # driving the very seat that owes the reload. The abort is counted when the
  # marker expires with no compaction (settle_reload_owed); that run sends
  # nothing more, so the sweep's abort limit stops a seat that never compacts.
  if [ "$ok" != 1 ]; then
    owed_why="/compact did not complete within ${WAIT_COMPACT}s"
    prepare_reload_line
    save_reload_owed "$t1" || {
      log "ERROR could not save reload-owed after the compaction wait"
      abort_cycle "$owed_why"
    }
    # One more look, after the write: a compaction that ended between the last
    # look and the write is served now, in this cycle.
    if compaction_since "$t1" && promote_reload_owed; then
      ok=1
      log "compaction completed just after the wait; reload-owed promoted in-cycle"
    else
      note_last_abort "$owed_why; reload owed"
      date +%s > "$cdf"
      log "ABORT $owed_why — reload-owed saved; the reload goes in first once the compaction ends (not counted as an abort)"
      exit 0
    fi
  fi
  compacted_at=$(date +%s)
  log "compaction completed"
  # A compact-request filed before this compaction landed asked for exactly what
  # just happened. The usual source is the handoff skill running
  # `request-handoff.sh --compact-only` inside the /handoff turn we drove: its
  # mid-cycle deferral tests our lock pid with `kill -0`, which cannot see this
  # process from a sandboxed session (separate PID namespace), so it files the
  # marker anyway. Left in place, it fires a second /compact on the freshly
  # reloaded session once the cooldown lapses. Drop it here, where the cycle
  # knows it compacted. A request filed after the compaction completed is a new
  # ask and stays. Compare against the .compacted file's mtime with `-newer`, not
  # against the epoch second it contains, which ties with a request filed in the
  # compaction's own second. Drop only when the stamp is strictly newer: an equal
  # mtime (one coarse clock tick) cannot be ordered, and keeping it costs at most a
  # spare /compact where dropping a real ask parks the session. Claim the marker by
  # rename first, so a request filed between the check and the delete is never the
  # one deleted.
  done_stamp="$STATE/$sid.compacted"; claim="$creq.claim.$$"
  if [ -f "$done_stamp" ] && mv "$creq" "$claim" 2>/dev/null; then
    if [ -n "$(find "$done_stamp" -newer "$claim" 2>/dev/null)" ]; then
      rm -f "$claim" 2>/dev/null
      log "DROP compact-request filed during this cycle (superseded by this /compact)"
    else
      mv -n "$claim" "$creq" 2>/dev/null; rm -f "$claim" 2>/dev/null
    fi
  fi
fi

# Send the reload line. A redraw refusal soon after the compaction is retried
# here, under this cycle's lock, until the pane settles (I-1090); see
# RELOAD_REDRAW_*. Before each try the marker's retirement is checked again,
# under the lock, since a newer request, handoff or proved turn may have come
# in during the wait. Any other refusal, or a redraw that outlasts the limit,
# defers to the sweep with the marker kept, exactly as a first refusal did.
send_reload(){
  local tries=0 deadline retired first_why at_deadline=0 used
  send_redraw_ok=0
  [ "$DRY" = 0 ] && [ $(( $(date +%s) - ${compacted_at:-0} )) -le "$RELOAD_REDRAW_WINDOW" ] &&
    send_redraw_ok=1
  send "$pending_reload_line" && { send_redraw_ok=0; return 0; }
  first_why=$MUX_COMPOSER_WHY
  deadline=$(( $(date +%s) + RELOAD_REDRAW_SPAN ))
  log "RELOAD refused as a redraw (why=$first_why) $(( $(date +%s) - compacted_at ))s after compaction — retrying in this cycle once the pane settles (up to $RELOAD_REDRAW_TRIES tries over ${RELOAD_REDRAW_SPAN}s)"
  # A try starts only if its gap, the settle reads and the guard's quiet wait
  # all fit before the deadline; the bound is checked again just before the
  # send, since the reads can run long.
  while [ "$tries" -lt "$RELOAD_REDRAW_TRIES" ]; do
    if [ $(( $(date +%s) + RELOAD_REDRAW_GAP + RELOAD_SETTLE_GAP + RELOAD_SEND_WAIT )) -gt "$deadline" ]; then
      at_deadline=1
      break
    fi
    sleep "$RELOAD_REDRAW_GAP"
    tries=$(( tries + 1 ))
    if ! pane_settled; then
      log "RELOAD redraw try $tries/$RELOAD_REDRAW_TRIES: pane not settled (status=$(mux_status 2>/dev/null))"
      continue
    fi
    if [ ! -f "$reload_marker" ]; then
      send_redraw_ok=0
      log "DROP reload in-cycle: its reload-pending marker was removed during the wait"
      return 0
    fi
    retired=$(reload_marker_retire_reason "$STATE" "$AUTODEV_HOME/handoffs" "$sid" "$reload_marker" || true)
    case "$retired" in
      new-handoff-request)
        rm -f "$reload_marker" 2>/dev/null; send_redraw_ok=0
        log "DROP reload-pending: a newer handoff request superseded it (in-cycle redraw retry)"
        return 0 ;;
      new-handoff|completed-turn)
        rm -f "$reload_marker" 2>/dev/null; send_redraw_ok=0
        log "DROP reload-pending: superseded by $retired (in-cycle redraw retry)"
        return 0 ;;
    esac
    if [ $(( $(date +%s) + RELOAD_SEND_WAIT )) -gt "$deadline" ]; then
      log "RELOAD redraw try $tries/$RELOAD_REDRAW_TRIES: pane settled, but a send now would land past the ${RELOAD_REDRAW_SPAN}s deadline — not sending"
      at_deadline=1
      break
    fi
    log "RELOAD redraw try $tries/$RELOAD_REDRAW_TRIES: pane settled, sending"
    # The estimate above counts only the sleeps; the guard's reads can run
    # past it, so the guard itself refuses once the deadline has passed, just
    # before the keys (MUX_SEND_DEADLINE).
    if MUX_SEND_DEADLINE=$deadline send "$pending_reload_line"; then
      send_redraw_ok=0
      log "RELOAD sent in-cycle after $tries redraw tries"
      return 0
    fi
    if [ "${MUX_REFUSAL_REASON:-}" = deadline ] && [ "${MUX_LINE_STAGED:-0}" = 1 ]; then
      # tmux: past the deadline after the literal; send() saved it as staged.
      log "RELOAD redraw try $tries/$RELOAD_REDRAW_TRIES: deadline passed before Enter; text left staged"
      at_deadline=1
      break
    elif [ "${MUX_REFUSAL_REASON:-}" = deadline ]; then
      log "RELOAD redraw try $tries/$RELOAD_REDRAW_TRIES: deadline passed during the send guard; not sending"
      at_deadline=1
      break
    fi
  done
  send_redraw_ok=0
  used=$(( $(date +%s) - (deadline - RELOAD_REDRAW_SPAN) ))
  if [ "$at_deadline" = 1 ]; then
    log "RELOAD redraw retry gave up at the deadline after $tries tries (${used}s of ${RELOAD_REDRAW_SPAN}s used)"
  else
    log "RELOAD redraw retry gave up after $tries tries (${used}s of ${RELOAD_REDRAW_SPAN}s used)"
  fi
  # The reload is still owed for the redraw that refused it; a deadline stop
  # is no new reason, so the deferral names that redraw as the other stops do.
  if [ "${MUX_REFUSAL_REASON:-}" = deadline ]; then
    MUX_REFUSAL_REASON=composer-busy MUX_COMPOSER_WHY=$first_why MUX_COMPOSER_CLASS="" MUX_COMPOSER_SAW=""
  fi
  defer_awaiting "refused [$pending_reload_line] (redraw retry exhausted)"
}

# 3) reload, directly. No idle wait and no other send between the compaction and
# the reload line (I-1009): either one opened a window in which another
# sender's line could start the first post-compaction turn. The send guard
# (mux_send_line) still refuses a dialog or a person's typing; a refusal saves
# the reload as reload-pending for the sweep to retry.
#
# Reload from THIS session's own pointer, and only from it.
#
# ~/agents/handoffs/.latest is a single machine-wide, last-writer-wins file. On a
# box running ~25 concurrent sessions it names whichever session handed off most
# recently — almost never us. Falling back to it (or to "the newest handoff in
# the directory") is exactly how a worker comes back from compaction running
# someone else's mission while its pane still reads perfectly healthy, silently
# ending whatever it was actually monitoring. A missing pointer must therefore
# fail closed: no handoff is strictly better than another session's handoff.
prepare_reload_line
post_compaction=1
[ "$reload_has_handoff" = 1 ] ||
  log "WARN reloaded with no per-session pointer (.latest.$sid) — sent the fail-closed prompt"
t2=$(date +%s)
send_reload
post_compaction=0

# 4) stamp cooldown. (An explicit request was already consumed at TRIGGER, so
#    nothing to clean up here.) A completed cycle clears the consecutive-abort
#    counter, the last abort reason and any stuck flag the sweeper raised.
date +%s > "$cdf"
rm -f "$STATE/$sid.abort-count" "$STATE/$sid.stuck" "$STATE/$sid.last-abort" 2>/dev/null

# 5) re-assert the session name (compaction can reset the display title) once the
#    reload turn is over, so the rename never stands between /compact and the
#    reload. tmux only: herdr gives no session name.
if [ -n "$SESSION_NAME" ]; then
  if [ "$DRY" = 1 ] || wait_turn_done "$t2" "$WAIT_IDLE"; then
    send "/rename $SESSION_NAME"
  else
    log "SKIP /rename: the reload turn did not finish within ${WAIT_IDLE}s"
  fi
fi
log "CYCLE COMPLETE ($reason, dry=$DRY)"
exit 0
