#!/usr/bin/env bash
# auto-handoff-sweep.sh — the LEVEL trigger for the auto-handoff watcher.
#
# Driven by a systemd user timer (or cron) every few minutes. NEVER by a Claude
# Code hook — that is the entire point of this script.
#
# auto-handoff-watch.sh is EDGE-triggered: cc-stop-hook.sh launches it once per
# turn end, it evaluates once, and it exits. The condition it guards, however,
# is a LEVEL: "this session is parked with a full context". A parked session
# emits no further turn-end edges, and an idle session's context % never rises,
# so any evaluation that declines to act — DEFER (busy pane), ABORT (/handoff or
# /compact unconfirmed), SKIP (cooldown, cycle lock) — is FINAL. The session then
# waits forever for a watcher that will never run again. The request marker makes
# this worse, not better: it is consumed before the sends, so an aborted cycle
# leaves no trigger behind at all.
#
# cc-stall-watchdog.sh already learned this lesson ("NEVER by a Claude Code hook:
# hook-driven watchers only wake when a turn ends, which is exactly the blind spot
# that produced 36 h stalls"). This is that same lesson applied to auto-handoff.
#
# The sweeper makes NO decisions of its own. It applies a cheap prefilter,
# confirms the pane is live and still OURS, then re-invokes the real watcher —
# which re-applies every safety gate exactly as it does from the Stop hook.
# Anything this script gets wrong, the watcher still refuses.
#
# Dead sessions accumulate in ~/agents/state by the thousand and must cost
# nothing. The main loop passes one by before it starts any program for it
# (passed_by): nothing is pending or flagged, its files are all older than
# DEAD_SESSION_HOURS, and its pane is not in this pass's pane listing. A parked
# session is never passed by: its files may be days old, but its pane is still
# listed. When there is no good listing, nobody is passed by.

set -u

: "${AUTODEV_HOME:=$HOME/agents}"; export AUTODEV_HOME
STATE="$AUTODEV_HOME/state"
LOGDIR="$AUTODEV_HOME/logs"
LOG="$LOGDIR/auto-handoff.log"
mkdir -p "$STATE" "$LOGDIR" 2>/dev/null

log(){ printf '%s [%s] %s\n' "$(date +'%Y.%m.%d %H.%M.%S')" "$1" "$2" >> "$LOG"; }

positive_integer_or_default(){
  local value=$1 fallback=$2
  case "$value" in ''|*[!0-9]*) printf '%s\n' "$fallback"; return ;; esac
  while [ "${value#0}" != "$value" ]; do value=${value#0}; done
  if [ -z "$value" ] || [ "${#value}" -gt 9 ]; then value=$fallback; fi
  printf '%s\n' "$value"
}

snapshot_failed(){
  local marker="$STATE/.herdr-panes.failing"
  if ( umask 077; set -o noclobber; : > "$marker" ) 2>/dev/null; then
    log "-" "HERDR snapshot failed: $1"
  elif [ ! -e "$marker" ]; then
    log "-" "HERDR snapshot failed: $1"
  fi
  return 0
}

snapshot_recovered(){
  local marker="$STATE/.herdr-panes.failing"
  if [ -f "$marker" ] && rm -f "$marker" 2>/dev/null; then
    log "-" "HERDR snapshot RECOVERED"
  fi
  return 0
}

publish_herdr_panes(){
  local herdr_cmd
  if [ -n "${MUX_HERDR:-}" ]; then
    herdr_cmd=$MUX_HERDR
  elif herdr_cmd=$(command -v herdr 2>/dev/null); then
    :
  elif [ -x "$HOME/.local/bin/herdr" ]; then
    herdr_cmd="$HOME/.local/bin/herdr"
  else
    return 0
  fi
  HERDR_PRESENT=1   # session_live: an unlisted herdr may host an unbound session

  local timeout_cmd
  if ! timeout_cmd=$(command -v timeout 2>/dev/null); then
    snapshot_failed "timeout command unavailable"
    return 0
  fi

  local pane_json captured_at snapshot_json snapshot tmp timeout_seconds
  snapshot="$STATE/herdr-panes.json"
  timeout_seconds=$(positive_integer_or_default "${AUTODEV_HERDR_TIMEOUT:-10}" 10)
  if ! pane_json=$("$timeout_cmd" -k 5 "$timeout_seconds" "$herdr_cmd" pane list 2>/dev/null); then
    snapshot_failed "pane list command failed"
    return 0
  fi
  if ! captured_at=$(date -u +'%Y-%m-%dT%H:%M:%SZ' 2>/dev/null); then
    snapshot_failed "could not capture pane list timestamp"
    return 0
  fi
  if ! printf '%s\n' "$pane_json" | jq -e '.result.panes | type == "array"' >/dev/null 2>&1; then
    snapshot_failed "could not validate pane list JSON"
    return 0
  fi
  if ! snapshot_json=$(printf '%s\n' "$pane_json" | jq -e --arg captured_at "$captured_at" '. + {captured_at: $captured_at}' 2>/dev/null); then
    snapshot_failed "could not add pane list timestamp"
    return 0
  fi

  if ! tmp=$(mktemp "$STATE/.herdr-panes.json.XXXXXX" 2>/dev/null); then
    snapshot_failed "could not create temporary file"
    return 0
  fi
  if ! printf '%s\n' "$snapshot_json" > "$tmp" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null
    snapshot_failed "could not write temporary file"
    return 0
  fi
  if ! chmod 600 "$tmp" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null
    snapshot_failed "could not set file mode"
    return 0
  fi
  if ! mv -f "$tmp" "$snapshot" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null
    snapshot_failed "could not publish snapshot"
    return 0
  fi
  PANES_PUBLISHED=1   # this run's listing: session_live reads it
  PASS_PANES=$pane_json   # read_pass_facts: another pass may replace the file
  snapshot_recovered
}

PANES_PUBLISHED=0
PASS_PANES=""
HERDR_PRESENT=0
publish_herdr_panes
FLAGS_CLEARED_HERE=0
shopt -s nullglob
FLAGS_AT_START=$(for f in "$STATE"/*.unreachable; do s=${f##*/}; printf '%s\n' "${s%.unreachable}"; done)
shopt -u nullglob

_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$_HERE/lock-lib.sh" ] && . "$_HERE/lock-lib.sh" || exit 0
[ -f "$_HERE/mux-lib.sh" ] && . "$_HERE/mux-lib.sh"
[ -f "$_HERE/request-lib.sh" ] && . "$_HERE/request-lib.sh"
[ -f "$_HERE/threshold-lib.sh" ] && . "$_HERE/threshold-lib.sh" || exit 0
# limit-lib.sh: whether a session's usage-limit wait is still active (a stale
# <sid>.limit-wait is ignored and removed). Without it, fall back to presence.
[ -f "$_HERE/limit-lib.sh" ] && . "$_HERE/limit-lib.sh"
# alert-lib.sh: the covered-pane Slack line, and the label and Slack send of the others.
[ -f "$_HERE/alert-lib.sh" ] && . "$_HERE/alert-lib.sh" || exit 0
command -v autodev_limit_wait_active >/dev/null 2>&1 ||
  autodev_limit_wait_active(){ [ -f "$1/$2.limit-wait" ]; }
# Never let a missing lib make every request look stale: fall back to "exists".
command -v request_valid >/dev/null 2>&1 || request_valid(){ [ -f "${5:-$1/$3.$4}" ]; }
command -v remove_stale_request >/dev/null 2>&1 || remove_stale_request(){ return 1; }
WATCH="$_HERE/auto-handoff-watch.sh"
[ -x "$WATCH" ] || exit 0
command -v mux_init >/dev/null 2>&1 || exit 0

# These MUST match auto-handoff-watch.sh. The sweeper only prefilters; every one
# of these is re-checked authoritatively by the watcher itself. The handoff line
# (35%, or a Persona seat's token line) is shared through threshold-lib.sh.
COOLDOWN=900
# A request is never expired by age (see request-lib.sh). A request pending this
# long with the watcher only ever DEFERring is stuck, and the user is paged once.
PAGE_AFTER=1800
# Opportunistic "compact while the cache is already cold" trigger — see
# auto-handoff-watch.sh for the full rationale. Compacting once the cache has
# already expired turns an already-owed full-context prefix rewrite into a
# rewrite of the small compacted context instead, at zero incremental cost.
# COLD_MIN and CACHE_TTL MUST match auto-handoff-watch.sh; a divergence
# between the two would be silent. The watcher alone can never observe this
# condition (at turn end idle_age is ~0) — only this sweeper, polling a
# parked/idle session later, can see idle_age >= CACHE_TTL.
COLD_MIN=25
CACHE_TTL=300
# After this many consecutive aborted cycles, stop retrying and mark the session
# stuck (the status line surfaces it) rather than typing /compact at a wedged
# pane every few minutes forever.
MAX_ABORTS=5
# The threshold alone must stop a busy session: the gate keys on a request file
# and the watcher only types into an idle pane, so a session that crosses
# its handoff line inside one long turn and never files its own request would run on
# until the turn ends. Past BUSY_MIN minutes of continuous work the sweep files
# the request for it. Anything but a positive integer falls back to the default
# (never to "off" or "immediately").
BUSY_MIN=$(positive_integer_or_default "${AUTODEV_BUSY_MINUTES:-20}" 20)
# Continuity: the sweep is the only observer, so two observations further apart
# than this (a skipped sweep, a stopped timer) do not prove the pane stayed busy.
BUSY_GAP=$(positive_integer_or_default "${AUTODEV_BUSY_GAP:-600}" 600)
# A dead session is only one whose watcher heartbeat and context reading are
# both old AND whose pane is absent from a fresh successful backend listing.
DEFAULT_DEAD_SESSION_HOURS=24
DEAD_SESSION_HOURS=$(positive_integer_or_default "${AUTODEV_DEAD_SESSION_HOURS:-$DEFAULT_DEAD_SESSION_HOURS}" "$DEFAULT_DEAD_SESSION_HOURS")
[ "$DEAD_SESSION_HOURS" -le 87600 ] || DEAD_SESSION_HOURS=$DEFAULT_DEAD_SESSION_HOURS
DEAD_SESSION_AGE=$(( DEAD_SESSION_HOURS * 3600 ))
# One sweep may send a few detailed pages, then one summary for the rest.
DEFAULT_PAGE_BUDGET=3
PAGE_BUDGET=$(positive_integer_or_default "${AUTODEV_PAGE_BUDGET:-$DEFAULT_PAGE_BUDGET}" "$DEFAULT_PAGE_BUDGET")
[ "$PAGE_BUDGET" -le 100 ] || PAGE_BUDGET=$DEFAULT_PAGE_BUDGET

# Global kill switch beats everything.
[ -f "$STATE/disable-auto-compact" ] && exit 0

now=$(date +%s)
mtime(){ date -r "$1" +%s 2>/dev/null || echo 0; }
fresh(){ [ -f "$1" ] && [ "$(( now - $(mtime "$1") ))" -le "$2" ]; }

# The page functions can run in a flock subshell. Keep sweep-wide counts in a
# private temporary file so those updates are visible to the parent sweep.
PAGE_COUNT_FILE="$STATE/.page-count.$$"
PAGE_COUNT_READY=1
if ! printf '0 0\n' > "$PAGE_COUNT_FILE" 2>/dev/null; then
  PAGE_COUNT_READY=0
  log "-" "PAGE-SKIP cannot initialize per-sweep page budget; continuing without pages"
else
  trap 'rm -f "$PAGE_COUNT_FILE"' EXIT
fi

page_count_read(){
  [ "$PAGE_COUNT_READY" = 1 ] || return 1
  local detailed=0 summarized=0
  read -r detailed summarized < "$PAGE_COUNT_FILE" 2>/dev/null || true
  case "$detailed$summarized" in ''|*[!0-9]*) detailed=0; summarized=0 ;; esac
  PAGE_DETAILED_COUNT=$detailed
  PAGE_SUMMARY_COUNT=$summarized
}
page_count_write(){ [ "$PAGE_COUNT_READY" = 1 ] && printf '%s %s\n' "$1" "$2" > "$PAGE_COUNT_FILE" 2>/dev/null; }

# A missing pane is proven only by a fresh successful listing for its backend.
# mux_pane_live alone cannot distinguish absence from an unavailable backend.
pane_absence_proven(){
  local sid=$1 timeout_cmd listing timeout_seconds
  mux_init "$sid" || return 1
  timeout_seconds=$(positive_integer_or_default "${AUTODEV_HERDR_TIMEOUT:-10}" 10)
  case "$MUX" in
    herdr)
      command -v timeout >/dev/null 2>&1 || return 1
      timeout_cmd=$(command -v timeout) || return 1
      listing=$("$timeout_cmd" -k 5 "$timeout_seconds" "$MUX_HERDR" pane list 2>/dev/null) || return 1
      printf '%s\n' "$listing" | jq -e --arg pane "$PANE" \
        '.result.panes | type == "array" and all(.[]; (.pane_id | type) == "string") and ([.[] | select(.pane_id == $pane)] | length == 0)' \
        >/dev/null 2>&1
      ;;
    tmux)
      command -v timeout >/dev/null 2>&1 || return 1
      timeout_cmd=$(command -v timeout) || return 1
      listing=$("$timeout_cmd" -k 5 "$timeout_seconds" tmux list-panes -a -F '#{pane_id}' 2>/dev/null) || return 1
      if [ -n "$listing" ] && printf '%s\n' "$listing" | grep -Ev '^%[0-9]+$' | grep -q .; then return 1; fi
      ! printf '%s\n' "$listing" | grep -qxF -- "$PANE"
      ;;
    *) return 1 ;;
  esac
}

PENDING_MARKERS="handoff-request compact-request reload-pending reload-attempt reload-owed"
has_pending_marker(){
  local sid=$1 kind
  for kind in $PENDING_MARKERS; do
    [ -f "$STATE/$sid.$kind" ] && return 0
  done
  return 1
}

dead_session_eligible(){
  local sid=$1 hb="$STATE/$1.heartbeat" ctx="$STATE/$1.ctx"
  has_pending_marker "$sid" || return 1
  [ -f "$hb" ] && [ -f "$ctx" ] || return 1
  [ "$(( now - $(mtime "$hb") ))" -ge "$DEAD_SESSION_AGE" ] || return 1
  [ "$(( now - $(mtime "$ctx") ))" -ge "$DEAD_SESSION_AGE" ] || return 1
  pane_absence_proven "$sid"
}

# Take the per-session cycle lock only when its directory does not already
# exist. The watcher owns stale-lock reclamation; a sweep never removes a lock.
cycle_lock_take(){ # $1 = cycle lock path
  autodev_lock_publish "$1" "$$"
}

cycle_lock_release(){ # $1 = cycle lock path; release only our recorded lock
  autodev_lock_release_owned "$1" "$$"
}

cycle_lock_block_reason(){ # $1 = cycle lock path
  local lpid
  autodev_lock_path_present "$1" || { printf 'could not create lock'; return; }
  autodev_lock_read_owner "$1"
  lpid=$lock_owner_pid
  if [ -n "$lpid" ] && kill -0 "$lpid" 2>/dev/null; then
    printf 'held by live pid %s' "$lpid"
  elif [ -n "$lock_owner_value" ]; then
    printf 'present with stale pid %s' "$lock_owner_value"
  else
    printf 'present without pid file'
  fi
}

# Page once for <sid>'s <kind> request. Serialised per session: two sweeps can
# overlap (timer tick while a slow one runs), and both would otherwise read
# "not paged yet". The identity is re-read under the lock.
page_stuck(){
  local sid=$1 kind=$2 rf key age
  rf="$STATE/$sid.$kind"
  # Without flock (or with AUTODEV_NO_FLOCK=1) two overlapping sweeps could still
  # both page; sequential sweeps are deduped by .paged either way.
  if [ -n "${AUTODEV_NO_FLOCK:-}" ] || ! command -v flock >/dev/null 2>&1; then
    _page_locked "$sid" "$kind"; return
  fi
  (
    flock -n 9 || exit 0
    _page_locked "$sid" "$kind"
  ) 9>"$STATE/$sid.page.lock"
}
_notify_page(){ # $1 sid, $2 message
  local sid=$1 msg=$2
  log "$sid" "PAGE $msg"
  [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "/run/user/$(id -u)/bus" ] &&
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus" && export DBUS_SESSION_BUS_ADDRESS
  local -a runner=(); command -v timeout >/dev/null 2>&1 && runner=(timeout "${AUTODEV_PAGE_TIMEOUT:-10}")
  "${runner[@]}" "${AUTODEV_PAGE_CMD:-notify-send}" "autodev: handoff stuck" "$msg" >/dev/null 2>&1 ||
    log "$sid" "PAGE notify failed — the PAGE line above is the only record; handled once, not retried"
}
_dead_page_locked(){ # $1 sid; caller holds the same per-session page lock as marker pages
  local sid=$1 key msg notify=0
  dead_session_eligible "$sid" || return 0
  [ -f "$STATE/$sid.dead-session.paged" ] && return 0
  page_count_read || return 0
  key="dead-session:$(mtime "$STATE/$sid.heartbeat"):$(mtime "$STATE/$sid.ctx")"
  msg="autodev: dead session $sid has pending markers left behind; inspect and clean them up by hand"
  page_count_read
  local detailed=$PAGE_DETAILED_COUNT summarized=$PAGE_SUMMARY_COUNT
  if [ "$detailed" -lt "$PAGE_BUDGET" ]; then detailed=$(( detailed + 1 )); notify=1; else summarized=$(( summarized + 1 )); fi
  page_count_write "$detailed" "$summarized" || return 0
  if ! printf '%s\n' "$key" > "$STATE/$sid.dead-session.paged" 2>/dev/null; then
    page_count_write "$PAGE_DETAILED_COUNT" "$PAGE_SUMMARY_COUNT" || true
    log "$sid" "PAGE-SKIP cannot record dead-session page — not paging"
    return 0
  fi
  if [ "$notify" = 1 ]; then _notify_page "$sid" "$msg"; fi
}
page_dead_session(){
  local sid=$1
  if [ -n "${AUTODEV_NO_FLOCK:-}" ] || ! command -v flock >/dev/null 2>&1; then
    _dead_page_locked "$sid"; return
  fi
  ( flock -n 9 || exit 0; _dead_page_locked "$sid" ) 9>"$STATE/$sid.page.lock"
}
_page_locked(){
  local sid=$1 kind=$2 rf key age msg owner retired pending="" record detailed summarized notify=0
  if [ "$kind" = reload-attempt ]; then rf="$STATE/$sid.reload-attempt"
  else rf="$STATE/$sid.$kind"; fi
  [ -f "$rf" ] || return 0
  if [ "$kind" = handoff-request ] || [ "$kind" = compact-request ]; then
    [ -f "$STATE/$sid.deferred" ] &&
      [ "$STATE/$sid.deferred" -nt "$rf" ] || return 0
    [ "$(( now - $(mtime "$rf") ))" -ge "$PAGE_AFTER" ] || return 0
  fi
  if [ "$kind" = reload-pending ] || [ "$kind" = reload-attempt ]; then
    [ "$(( now - $(mtime "$rf") ))" -ge "$PAGE_AFTER" ] || return 0
  fi
  if [ "$kind" = reload-pending ]; then
    # A stale/missing lock owner must not suppress the alert. Recheck inside
    # the page lock: a watcher may have reclaimed it since the sweep's check.
    # A lock held by this sweep is the ordinary cleanup-and-page path.
    autodev_lock_read_owner "$STATE/$sid.cycle.lock"
    if [ -n "$lock_owner_pid" ] && [ "$lock_owner_pid" != "$$" ] &&
       kill -0 "$lock_owner_pid" 2>/dev/null; then return 0; fi
    if [ ! -f "$STATE/$sid.reload-attempt" ]; then
      [ "$(( now - $(mtime "$rf") ))" -ge "$PAGE_AFTER" ] || return 0
      retired=""
      command -v reload_marker_retire_reason >/dev/null 2>&1 &&
        retired=$(reload_marker_retire_reason "$STATE" "$AUTODEV_HOME/handoffs" "$sid" "$rf" || true)
      [ -z "$retired" ] || return 0
    fi
  fi
  # Re-read ownership at the page boundary, under the dedupe lock. A reload
  # for a confirmed reused pane is no longer actionable. Unproved ownership
  # (including an unavailable pane) must still be visible to the user.
  if [ "$kind" = reload-pending ] && mux_init "$sid" && mux_pane_live; then
    owner=$(mux_pane_owner)
    [ -z "$owner" ] || [ "$owner" = "$sid" ] || return 0
  fi
  key="$kind:$(date -r "$rf" +%s%N 2>/dev/null)"
  record="$STATE/$sid.paged.$kind"
  [ "$(cat "$record" 2>/dev/null)" = "$key" ] && return 0
  # Upgrade compatibility: the previous single-slot record may still describe
  # this marker. Read it, but leave it untouched.
  [ "$(cat "$STATE/$sid.paged" 2>/dev/null)" = "$key" ] && return 0
  age=$(( (now - $(mtime "$rf")) / 60 ))
  if [ -f "$STATE/$sid.reload-attempt" ]; then
    [ -f "$STATE/$sid.reload-pending" ] && pending="reload retry"
    [ -f "$STATE/$sid.handoff-request" ] && pending="${pending:+$pending, }handoff-request"
    [ -f "$STATE/$sid.compact-request" ] && pending="${pending:+$pending, }compact-request"
    if [ -n "$pending" ]; then pending=" Pending work also waiting: $pending."; fi
    msg="autodev: tmux input for session $sid may contain staged text after $age min; inspect the pane before submitting anything.$pending"
  elif [ "$kind" = reload-pending ]; then
    msg="autodev: reload for session $sid pending $age min and the watcher keeps deferring (presence, dialog, or busy guard) — inspect the pane and continue it by hand"
  else
    msg="autodev: $kind for session $sid pending $age min and the watcher keeps deferring (busy pane or open prompt) — compact it by hand"
  fi
  # Record BEFORE paging, and refuse to page if the record cannot be kept: an
  # unrecorded page repeats on every sweep.
  page_count_read || return 0
  detailed=$PAGE_DETAILED_COUNT; summarized=$PAGE_SUMMARY_COUNT
  if [ "$detailed" -lt "$PAGE_BUDGET" ]; then detailed=$(( detailed + 1 )); notify=1; else summarized=$(( summarized + 1 )); fi
  if ! page_count_write "$detailed" "$summarized"; then return 0; fi
  if ! printf '%s\n' "$key" > "$record" 2>/dev/null; then
    page_count_write "$PAGE_DETAILED_COUNT" "$PAGE_SUMMARY_COUNT" || true
    log "$sid" "PAGE-SKIP cannot record $record — not paging (would repeat every sweep): $msg"
    return 0
  fi
  if [ "$notify" = 1 ]; then _notify_page "$sid" "$msg"; fi
}

# --- stuck-seat alert: a seat past its line that automation cannot reach -----
# The watcher never types under a menu or overlay. It re-files its request and
# the sweep re-arms it every tick, so the handoff stays queued, but the seat is
# parked until a person clears the screen. Each refusal is recorded in
# <sid>.covered ("<since> <last> <kind>", autodev_cover_record in mux-lib.sh):
# the watcher records a covered screen (menu, login, other) on any seat, and the
# sweep records a pane not owned (owner) or gone (nopane) on a Persona seat,
# whose handoff gate orders no AskUserQuestion menu for any reason, so this alert
# is all that reaches a person. Once a seat past its line has been unreachable
# for more than STUCK_ALERT_AFTER, send one Slack line to the owner and one
# session-lane line to the Method Persona, once per episode.
# <sid>.covered-alert records what was sent for which episode, so a restart
# does not send again; a failed send is recorded there and retried on the next
# tick.
STUCK_ALERT_AFTER=600
# The latest refusal must be this recent: an unreachable seat is retried every
# tick, so an older one says nothing about the pane now.
COVER_FRESH=${AUTODEV_COVER_GAP:-900}
ALERT_LANE_TO=${AUTODEV_ALERT_LANE_TO:-persona:method}

# Alerts are delivered after the loop has re-armed every watcher, so a slow
# Slack or lane send never holds up a handoff. At most ALERT_PARALLEL run at
# once, and none starts once ALERT_BUDGET seconds have passed (the rest retry
# next tick). One alert is bounded by the page-lock wait (10 s) and two sends
# (30 s each), so with these defaults delivery ends inside ~135 s, below the
# 3-minute sweep interval (install.sh SWEEP_EVERY).
ALERT_PARALLEL=$(positive_integer_or_default "${AUTODEV_ALERT_PARALLEL:-}" 4)
ALERT_BUDGET=${AUTODEV_ALERT_BUDGET:-60}
case "$ALERT_BUDGET" in ''|*[!0-9]*) ALERT_BUDGET=60 ;; esac
alert_queue=()
# Seats whose alert the budget skipped last tick go first this tick, so slow
# early sends cannot starve the seats after them (one sid per line).
ALERT_SKIPPED="$STATE/.alert-skipped"

# cover_current <sid>: 0 when the seat's unreachable episode is still current: its
# last refusal is fresh and no compaction came since it began. Sets cov_line,
# cov_since, cov_last and cov_kind.
cover_current(){
  local f="$STATE/$1.covered" comp=0 _rest
  cov_line=""; cov_since=""; cov_last=""; cov_kind=""
  [ -f "$f" ] || return 1
  cov_line=$(head -n1 "$f" 2>/dev/null) || return 1
  read -r cov_since cov_last cov_kind _rest <<< "$cov_line" || return 1
  case "$cov_since" in ''|*[!0-9]*) return 1 ;; esac
  case "$cov_last" in ''|*[!0-9]*) return 1 ;; esac
  case "$cov_kind" in menu|login|other|owner|nopane) ;; *) cov_kind=other ;; esac
  [ $(( now - cov_last )) -le "$COVER_FRESH" ] || return 1
  [ -f "$STATE/$1.compacted" ] && comp=$(head -n1 "$STATE/$1.compacted" 2>/dev/null)
  case "$comp" in ''|*[!0-9]*) comp=0 ;; esac
  [ "$comp" -lt "$cov_since" ]
}

# covered_due <sid>: the file-only half of the alert's checks. 0 when the seat
# is past its line and its unreachable episode is over STUCK_ALERT_AFTER old and
# still current. Sets what cover_current sets and the ctx_* readings.
covered_due(){
  cover_current "$1" && [ $(( now - cov_since )) -gt "$STUCK_ALERT_AFTER" ] || return 1
  # Past its line, or with a compact/handoff request pending over 10 minutes
  # (I-449: a request below the line on a covered pane reached nobody).
  autodev_ctx_over "$STATE" "$1" gt || request_pending_over "$1" 600
}

# request_pending_over <sid> <seconds>: a compact/handoff request no compaction
# has satisfied, older than <seconds>.
request_pending_over(){
  local k f
  for k in compact-request handoff-request; do
    f="$STATE/$1.$k"
    [ -f "$f" ] || continue
    [ -f "$STATE/$1.compacted" ] && [ "$STATE/$1.compacted" -nt "$f" ] && continue
    [ $(( now - $(mtime "$f") )) -ge "$2" ] && return 0
  done
  return 1
}

# note_unreachable <sid> <kind>: the sweep found a seat's herdr pane gone
# (nopane) or not its own (owner). On a seat that the handoff gate has spared
# the menu (a Persona seat, the only kind it spares) since this unreachable
# flag was raised, record the refusal, and queue the alert once its episode is
# due. Other seats keep the gate's menu. Without that proof the session may be
# dead, its request left pending and its pane recycled or closed: such a seat
# stays unreachable at every tick and would page again after every pause of
# the sweep.
note_unreachable(){
  case "$2" in owner|nopane) ;; *) return 0 ;; esac
  # True too when there is no <sid>.spared at all.
  [ "$STATE/$1.unreachable" -nt "$STATE/$1.spared" ] && return 0
  autodev_cover_record "$1" "$2" || log "$1" "ALERT-SKIP cannot record the unreachable pane ($2) in $STATE/$1.covered"
  covered_due "$1" && alert_queue+=("$1")
  return 0
}

# alert_screen_covered <sid>: 0 when the pane is covered right now, judged by
# the watcher's own tests at the send boundary (mux-lib.sh): on a Claude seat,
# no proof that its composer is the bottom-most screen; on any seat, a dialog
# awaiting the human. Needs mux_init.
alert_screen_covered(){
  if [ "$MUX" = herdr ] && [ "$(cat "$STATE/$1.runtime" 2>/dev/null)" = claude ]; then
    mux_screen_present_once || return 0
  fi
  mux_awaiting_human
}

# alert_episode_end <sid> <why>: the seat is reachable and its screen clear, so
# the episode is over (a person closed the cover or gave the pane back). Remove
# <sid>.covered only while it still holds the line read: a refusal recorded
# meanwhile starts its own count.
alert_episode_end(){
  local f="$STATE/$1.covered"
  if [ "$(head -n1 "$f" 2>/dev/null)" = "$cov_line" ] && rm -f "$f" 2>/dev/null; then
    log "$1" "ALERT-CLEAR $2 — episode over, no alert"
  fi
  command -v autodev_needs_owner_clear >/dev/null 2>&1 && autodev_needs_owner_clear "$STATE" "$1"
}

# alert_stuck_now <sid>: read the pane now. Sets al_kind, the reason the alert
# names. 0 = stuck, alert; 1 = no alert now (a turn is running, or the pane is
# lost on a seat that is not a Persona); 2 = the seat is reachable and its
# screen clear, so the episode is over. Ownership is read first: the status and
# screen of a pane that is not ours belong to another session. Needs mux_init.
alert_stuck_now(){
  local owner
  al_kind=""
  if ! mux_pane_live; then
    al_kind=nopane
  else
    # A failed owner read is unknown: no alert now, and the episode goes on.
    owner=$(mux_pane_owner) || return 1
    if [ "$owner" != "$1" ] && { [ -n "$owner" ] || [ "$MUX" = herdr ]; }; then
      al_kind=owner
    fi
  fi
  if [ -n "$al_kind" ]; then
    # Only a Persona seat on herdr was spared the gate's menu for these.
    [ "$MUX" = herdr ] && autodev_persona_seat "$STATE" "$1" && return 0
    return 1
  fi
  mux_working && return 1
  # <sid>.covered outlives a cover the person closed before the watcher's next
  # send: alert only while the screen is still covered.
  alert_screen_covered "$1" || return 2
  case "$cov_kind" in
    menu|login|other) al_kind=$cov_kind ;;
    *) if mux_awaiting_human; then al_kind=menu; else al_kind=other; fi ;;
  esac
  return 0
}

alert_send_lane(){ # $1 text, $2 message id; sets alert_out. QUEUED (75) is success.
  local cmd=${AUTODEV_LANE_CMD:-} rc
  if [ -z "$cmd" ]; then
    cmd=$(command -v session-send 2>/dev/null) || cmd="$HOME/.local/bin/session-send"
  fi
  local -a runner=(); command -v timeout >/dev/null 2>&1 && runner=(timeout "${AUTODEV_ALERT_TIMEOUT:-30}")
  alert_out=$("${runner[@]}" "$cmd" --to "$ALERT_LANE_TO" --from autodev-sweep --id "$2" --wait 1 "$1" 2>&1 </dev/null); rc=$?
  [ "$rc" = 75 ] && rc=0
  return "$rc"
}

_alert_covered_locked(){ # $1 sid; caller holds <sid>.page.lock
  local sid=$1 label text mid rc why nscreen ndesc nkey
  # Re-check under the lock: a send may have landed, or another sweep may have
  # sent the alert, while this one waited.
  covered_due "$sid" || return 0
  alert_record_read "$sid"
  if [ "$al_episode" != "$cov_since" ]; then al_episode=$cov_since; al_slack=""; al_lane=""; fi
  { alert_sent "$al_slack" && alert_sent "$al_lane"; } && return 0   # skips the herdr reads
  alert_stuck_now "$sid"; rc=$?
  if [ "$rc" = 2 ]; then alert_episode_end "$sid" "the pane is reachable and its screen is clear"; return 0; fi
  [ "$rc" = 0 ] || return 0
  # Record before sending: a send whose record cannot be kept would repeat
  # on every tick.
  alert_record_write "$sid" || return 0
  alert_covered_text "$sid" "$al_kind" "$cov_since"
  # shellcheck disable=SC2154  # set by alert_covered_text (alert-lib.sh)
  label=$alert_label text=$alert_text
  # The pane goes on needs-owner.list (one line per session, updated in place):
  # the human is needed, and no menu may be ordered for it.
  if command -v autodev_needs_owner_set >/dev/null 2>&1; then
    # Read the screen only of a pane that is ours (al_kind menu/login/other):
    # another session's screen is never read.
    case "$al_kind" in
      owner)  ndesc="key=- screen=(the pane is not this session's)" ;;
      nopane) ndesc="key=- screen=(no pane)" ;;
      *) nscreen=""; mux_read_screen 80 nscreen 2>/dev/null || nscreen=""
         ndesc=$(printf '%s\n' "$nscreen" | python3 "$_HERE/limit-banner.py" --describe 2>/dev/null) ;;
    esac
    nkey=$(printf '%s' "$ndesc" | sed -n 's/^key=\([^ ]*\) .*/\1/p')
    autodev_needs_owner_set "$STATE" "$sid" "${label//\'/}" "${nkey:-Escape}" "${ndesc#* screen=}" ||
      log "$sid" "ALERT-SKIP cannot write $STATE/needs-owner.list"
  fi
  # One Slack line per episode, shared with the notice of a released request.
  alert_slack_once "$sid" "$text" || return 0
  if ! alert_sent "$al_lane"; then
    # One id per episode: a retry after a timeout resumes the same message.
    mid="m-$(printf '%s:%s' "$sid" "$cov_since" | sha256sum | cut -c1-12)"
    alert_send_lane "autodev: $text" "$mid"; rc=$?
    if [ "$rc" = 0 ]; then
      al_lane="sent $now $mid"; log "$sid" "ALERT lane sent to $ALERT_LANE_TO ($mid)"
    else
      why=$(alert_why "$alert_out" "$rc")
      al_lane="failed $now $why"; log "$sid" "ALERT lane failed: $why — retry next tick"
    fi
    alert_record_write "$sid" || return 0
  fi
}

alert_covered(){ # $1 sid; caller ran mux_init
  local sid=$1
  # A cheap filter only; the locked half repeats every check.
  covered_due "$sid" || return 0
  if [ -n "${AUTODEV_NO_FLOCK:-}" ] || ! command -v flock >/dev/null 2>&1; then
    _alert_covered_locked "$sid"; return 0
  fi
  (
    if ! flock -n 9; then
      log "$sid" "ALERT waiting for the page lock"
      flock -w "${AUTODEV_ALERT_LOCK_WAIT:-10}" 9 || { log "$sid" "ALERT page lock busy — retry next tick"; exit 0; }
    fi
    _alert_covered_locked "$sid"
  ) 9>"$STATE/$sid.page.lock"
}

# alert_deliver_one <sid>: one queued alert, in its own background process. It
# re-resolves the pane and reads the clock anew (the checks and the alert text
# read $now, set here for this call only); alert_stuck_now reads the pane again
# under the lock.
alert_deliver_one(){
  local sid=$1 now
  now=$(date +%s)
  mux_init "$sid" || return 0
  alert_covered "$sid"
}

# alert_order: print the queue, the seats skipped last tick first (in the order
# they were skipped), then the rest in file order.
alert_order(){
  local sid q=" ${alert_queue[*]} " first=" "
  if [ -f "$ALERT_SKIPPED" ]; then
    while IFS= read -r sid; do
      case "$sid" in ""|*[!A-Za-z0-9._-]*) continue ;; esac
      case "$q" in *" $sid "*) ;; *) continue ;; esac
      case "$first" in *" $sid "*) continue ;; esac
      first="$first$sid "; printf '%s\n' "$sid"
    done < "$ALERT_SKIPPED"
  fi
  for sid in "${alert_queue[@]}"; do
    case "$first" in *" $sid "*) continue ;; esac
    first="$first$sid "; printf '%s\n' "$sid"
  done
}

# alert_deliver: run the queued alerts in the background. Called after the loop.
alert_deliver(){
  local sid pid start=$SECONDS n skipped="" tmp="$ALERT_SKIPPED.tmp.$$"
  local -a pids=() order=()
  mapfile -t order < <(alert_order)
  for sid in "${order[@]}"; do
    while :; do
      n=0
      for pid in "${pids[@]}"; do kill -0 "$pid" 2>/dev/null && n=$(( n + 1 )); done
      [ "$n" -lt "$ALERT_PARALLEL" ] && break
      sleep 0.2
    done
    if [ $(( SECONDS - start )) -ge "$ALERT_BUDGET" ]; then
      log "$sid" "ALERT-SKIP the sweep's alert budget (${ALERT_BUDGET}s) is spent — retry next tick, first in line"
      skipped="$skipped$sid"$'\n'
      continue
    fi
    alert_deliver_one "$sid" </dev/null &
    pids+=("$!")
  done
  if [ -n "$skipped" ]; then
    { printf '%s' "$skipped" > "$tmp" && mv -f "$tmp" "$ALERT_SKIPPED"; } 2>/dev/null || rm -f "$tmp" 2>/dev/null
  else
    rm -f "$ALERT_SKIPPED" 2>/dev/null
  fi
  # Only the alert processes: the watchers this sweep launched are not waited for.
  [ "${#pids[@]}" -eq 0 ] || wait "${pids[@]}" 2>/dev/null
  return 0
}

# --- episode alarms (I-1009): a compaction that does not land ---------------
# Two alarms, one notice each per episode, through the stuck-seat alert's
# route: one Slack line to the owner (alert_send_slack, the cc-comm channel)
# and one session-lane line to the Method Persona (ALERT_LANE_TO). Each names
# the last reason a cycle stopped short of its compaction (<sid>.last-abort,
# written by the watcher) and the seat's tab.
#   overshoot     a seat more than OVERSHOOT_TOKENS past its handoff line
#                 (OVERSHOOT_TOKENS_1M on a 1M-context seat). The episode is the
#                 seat's last compaction stamp (<sid>.compacted): it ends when
#                 the seat compacts.
#   compact-wait  a compact-request pending more than COMPACT_WAIT_ALERT
#                 seconds, or a pending request of either kind that the handoff
#                 gate released (<sid>.gate-released.<key>, I-1485), whichever
#                 comes first. The episode is the request's mtime: the watcher's
#                 re-file restores it, and compaction consumes the request.
#                 A released request on a covered pane is one matter with the
#                 stuck-seat alert: on each route, a line that one of the two sent
#                 counts for the other.
# <sid>.<kind>-alert records an episode: "episode=<key>", "slack=<state>",
# "lane=<state>" (states as in alert-lib.sh); a failed send is retried on the
# next tick, a sent one never again in that episode.
OVERSHOOT_TOKENS=100000
OVERSHOOT_TOKENS_1M=300000
OVERSHOOT_WIN_1M=1000000
OVERSHOOT_WIN_DEFAULT=200000   # a reading with no win= (older status line, Codex)
# Only a reading this recent counts: the status line rewrites <sid>.ctx while
# the seat works, and a closed seat's last reading stays on disk for good.
OVERSHOOT_FRESH=3600
COMPACT_WAIT_ALERT=1800
episode_queue=()   # "<kind> <sid>"

# overshoot_measure <sid>: 1 with no usable reading. Sets os_tok, os_win,
# os_line_tok, os_limit and os_over (tokens past the line, may be negative).
# The line is the one the watcher uses (threshold-lib.sh): the token line on a
# Persona seat, else the percent line of the window.
# shellcheck disable=SC2154  # ctx_* are set by autodev_ctx_over (threshold-lib.sh)
overshoot_measure(){
  local win tok line_tok rc
  autodev_ctx_over "$STATE" "$1" gt; rc=$?
  [ "$rc" = 2 ] && return 1
  win=$ctx_win
  case "$win" in ''|0|*[!0-9]*) win=$OVERSHOOT_WIN_DEFAULT ;; esac
  tok=$ctx_tok
  [ -n "$tok" ] || tok=$(awk -v p="$ctx_pct" -v w="$win" 'BEGIN{printf "%d", p * w / 100}')
  if [ "$ctx_rule" = tokens ]; then
    line_tok=$ctx_line
  else
    line_tok=$(awk -v p="$ctx_line" -v w="$win" 'BEGIN{printf "%d", p * w / 100}')
  fi
  case "$tok$line_tok" in ''|*[!0-9]*) return 1 ;; esac
  os_limit=$OVERSHOOT_TOKENS
  [ "$win" -ge "$OVERSHOOT_WIN_1M" ] && os_limit=$OVERSHOOT_TOKENS_1M
  os_tok=$tok os_win=$win os_line_tok=$line_tok os_over=$(( tok - line_tok ))
}

# episode_key <kind> <sid>: the episode this alarm belongs to. For compact-wait it
# is the time, in seconds, of the request that wait_request found.
episode_key(){
  local c=0
  case "$1" in
    overshoot) [ -f "$STATE/$2.compacted" ] && c=$(head -n1 "$STATE/$2.compacted" 2>/dev/null) ;;
    compact-wait) c=${wait_key%?????????} ;;
  esac
  case "$c" in ''|*[!0-9]*) c=0 ;; esac
  printf '%s\n' "$c"
}

episode_record_read(){ # $1 kind, $2 sid; sets ep_episode, ep_slack, ep_lane
  local key val
  ep_episode=""; ep_slack=""; ep_lane=""
  [ -f "$STATE/$2.$1-alert" ] || return 0
  while IFS='=' read -r key val; do
    case "$key" in
      episode) ep_episode=$val ;;
      slack) ep_slack=$val ;;
      lane) ep_lane=$val ;;
    esac
  done < "$STATE/$2.$1-alert"
}
episode_record_write(){ # $1 kind, $2 sid; writes ep_episode, ep_slack, ep_lane
  local rec="$STATE/$2.$1-alert" tmp="$STATE/$2.$1-alert.tmp.$$"
  { printf 'episode=%s\nslack=%s\nlane=%s\n' "$ep_episode" "$ep_slack" "$ep_lane" > "$tmp" &&
    mv -f "$tmp" "$rec"; } 2>/dev/null && return 0
  rm -f "$tmp" 2>/dev/null
  log "$2" "$(episode_tag "$1")-SKIP cannot record $rec — no send until it can be recorded"
  return 1
}
episode_tag(){ case "$1" in overshoot) echo OVERSHOOT ;; *) echo COMPACT-WAIT ;; esac; }

# 0 when this episode's notice is not yet settled on both routes.
episode_unsettled(){ # $1 kind, $2 sid
  episode_record_read "$1" "$2"
  [ "$ep_episode" = "$(episode_key "$1" "$2")" ] && alert_sent "$ep_slack" && alert_sent "$ep_lane" &&
    return 1
  return 0
}

# overshoot_due <sid>: 0 when the seat is past its line by more than its limit
# on a fresh reading taken since its last compaction, the watcher is armed (a
# dry run compacts nothing, so it alarms nothing), and this episode's notice is
# not yet settled on both routes. File reads only.
overshoot_due(){
  [ -f "$STATE/auto-handoff.armed" ] || return 1
  fresh "$STATE/$1.ctx" "$OVERSHOOT_FRESH" || return 1
  # A reading from before the seat's last compaction is the old context.
  [ "$STATE/$1.compacted" -nt "$STATE/$1.ctx" ] && return 1
  overshoot_measure "$1" || return 1
  [ "$os_over" -gt "$os_limit" ] || return 1
  episode_unsettled overshoot "$1"
}

# wait_request <sid>: the request that the compact-wait notice is about: the newest
# pending one that the gate released, else the compact-request. Sets wait_kind,
# wait_key (its mtime in ns, the gate's key) and wait_claim (the gate's file, empty
# when it is not released). 1 when no valid request is pending (a compact-request
# needs its handoff pointer, and no compaction may be newer).
wait_kind="" wait_key="" wait_claim=""
wait_request(){
  local k f key
  wait_kind=""; wait_key=""; wait_claim=""
  for k in compact-request handoff-request; do
    f="$STATE/$1.$k"
    [ -f "$f" ] || continue
    [ "$STATE/$1.compacted" -nt "$f" ] && continue
    request_valid "$STATE" "$AUTODEV_HOME/handoffs" "$1" "$k" || continue
    key=$(date -r "$f" +%s%N 2>/dev/null) || continue
    if [ -e "$STATE/$1.gate-released.$key" ]; then
      [ -n "$wait_claim" ] && [ "$key" -lt "$wait_key" ] && continue
      wait_claim="$STATE/$1.gate-released.$key"
    else
      [ "$k" = compact-request ] || continue
    fi
    wait_kind=$k wait_key=$key
  done
  [ -n "$wait_key" ]
}

# compact_wait_due <sid>: 0 when the watcher is armed, the request of wait_request
# is released or older than COMPACT_WAIT_ALERT, and this episode's notice is not
# yet settled on both routes. File reads only.
compact_wait_due(){
  local f ep
  [ -f "$STATE/auto-handoff.armed" ] || return 1
  wait_request "$1" || return 1
  ep=$(episode_key compact-wait "$1")
  [ -n "$wait_claim" ] || [ $(( $(date +%s) - ep )) -gt "$COMPACT_WAIT_ALERT" ] || return 1
  episode_unsettled compact-wait "$1" || return 1
  # The watcher takes a request away for the length of a send. When people were told
  # of a newer, released request and it is away, an older one beside it must not take
  # its episode: the two would tell in turns for as long as both wait.
  case "$ep_episode" in ''|*[!0-9]*) return 0 ;; esac
  [ "$ep_episode" -gt "$ep" ] || return 0
  for f in "$STATE/$1.gate-released.$ep_episode"?????????; do [ -e "$f" ] && return 1; done
  return 0
}

# The last reason a cycle stopped short, with its age.
last_abort_why(){ # $1 sid
  local line at why="none recorded"
  if [ -f "$STATE/$1.last-abort" ]; then
    line=$(head -n1 "$STATE/$1.last-abort" 2>/dev/null | tr -d '\000-\037\177' | cut -c1-200)
    at=${line%% *}
    case "$at" in
      ''|*[!0-9]*) [ -n "$line" ] && why=$line ;;
      *) why="${line#* } ($(( (now - at) / 60 )) min ago)" ;;
    esac
  fi
  printf '%s' "$why"
}

# Where a person types /compact: the seat's tab, else its session.
compact_where(){ # $1 label (from alert_seat_label), $2 sid
  case "$1" in
    "'"*) printf 'in tab %s' "$1" ;;
    *) printf 'in the pane of session %s' "${2:0:8}" ;;
  esac
}

_episode_alert_locked(){ # $1 kind, $2 sid; caller holds <sid>.page.lock
  local kind=$1 sid=$2 tag ep why label text mid rc age since shared=0
  tag=$(episode_tag "$kind")
  # Re-check under the lock: the seat may have compacted, or another sweep may
  # have sent this episode's notice, while this one waited.
  case "$kind" in
    overshoot) overshoot_due "$sid" || return 0 ;;
    compact-wait) compact_wait_due "$sid" || return 0 ;;
    *) return 0 ;;
  esac
  ep=$(episode_key "$kind" "$sid")
  if [ "$ep_episode" != "$ep" ]; then ep_episode=$ep; ep_slack=""; ep_lane=""; fi
  why=$(last_abort_why "$sid")
  label=$(alert_seat_label "$sid")
  case "$kind" in
    overshoot)
      text="seat $label is $(( os_over / 1000 ))k tokens past its handoff line (context ${os_tok} of ${os_win} tokens, line ${os_line_tok}) and has not compacted. Last abort reason: $why. The watcher keeps retrying /compact; if it cannot land, a person must type /compact $(compact_where "$label" "$sid")." ;;
    compact-wait)
      age=$(( ($(date +%s) - ep) / 60 ))
      text="seat $label has had a /compact pending for $age min (its handoff is written) and it has not landed. Last abort reason: $why. The watcher keeps retrying; if it cannot land, type /compact $(compact_where "$label" "$sid")."
      if [ -n "$wait_claim" ]; then
        since=$(gate_refused_since "$wait_claim" "$now") || since=$ep
        text="a /compact pending for $age min (its handoff is written)"
        [ "$wait_kind" = handoff-request ] && text="a handoff request pending for $age min"
        text="seat $label has had $text, and each send to its pane was refused for $(( (now - since) / 60 )) min (last refusal: $(gate_refused_what "$wait_claim")). Its tools pass again. The watcher keeps retrying; if it cannot land, type /compact $(compact_where "$label" "$sid")."
        # The stuck-seat alert of a cover on this pane is the same matter.
        if cover_current "$sid"; then
          shared=1
          alert_record_read "$sid"
          [ "$al_episode" = "$cov_since" ] || { al_episode=$cov_since; al_slack=""; al_lane=""; }
          alert_sent "$ep_slack" || { alert_sent "$al_slack" && ep_slack=$al_slack; }
          alert_sent "$ep_lane" || { alert_sent "$al_lane" && ep_lane=$al_lane; }
        fi
      fi ;;
  esac
  # Record the episode before sending: a send whose record cannot be kept would
  # repeat on every tick.
  episode_record_write "$kind" "$sid" || return 0
  if ! alert_sent "$ep_slack"; then
    alert_send_slack "⚠️ *$(alert_host)* — \`autodev\` $text"; rc=$?
    case "$rc" in
      0)  ep_slack="sent $now"; log "$sid" "$tag slack sent: $text" ;;
      78) ep_slack="unposted $now no-channel"; log "$sid" "$tag slack not posted: no channel (in the unposted log)"
          alert_no_channel_notice "$sid" ;;
      *)  ep_slack="failed $now $(alert_why "$alert_out" "$rc")"
          log "$sid" "$tag slack failed: ${ep_slack#failed "$now" } — retry next tick" ;;
    esac
    episode_record_write "$kind" "$sid" || return 0
  fi
  if ! alert_sent "$ep_lane"; then
    # One id per episode: a retry after a timeout resumes the same message.
    mid="m-$(printf '%s:%s:%s' "$sid" "$kind" "$ep" | sha256sum | cut -c1-12)"
    alert_send_lane "autodev: $text" "$mid"; rc=$?
    if [ "$rc" = 0 ]; then
      ep_lane="sent $now $mid"; log "$sid" "$tag lane sent to $ALERT_LANE_TO ($mid)"
    else
      ep_lane="failed $now $(alert_why "$alert_out" "$rc")"
      log "$sid" "$tag lane failed: ${ep_lane#failed "$now" } — retry next tick"
    fi
    episode_record_write "$kind" "$sid" || return 0
  fi
  [ "$shared" = 1 ] || return 0
  alert_sent "$al_slack" || al_slack=$ep_slack
  alert_sent "$al_lane" || al_lane=$ep_lane
  alert_record_write "$sid" || return 0
}

episode_alert(){ # $1 kind, $2 sid
  local kind=$1 sid=$2 tag
  tag=$(episode_tag "$kind")
  mux_init "$sid" || true   # for the seat's tab label only
  if [ -n "${AUTODEV_NO_FLOCK:-}" ] || ! command -v flock >/dev/null 2>&1; then
    _episode_alert_locked "$kind" "$sid"; return 0
  fi
  (
    if ! flock -n 9; then
      log "$sid" "$tag waiting for the page lock"
      flock -w "${AUTODEV_ALERT_LOCK_WAIT:-10}" 9 || { log "$sid" "$tag page lock busy — retry next tick"; exit 0; }
    fi
    _episode_alert_locked "$kind" "$sid"
  ) 9>"$STATE/$sid.page.lock"
}

# Notices the budget skipped last tick go first this tick, as alert_order does
# for the covered-seat alerts: a seat whose sends time out every tick must not
# starve the seats after it (one "<kind> <sid>" per line).
EPISODE_SKIPPED="$STATE/.episode-skipped"

# episode_order: print the queue, the notices skipped last tick first (in the
# order they were skipped), then the rest in file order.
episode_order(){
  local item kind sid q first=$'\n'
  q=$'\n'$(printf '%s\n' "${episode_queue[@]}")$'\n'
  if [ -f "$EPISODE_SKIPPED" ]; then
    while IFS= read -r item; do
      kind=${item%% *} sid=${item#* }
      case "$kind" in overshoot|compact-wait) ;; *) continue ;; esac
      case "$sid" in ""|*[!A-Za-z0-9._-]*) continue ;; esac
      case "$q" in *$'\n'"$item"$'\n'*) ;; *) continue ;; esac
      case "$first" in *$'\n'"$item"$'\n'*) continue ;; esac
      first="$first$item"$'\n'; printf '%s\n' "$item"
    done < "$EPISODE_SKIPPED"
  fi
  for item in "${episode_queue[@]}"; do
    case "$first" in *$'\n'"$item"$'\n'*) continue ;; esac
    first="$first$item"$'\n'; printf '%s\n' "$item"
  done
}

# episode_deliver: the queued notices, after the loop, inside the alert budget.
episode_deliver(){
  local item kind sid start=$SECONDS skipped="" tmp="$EPISODE_SKIPPED.tmp.$$"
  local -a order=()
  mapfile -t order < <(episode_order)
  for item in "${order[@]}"; do
    kind=${item%% *} sid=${item#* }
    if [ $(( SECONDS - start )) -ge "$ALERT_BUDGET" ]; then
      log "$sid" "$(episode_tag "$kind")-SKIP the sweep's alert budget (${ALERT_BUDGET}s) is spent — retry next tick, first in line"
      skipped="$skipped$item"$'\n'
      continue
    fi
    now=$(date +%s)
    episode_alert "$kind" "$sid"
  done
  if [ -n "$skipped" ]; then
    { printf '%s' "$skipped" > "$tmp" && mv -f "$tmp" "$EPISODE_SKIPPED"; } 2>/dev/null || rm -f "$tmp" 2>/dev/null
  else
    rm -f "$EPISODE_SKIPPED" 2>/dev/null
  fi
  return 0
}

# clear_presence_flag <sid>: a "screen presence unproved" flag clears on
# evidence at each sweep pass, not only at the next send (mux-lib.sh's
# mux_presence_flag_recheck, the same tests the send boundary runs).
clear_presence_flag(){
  # mux_presence_flag_recheck logs the CLEAR line itself (mux_clear_unreachable).
  mux_presence_flag_recheck "$1" || return 0
  FLAGS_CLEARED_HERE=$(( FLAGS_CLEARED_HERE + 1 ))
}

# limit_wait_screen_check <sid>: a <sid>.limit-wait whose pane shows no live
# usage-limit banner now is removed. A false detection, or a wait whose limit
# is over, must not hold the handoff off. Two guards (I-449 review): the check
# runs only under the session's resume lock, so a live resume cycle keeps its
# wait (it ends that wait itself when the banner leaves the live area); and the file
# goes only on positive evidence, an empty composer at the bottom of the pane
# with no live banner over it (limit-banner.py --composer-clear, then
# --live-only). A screen with no composer proves nothing and keeps the file.
limit_wait_screen_check(){
  local sid=$1 f="$STATE/$1.limit-wait"
  [ -f "$f" ] || return 0
  command -v autodev_resume_lock_take >/dev/null 2>&1 || return 0
  autodev_resume_lock_take "$STATE" "$sid" || return 0
  _limit_wait_screen_check_locked "$sid"
  autodev_resume_lock_release "$STATE" "$sid"
  return 0
}
_limit_wait_screen_check_locked(){ # $1 sid; caller holds the resume lock
  local sid=$1 f="$STATE/$1.limit-wait" screen
  [ -f "$f" ] || return 0
  mux_init "$sid" && mux_pane_live || return 0
  [ "$MUX" != herdr ] || mux_pane_owned_by "$sid" || return 0
  mux_read_screen 200 screen || return 0
  printf '%s\n' "$screen" | python3 "$_HERE/limit-banner.py" --composer-clear >/dev/null 2>&1 || return 0
  printf '%s\n' "$screen" | python3 "$_HERE/limit-banner.py" --live-only >/dev/null 2>&1
  [ "$?" = 1 ] || return 0
  rm -f "$f" 2>/dev/null && log "$sid" "DROP limit-wait: pane $PANE shows no live usage-limit banner"
}

# --- dead sessions and the per-run summary ----------------------------------
# A session is dead when no herdr pane hosts it and none is bound to it (by the
# fresh listing this sweep published), its tmux pane (if any) is gone, and it
# wrote nothing for DEAD_SESSION_HOURS: its markers and flags, and its ctx,
# heartbeat and idle readings, are all that old (the files the sweep itself
# rewrites, SWEEP_WRITES, are not counted). Its markers, flags and pane
# binding then move to $AUTODEV_HOME/state-archive/<date>/, with one log line,
# so the pending count and the flag count describe live sessions only, and the
# sweep stops re-checking (and re-flagging) a pane that is gone. Its context
# reading stays; a session that comes back registers its pane again from its
# status line.
REAP_KINDS="compact-request handoff-request reload-pending reload-attempt reload-owed unreachable unreachable-screen covered covered-alert limit-wait stuck deferred spared busy-since paged busy-deferrals fallback-request stop-block herdr-pane herdr-socket tmux-pane herdr-tab last-abort overshoot-alert compact-wait-alert"
# Per-session files the sweep itself (re)writes: never evidence of the session.
SWEEP_WRITES="covered covered-alert busy-since stuck overshoot-alert compact-wait-alert"
PANES_JSON=""
# A binding on a named herdr server (a seat), judged by that server's own
# listing (mux_init selects it): 0 live, 1 proved absent, 2 unknown.
named_server_pane(){ # $1 sid
  local listing timeout_cmd
  mux_init "$1" && [ "$MUX" = herdr ] || return 2
  timeout_cmd=$(command -v timeout 2>/dev/null) || return 2
  listing=$("$timeout_cmd" -k 5 "$(positive_integer_or_default "${AUTODEV_HERDR_TIMEOUT:-10}" 10)" \
    "$MUX_HERDR" pane list 2>/dev/null) || return 2
  printf '%s\n' "$listing" | jq -e '.result.panes | type == "array"' >/dev/null 2>&1 || return 2
  printf '%s\n' "$listing" | jq -e --arg p "$PANE" 'any(.result.panes[]; .pane_id == $p)' >/dev/null 2>&1 &&
    return 0
  return 1
}
panes_json(){ # the listing published this run, or nothing
  [ -n "$PANES_JSON" ] && { printf '%s' "$PANES_JSON"; return 0; }
  [ "${PANES_PUBLISHED:-0}" = 1 ] || return 1
  PANES_JSON=$(cat "$STATE/herdr-panes.json" 2>/dev/null) || return 1
  printf '%s' "$PANES_JSON"
}
# session_live <sid>: 0 live, 1 dead, 2 unknown. Each binding is checked on
# its own backend: a herdr binding against this run's listing, a tmux binding
# against tmux. Unknown when a backend the session needs could not be read: its
# herdr binding without a listing, its tmux binding without tmux, or, with no
# binding at all, herdr installed but not listed (it may host the session).
session_live(){
  local sid=$1 pane="" listing="" have_list=0 unknown=0 bound=0
  listing=$(panes_json) && have_list=1
  if [ "$have_list" = 1 ] && printf '%s\n' "$listing" | jq -e --arg s "$sid" \
       'any(.result.panes[]?; (.agent_session.value? // "") == $s)' >/dev/null 2>&1; then
    return 0
  fi
  if [ -s "$STATE/$sid.herdr-pane" ] && [ -s "$STATE/$sid.herdr-socket" ]; then
    # A named herdr server (a seat): this run's listing is the default
    # server's, so ask the session's own server.
    bound=1
    named_server_pane "$sid"
    case $? in 0) return 0 ;; 2) unknown=1 ;; esac
  elif [ -s "$STATE/$sid.herdr-pane" ]; then
    bound=1
    pane=$(head -n1 "$STATE/$sid.herdr-pane" 2>/dev/null)
    if [ "$have_list" = 0 ]; then
      unknown=1
    elif [ -n "$pane" ] && printf '%s\n' "$listing" | jq -e --arg p "$pane" \
         'any(.result.panes[]?; .pane_id == $p)' >/dev/null 2>&1; then
      # The pane is live; whether it is still ours is the loop's question.
      return 0
    fi
  fi
  if [ -s "$STATE/$sid.tmux-pane" ]; then
    bound=1
    if ! command -v tmux >/dev/null 2>&1; then
      unknown=1
    elif tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -qxF -- "$(head -n1 "$STATE/$sid.tmux-pane")"; then
      return 0
    fi
  fi
  [ "$bound" = 0 ] && [ "$have_list" = 0 ] && [ "${HERDR_PRESENT:-0}" = 1 ] && unknown=1
  [ "$unknown" = 1 ] && return 2
  return 1
}
reap_dead_sessions(){
  local f sid k n day dir newest t seen_r=" "
  day=$(date +%Y-%m-%d); dir="$AUTODEV_HOME/state-archive/$day"
  for f in "$STATE"/*.unreachable "$STATE"/*.compact-request "$STATE"/*.handoff-request \
           "$STATE"/*.reload-pending "$STATE"/*.reload-attempt "$STATE"/*.reload-owed \
           "$STATE"/*.limit-wait "$STATE"/*.covered; do
    sid=${f##*/}; sid=${sid%.*}
    case "$sid" in ""|*[!A-Za-z0-9._-]*) continue ;; esac
    case "$seen_r" in *" $sid "*) continue ;; esac
    seen_r="$seen_r$sid "
    newest=0
    for k in $REAP_KINDS ctx heartbeat idle; do
      # The sweep's own writes say nothing about the session (I-449 review):
      # note_unreachable rewrites <sid>.covered at every pass.
      case " $SWEEP_WRITES " in *" $k "*) continue ;; esac
      [ -e "$STATE/$sid.$k" ] || continue
      t=$(mtime "$STATE/$sid.$k"); [ "$t" -gt "$newest" ] && newest=$t
    done
    [ $(( now - newest )) -ge "$DEAD_SESSION_AGE" ] || continue
    session_live "$sid"; [ "$?" = 1 ] || continue
    mkdir -p "$dir" 2>/dev/null || { log "$sid" "REAP-SKIP cannot create $dir"; return 0; }
    n=0
    for k in $REAP_KINDS; do
      [ -e "$STATE/$sid.$k" ] || continue
      mv -f "$STATE/$sid.$k" "$dir/" 2>/dev/null && n=$(( n + 1 ))
    done
    while IFS= read -r f; do
      mv -f "$f" "$dir/" 2>/dev/null && n=$(( n + 1 ))
    done < <(gate_markers "$STATE" "$sid" unreachable-notice unreachable-asked unreachable-repeat \
                          gate-bound gate-refused gate-released)
    command -v autodev_needs_owner_clear >/dev/null 2>&1 && autodev_needs_owner_clear "$STATE" "$sid"
    [ "$n" -gt 0 ] && log "$sid" "REAP dead session (no live pane, nothing written for ${DEAD_SESSION_HOURS}h): moved $n file(s) to $dir"
  done
  return 0
}
# --- ownership-refused flags of dead sessions (I-903) ------------------------
# "pane <id> ownership refused (owner: ...)" says a live pane now holds another
# session. REAP never takes such a session: its pane is live. When the flagged
# session is dead by all three signs (no ctx, or one older than
# DEAD_SESSION_HOURS; no heartbeat in that time; herdr answered in this sweep),
# the flag clears with one CLEAR line whose reason is "session dead, pane
# reused". Its pane binding names a pane that is another session's now, so it
# moves to the state archive with the flag: kept, the next sweep would set the
# same flag again. A session that comes back registers its pane again from its
# status line. A failed herdr call clears nothing.
quiet_since_dead_age(){ # $1 file: 0 when absent or not written for DEAD_SESSION_HOURS
  [ ! -e "$1" ] && [ ! -L "$1" ] && return 0
  [ -f "$1" ] || return 1
  [ $(( now - $(mtime "$1") )) -ge "$DEAD_SESSION_AGE" ]
}
session_quiet(){ quiet_since_dead_age "$STATE/$1.ctx" && quiet_since_dead_age "$STATE/$1.heartbeat"; }
# herdr_answered_for <sid>: this sweep's listing was published, or, for a
# session on a named herdr server, that server answered its own pane list.
herdr_answered_for(){
  if [ -s "$STATE/$1.herdr-socket" ]; then
    named_server_pane "$1"; [ "$?" != 2 ]; return
  fi
  [ "${PANES_PUBLISHED:-0}" = 1 ]
}
clear_dead_owner_flags(){
  local f sid text held day dir k moved failed
  day=$(date +%Y-%m-%d); dir="$AUTODEV_HOME/state-archive/$day"
  for f in "$STATE"/*.unreachable; do
    sid=${f##*/}; sid=${sid%.unreachable}
    case "$sid" in ""|*[!A-Za-z0-9._-]*) continue ;; esac
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    text=$(head -n 1 "$f" 2>/dev/null) || continue
    case "$text" in 'pane '*' ownership refused (owner: '*')') ;; *) continue ;; esac
    session_quiet "$sid" || continue
    herdr_answered_for "$sid" || continue
    # A cycle in flight is a sign of life the three signs do not cover.
    autodev_lock_path_present "$STATE/$sid.cycle.lock" && continue
    mkdir -p "$dir" 2>/dev/null || { log "$sid" "CLEAR-SKIP cannot create $dir"; return 0; }
    # Take the flag out of place, then re-check: a session that wrote its ctx or
    # heartbeat meanwhile, or a flag rewritten meanwhile, keeps its flag.
    held="$STATE/.$sid.unreachable.clearing.$$"
    mv -f "$f" "$held" 2>/dev/null || continue
    if ! session_quiet "$sid" || [ "$(head -n 1 "$held" 2>/dev/null)" != "$text" ]; then
      # Put it back unless a newer flag took its place.
      ln "$held" "$f" 2>/dev/null; rm -f "$held" 2>/dev/null
      continue
    fi
    # The flag goes into the archive first, then each binding. A failed move
    # puts back what moved: the flag and its binding stay in place, and nothing
    # counts as cleared. An archive that rejects the flag rejects every flag,
    # so the sweep stops there, with one line.
    if ! mv -f "$held" "$dir/$sid.unreachable" 2>/dev/null; then
      ln "$held" "$f" 2>/dev/null; rm -f "$held" 2>/dev/null
      log "$sid" "CLEAR-SKIP cannot archive the flag into $dir; flag and binding kept"
      return 0
    fi
    moved=""; failed=""
    for k in herdr-pane herdr-socket; do
      [ -e "$STATE/$sid.$k" ] || continue
      mv -f "$STATE/$sid.$k" "$dir/" 2>/dev/null || { failed=$k; break; }
      moved="$moved $k"
    done
    if [ -n "$failed" ]; then
      # Each goes back unless a newer one took its place.
      for k in $moved; do
        ln "$dir/$sid.$k" "$STATE/$sid.$k" 2>/dev/null && rm -f "$dir/$sid.$k" 2>/dev/null
      done
      ln "$dir/$sid.unreachable" "$f" 2>/dev/null && rm -f "$dir/$sid.unreachable" 2>/dev/null
      log "$sid" "CLEAR-SKIP cannot archive $sid.$failed into $dir; flag and binding kept"
      continue
    fi
    log "$sid" "CLEAR unreachable: session dead, pane reused ($text; no ctx or heartbeat for ${DEAD_SESSION_HOURS}h)"
  done
  return 0
}

# sweep_summary: one line per run, in the log and on stdout: flags set and
# cleared since the previous run, flags present, and compact/handoff requests
# pending over 10 minutes on live sessions ("?" without a fresh listing).
# Plain bash (no sort/comm): the sweep runs where PATH may be minimal.
flag_sids(){ local f s; for f in "$STATE"/*.unreachable; do s=${f##*/}; printf '%s\n' "${s%.unreachable}"; done; }
sweep_summary(){
  local prev="$STATE/.sweep-flags" f sid set=0 cleared=0 present=0 pending=0 unknown=0 line
  local -A was=() now_=()
  # Since the previous run; on the first run, since this run began.
  if [ -f "$prev" ]; then
    while IFS= read -r sid; do [ -n "$sid" ] && was[$sid]=1; done < "$prev"
  else
    while IFS= read -r sid; do [ -n "$sid" ] && was[$sid]=1; done <<< "$FLAGS_AT_START"
  fi
  while IFS= read -r sid; do [ -n "$sid" ] && now_[$sid]=1; done < <(flag_sids)
  present=${#now_[@]}
  for sid in "${!now_[@]}"; do [ -n "${was[$sid]:-}" ] || set=$(( set + 1 )); done
  for sid in "${!was[@]}"; do [ -n "${now_[$sid]:-}" ] || cleared=$(( cleared + 1 )); done
  { for sid in "${!now_[@]}"; do printf '%s\n' "$sid"; done; } > "$prev.tmp.$$" 2>/dev/null &&
    mv -f "$prev.tmp.$$" "$prev" 2>/dev/null
  for f in "$STATE"/*.compact-request "$STATE"/*.handoff-request; do
    sid=${f##*/}; sid=${sid%.*}
    [ $(( now - $(mtime "$f") )) -ge 600 ] || continue
    [ -f "$STATE/$sid.compacted" ] && [ "$STATE/$sid.compacted" -nt "$f" ] && continue
    session_live "$sid"
    case $? in 0) pending=$(( pending + 1 )) ;; 2) unknown=1 ;; esac
  done
  [ "$unknown" = 1 ] && pending="$pending?"
  line="SWEEP-SUMMARY flags_set=$set flags_cleared=$cleared flags_present=$present pending_over_10m=$pending"
  log "-" "$line"
  printf '%s\n' "$line"
}

# --- the pass-by of dead sessions (I-1415) -----------------------------------
# Most pane files belong to sessions that ended long ago, and each program
# started for one of them is paid on every pass. The loop passes a session by,
# with shell built-ins only, when nothing below could act on it:
#   - no pending marker, and no file that a branch of the loop acts on;
#   - its ctx, heartbeat and idle are each absent or older than DEAD_SESSION_AGE;
#   - its pane is not in this pass's listing of its multiplexer.
# The last one keeps a parked session: after days over its line its files are
# old, but its pane is still there. Without a good listing (the call failed, or
# gave no valid answer, no pane at all or a pane without an id) no session is
# passed by for its age. The listing is the one that this pass got itself, not
# the shared herdr-panes.json, which another pass may have replaced since.
# The facts are read once, before the loop. A ctx, heartbeat or idle written
# after that is seen by the next pass, one timer interval later; this is meant.
# The markers are looked at fresh, in the loop.
declare -A FILE_TIME=()   # "<sid>.<ctx|heartbeat|idle>" -> mtime in seconds
declare -A HERE=()        # "pane <id>", "session <sid>", "tmux <id>" -> 1
FILE_TIMES_READ=0; HERDR_LISTED=0; TMUX_LISTED=0
read_pass_facts(){
  local rec t kind name line timeout_cmd listing bad=0 count=0 ended=0
  local -a tmux_bound=("$STATE"/*.tmux-pane)
  # Each reader ends its output with "end" only when its program succeeded, so
  # a listing that failed or was cut short is not taken for a complete one.
  # No file can forge the "end" of this one: each record of find starts with a
  # time, and a name holds no NUL.
  while IFS= read -r -d '' rec; do
    [ "$rec" = end ] && { FILE_TIMES_READ=1; continue; }
    t=${rec%% *}; rec=${rec#* }; kind=${rec%% *}; name=${rec#* }
    case "$name" in *[!A-Za-z0-9._-]*) continue ;; esac
    t=${t%%.*}
    # Not a regular file (a link, say): this time is not the time the checks
    # below would read, so it counts as new and the session is not passed by.
    [ "$kind" = f ] || t=$now
    case "${t#-}" in ''|*[!0-9]*) t=$now ;; esac
    FILE_TIME[$name]=$t
  done < <(find "$STATE/" -maxdepth 1 -ignore_readdir_race \
             \( -name '*.ctx' -o -name '*.heartbeat' -o -name '*.idle' \) \
             -printf '%T@ %y %f\0' 2>/dev/null && printf 'end\0')
  # An inherited socket may have sent the listing to a named server, while the
  # checks below ask the default one (mux_select_server).
  if [ "$PANES_PUBLISHED" = 1 ] && [ -z "${HERDR_SOCKET_PATH:-}" ]; then
    while IFS= read -r line; do
      case "$line" in
        end) HERDR_LISTED=1 ;;
        'pane '*|'session '*) HERE[$line]=1 ;;
      esac
    done < <(printf '%s\n' "$PASS_PANES" | jq -rs 'if length == 1 then .[0].result.panes else empty end
      | if type == "array" and length > 0 and
           all(.[]; type == "object" and (.pane_id | type == "string" and . != ""))
        then (.[] | "pane \(.pane_id)", ((.agent_session.value? // empty) | "session \(.)")), "end"
        else empty end' 2>/dev/null)
  fi
  if [ "${#tmux_bound[@]}" -gt 0 ] && timeout_cmd=$(command -v timeout 2>/dev/null); then
    # tmux can print a line "end" itself, so its exit status is read first, and
    # the listing is judged after its last line, which only our "end" may be.
    listing=$("$timeout_cmd" -k 5 "$(positive_integer_or_default "${AUTODEV_HERDR_TIMEOUT:-10}" 10)" \
                tmux list-panes -a -F '#{pane_id}' 2>/dev/null && printf 'end') || listing=""
    while IFS= read -r line; do
      [ "$ended" = 0 ] || bad=1
      case "$line" in
        end) ended=1 ;;
        %|%*[!0-9]*) bad=1 ;;
        %*) HERE["tmux $line"]=1; count=$(( count + 1 )) ;;
        *) bad=1 ;;
      esac
    done < <(printf '%s\n' "$listing")
    [ "$bad" = 0 ] && [ "$ended" = 1 ] && [ "$count" -gt 0 ] && TMUX_LISTED=1
  fi
}
file_long_quiet(){ # $1 = "<sid>.<kind>": 0 when absent, or older than DEAD_SESSION_AGE
  local t=${FILE_TIME[$1]:-}
  # Not in the listing: absent then. When it is there now, it is new.
  [ -n "$t" ] || { [ ! -e "$STATE/$1" ] && [ ! -L "$STATE/$1" ]; return; }
  [ "$(( now - t ))" -gt "$DEAD_SESSION_AGE" ]
}
# binding_gone <file> <kind> <listed>: 0 when the pane that <file> names is
# proved absent, or when there is no such file. A binding that cannot be read
# proves nothing.
binding_gone(){
  local id=""
  [ -e "$1" ] || [ -L "$1" ] || return 0
  [ "$3" = 1 ] || return 1
  [ -s "$1" ] || return 0   # names no pane
  { IFS= read -r id < "$1"; } 2>/dev/null
  [ -n "$id" ] && [ -z "${HERE["$2 $id"]:-}" ]
}
# A session that is quiet for longer than DEAD_SESSION_AGE, over its line,
# without a pane and without a flag gets no first unreachable flag: nobody is in
# it, and when it lives again its files are new and it goes the whole way.
passed_by(){ # $1 sid: 0 when the loop has nothing to do for it
  local sid=$1 f="$STATE/$1" k n=""
  [ "$FILE_TIMES_READ" = 1 ] || return 1
  # Any kind of file counts here, also a dangling link; has_pending_marker
  # looks for regular files only.
  for k in $PENDING_MARKERS limit-wait unreachable covered busy-since; do
    [ -e "$f.$k" ] || [ -L "$f.$k" ] && return 1
  done
  # Enough aborts and not yet marked: the loop writes <sid>.stuck.
  if [ -f "$f.abort-count" ] && [ ! -f "$f.stuck" ]; then
    { IFS= read -r n < "$f.abort-count"; } 2>/dev/null
    case "$n" in ''|*[!0-9]*) ;; *) [ "$n" -ge "$MAX_ABORTS" ] 2>/dev/null && return 1 ;; esac
  fi
  for k in ctx heartbeat idle; do file_long_quiet "$sid.$k" || return 1; done
  # A pane that was renumbered still carries its session's label. A named herdr
  # server has no listing in this pass.
  [ -z "${HERE["session $sid"]:-}" ] && [ ! -s "$f.herdr-socket" ] &&
    binding_gone "$f.herdr-pane" pane "$HERDR_LISTED" &&
    binding_gone "$f.tmux-pane" tmux "$TMUX_LISTED"
}

shopt -s nullglob
read_pass_facts
declare -A seen=()
for pf in "$STATE"/*.herdr-pane "$STATE"/*.tmux-pane; do
  sid=${pf##*/}; sid=${sid%.herdr-pane}; sid=${sid%.tmux-pane}
  # sid becomes part of file paths and is written verbatim into a shared log.
  case "$sid" in ""|*[!A-Za-z0-9._-]*) continue ;; esac
  # A session registered under both multiplexers appears twice.
  [ -n "${seen[$sid]:-}" ] && continue
  seen[$sid]=1
  passed_by "$sid" && continue
  reload_marker="$STATE/$sid.reload-pending"
  reload_attempt="$STATE/$sid.reload-attempt"
  lock="$STATE/$sid.cycle.lock"
  reload_retired_exit=0
  if [ -f "$reload_attempt" ] && [ -f "$STATE/$sid.idle" ] &&
     [ "$STATE/$sid.idle" -nt "$reload_attempt" ]; then
    if cycle_lock_take "$lock"; then
      if [ -f "$reload_attempt" ] && [ -f "$STATE/$sid.idle" ] &&
         [ "$STATE/$sid.idle" -nt "$reload_attempt" ]; then
        rm -f "$reload_attempt" 2>/dev/null
        log "$sid" "CLEAR tmux staged-input lock: newer idle turn consumed prior input"
      fi
      cycle_lock_release "$lock" || log "$sid" "ERROR could not release cycle lock after reload cleanup"
    else
      log "$sid" "SKIP reload cleanup: cycle lock $(cycle_lock_block_reason "$lock")"
    fi
  fi

  # A request is stale when satisfied (see request-lib.sh), never by age. Cleaned
  # before the pane checks so a dead session's leftovers go too.
  for kind in handoff-request compact-request; do
    if [ -f "$STATE/$sid.$kind" ] && remove_stale_request "$STATE" "$AUTODEV_HOME/handoffs" "$sid" "$kind"; then
      log "$sid" "SKIP stale $kind (handoff missing or predates the last compaction) — removed"
    fi
  done

  # A marker may be left behind by a dead process. Preserve the existing
  # satisfied-request cleanup above; only page if pending work remains after it.
  if [ -f "$STATE/$sid.heartbeat" ] && [ -f "$STATE/$sid.ctx" ] &&
     [ "$(( now - $(mtime "$STATE/$sid.heartbeat") ))" -ge "$DEAD_SESSION_AGE" ] &&
     [ "$(( now - $(mtime "$STATE/$sid.ctx") ))" -ge "$DEAD_SESSION_AGE" ] &&
     has_pending_marker "$sid" && pane_absence_proven "$sid"; then
    page_dead_session "$sid"
    continue
  fi

  # A screen-presence flag clears on evidence, not only at the next send: a
  # pane whose composer is clear, live and ours loses it here, so its badge
  # turns back and a session past its line hands off on this same pass.
  clear_presence_flag "$sid"
  # A limit-wait with no live usage-limit banner on the pane is over.
  limit_wait_screen_check "$sid"

  # Phoenix owns sessions that are waiting out a usage limit; typing at them
  # would only queue input behind a blocked prompt. A stale wait is removed here
  # and the session is swept as usual.
  if autodev_limit_wait_active "$STATE" "$sid"; then
    # The pane is waiting on a usage-limit reset, not continuously working.
    rm -f "$STATE/$sid.busy-since" 2>/dev/null
    continue
  fi

  # A seat far past its line, or one whose /compact has waited too long, gets
  # its one notice per episode whatever holds it back below (cooldown, a cycle
  # in flight, a stuck flag, an unreachable pane).
  overshoot_due "$sid" && episode_queue+=("overshoot $sid")
  compact_wait_due "$sid" && episode_queue+=("compact-wait $sid")

  # A reload is independent of context percentage and may outlive cooldown.
  # Retire it before paging/retrying if the session moved on or wrote a newer
  # handoff; the watcher repeats this check under the cycle lock.
  reload_pending=0
  if [ -f "$reload_marker" ]; then
    if cycle_lock_take "$lock"; then
      if [ -f "$reload_marker" ]; then
        retired=""
        command -v reload_marker_retire_reason >/dev/null 2>&1 &&
          retired=$(reload_marker_retire_reason "$STATE" "$AUTODEV_HOME/handoffs" "$sid" "$reload_marker" || true)
        case "$retired" in
          new-handoff-request)
            rm -f "$reload_marker" 2>/dev/null
            log "$sid" "DROP reload-pending: a newer handoff request superseded it"
            ;;
          new-handoff|completed-turn)
            rm -f "$reload_marker" 2>/dev/null
            log "$sid" "DROP reload-pending: superseded by $retired"
            reload_retired_exit=1
            ;;
          *)
            reload_pending=1
            # Page before reachability can skip the session. Hold the cycle
            # lock so a successful retry or supersession cannot replace the
            # marker between retirement/age checks and page_stuck's dedupe.
            if [ ! -f "$reload_attempt" ] &&
               [ "$(( now - $(mtime "$reload_marker") ))" -ge "$PAGE_AFTER" ]; then
              page_stuck "$sid" reload-pending
            fi
            ;;
        esac
      fi
      cycle_lock_release "$lock" || log "$sid" "ERROR could not release cycle lock after reload cleanup"
    else
      reload_pending=1
      log "$sid" "SKIP reload cleanup: cycle lock $(cycle_lock_block_reason "$lock")"
      # The pager has its own lock and repeats marker/owner checks there.
      # Notify without reclaiming this cycle lock or changing reload state.
      if [ -f "$reload_marker" ] &&
         [ "$(( now - $(mtime "$reload_marker") ))" -ge "$PAGE_AFTER" ]; then
        page_stuck "$sid" reload-pending
      fi
    fi
  fi

  # An owed reload (I-1201): a /compact whose wait ended before the compaction
  # did. Read only here; the watcher promotes, retires or expires it under the
  # cycle lock. While it waits, the seat gets no /handoff and no /compact. A
  # marker that still owes the reload (waiting, compacted) passes the cooldown
  # and the abort limit; an expired or superseded one passes neither, so the
  # watcher that counts an expiry is woken only when those gates allow it.
  reload_owed=0; owed_status=""; owed_exempt=0
  if [ -f "$STATE/$sid.reload-owed" ]; then
    reload_owed=1
    owed_status=waiting
    command -v reload_owed_status >/dev/null 2>&1 &&
      owed_status=$(reload_owed_status "$STATE" "$AUTODEV_HOME/handoffs" "$sid" "$now" || echo waiting)
    case "$owed_status" in waiting|compacted) owed_exempt=1 ;; esac
  fi

  # A cycle genuinely in flight must not be piled onto. Reload cleanup above
  # took and released its own lock before this check.
  if autodev_lock_path_present "$lock"; then
    autodev_lock_read_owner "$lock"
    lpid=$lock_owner_pid
    [ -n "$lpid" ] && kill -0 "$lpid" 2>/dev/null && continue
  fi
  # Dry-run threshold previews need a fresh busy observation every sweep. The
  # real watcher completes a dry cycle and stamps cooldown, but that cooldown
  # is longer than BUSY_GAP and would keep resetting the preview clock. Bypass
  # it only for an unarmed, over-threshold session with no pending request.
  dry_preview=0
  if [ -f "$STATE/$sid.cooldown" ] && [ ! -f "$STATE/auto-handoff.armed" ] \
     && [ ! -f "$STATE/$sid.handoff-request" ] && [ ! -f "$STATE/$sid.compact-request" ] \
     && [ -f "$STATE/$sid.ctx" ]; then
    if autodev_ctx_over "$STATE" "$sid" gt; then
      dry_preview=1
    fi
  fi
  if fresh "$STATE/$sid.cooldown" "$COOLDOWN" && [ "$dry_preview" = 0 ] &&
     [ "$reload_pending" = 0 ] && [ ! -f "$reload_attempt" ] && [ "$owed_exempt" = 0 ]; then
    continue
  fi

  # A session whose cycles keep aborting is wedged, not slow. Stop driving it and
  # make it VISIBLE — a wedged session whose pane still reads healthy is the
  # failure mode this whole harness exists to prevent.
  aborts=0
  [ -f "$STATE/$sid.abort-count" ] && aborts=$(cat "$STATE/$sid.abort-count" 2>/dev/null || echo 0)
  case "$aborts" in ''|*[!0-9]*) aborts=0 ;; esac
  if [ "$aborts" -ge "$MAX_ABORTS" ] && [ "$reload_pending" = 0 ] &&
     [ ! -f "$reload_attempt" ] && [ "$owed_exempt" = 0 ]; then
    if [ ! -f "$STATE/$sid.stuck" ]; then
      printf 'aborted %s consecutive auto-handoff cycles\n' "$aborts" > "$STATE/$sid.stuck"
      log "$sid" "STUCK after $aborts consecutive aborted cycles — no longer auto-retrying (status line flags it)"
    fi
    continue
  fi

  # --- is there anything to do? ---------------------------------------------
  reason=""; thr=0
  if [ -f "$reload_attempt" ]; then
    reason="staged tmux input"
  elif [ "$reload_pending" = 1 ]; then
    reason="pending reload"
  elif [ "$reload_owed" = 1 ]; then
    reason="reload owed ($owed_status)"
  elif [ -f "$STATE/$sid.handoff-request" ]; then
    reason="pending handoff-request"
    rm -f "$STATE/$sid.busy-since" 2>/dev/null
  elif [ -f "$STATE/$sid.compact-request" ]; then
    reason="pending compact-request"
    rm -f "$STATE/$sid.busy-since" 2>/dev/null
  else
    ctxf="$STATE/$sid.ctx"
    [ -f "$ctxf" ] || { rm -f "$STATE/$sid.busy-since" 2>/dev/null; continue; }
    pct=$(sed -n 's/^pct=\([0-9.]*\).*/\1/p' "$ctxf")
    [ -n "$pct" ] || { rm -f "$STATE/$sid.busy-since" 2>/dev/null; continue; }
    if autodev_ctx_over "$STATE" "$sid" gt; then
      # shellcheck disable=SC2154  # set by autodev_ctx_over (threshold-lib.sh)
      reason=$ctx_reason; thr=1
    else
      # The busy clock only measures stretches that qualify for the threshold
      # path; time below threshold cannot contribute to a later stretch.
      rm -f "$STATE/$sid.busy-since" 2>/dev/null
    fi
    if [ "$thr" = 0 ] && [ ! -f "$STATE/disable-cold-cache-compact" ] \
         && awk "BEGIN{exit !($pct > $COLD_MIN)}" \
         && [ -f "$STATE/$sid.idle" ] \
         && [ "$(( now - $(cat "$STATE/$sid.idle" 2>/dev/null || echo "$now") ))" -ge "$CACHE_TTL" ]; then
      reason="pct=$pct > $COLD_MIN, idle >= ${CACHE_TTL}s (cold-cache)"
    elif [ "$thr" = 0 ] && [ -z "$reason" ]; then
      continue
    fi
    # Re-confirm the exception after selecting the trigger: if a request arrived
    # during the cooldown pre-check, this is no longer a dry threshold preview.
    if [ "$thr" != 1 ] || [ -f "$STATE/auto-handoff.armed" ]; then
      dry_preview=0
    fi
    # Guard against re-compacting an idle session forever: once a cycle has
    # COMPLETED, only fire again if the session has actually done something
    # since (its context reading moved). A session with aborted cycles is
    # exempt — retrying those is precisely the bug this sweeper fixes. Binds
    # BOTH branches above (threshold and cold-cache) — without it a session
    # sitting above COLD_MIN and idle would get compacted every COOLDOWN
    # period forever.
    if [ "$aborts" -eq 0 ] && [ -f "$STATE/$sid.cooldown" ] &&
       [ "$(mtime "$ctxf")" -le "$(mtime "$STATE/$sid.cooldown")" ] &&
       [ "$dry_preview" = 0 ]; then
      continue
    fi
  fi

  # --- stuck request: pending >= PAGE_AFTER and the watcher has only DEFERred ----
  # Page once per request. Its identity is its mtime in ns (a re-filed request has
  # a new one; the watcher's DEFER re-file restores the original exactly). The
  # DEFER must be newer than the request — an older one says nothing about it.
  for kind in handoff-request compact-request; do
    [ -f "$reload_attempt" ] && continue
    # Reload has priority. Alternating two identities in the shared .paged
    # record would page both markers again on every sweep.
    [ "$reload_pending" = 1 ] && continue
    [ "$reload_owed" = 1 ] && continue
    rf="$STATE/$sid.$kind"
    [ -f "$rf" ] && [ "$STATE/$sid.deferred" -nt "$rf" ] || continue
    [ "$(( now - $(mtime "$rf") ))" -ge "$PAGE_AFTER" ] || continue
    page_stuck "$sid" "$kind"
  done

  # --- the pane must be live AND still ours ---------------------------------
  # mux_pane_live only proves the pane exists; herdr recycles short pane ids, so
  # a live pane may now host a DIFFERENT session. Driving it would type /compact
  # into somebody else's work.
  if ! mux_init "$sid"; then
    [ "$thr" = 1 ] && rm -f "$STATE/$sid.busy-since" 2>/dev/null
    continue
  fi
  if [ "$MUX" = herdr ] && ! mux_session_reachable "$sid"; then
    # A Persona seat gets no menu from the gate: this refusal is its alert's.
    note_unreachable "$sid" "${MUX_UNREACHABLE_KIND:-}"
    if [ -z "${MUX_OWNER:-}" ] || [ "$MUX_OWNER" = "$sid" ]; then
      [ "$thr" = 1 ] && rm -f "$STATE/$sid.busy-since" 2>/dev/null
      continue
    fi
  fi
  if ! mux_pane_live; then
    [ "$thr" = 1 ] && rm -f "$STATE/$sid.busy-since" 2>/dev/null
    continue
  fi
  # A failed owner read is unknown: no drop, no drive.
  if ! owner=$(mux_pane_owner); then
    [ "$thr" = 1 ] && rm -f "$STATE/$sid.busy-since" 2>/dev/null
    continue
  fi
  if [ -n "$owner" ] && [ "$owner" != "$sid" ]; then
    if [ "$reload_pending" = 1 ] || [ -f "$reload_attempt" ] || [ "$reload_owed" = 1 ]; then
      if cycle_lock_take "$lock"; then
        owner_now=$(mux_pane_owner) || owner_now=""
        if [ -n "$owner_now" ] && [ "$owner_now" != "$sid" ] &&
           { [ "$reload_pending" = 1 ] || [ -f "$reload_attempt" ]; }; then
          rm -f "$reload_marker" "$reload_attempt" 2>/dev/null
          log "$sid" "DROP reload-pending: pane is now owned by session $owner_now"
        fi
        if [ -n "$owner_now" ] && [ "$owner_now" != "$sid" ] &&
           [ -f "$STATE/$sid.reload-owed" ]; then
          rm -f "$STATE/$sid.reload-owed" 2>/dev/null
          log "$sid" "DROP reload-owed: pane is now owned by session $owner_now"
        fi
        cycle_lock_release "$lock" || log "$sid" "ERROR could not release cycle lock after reload cleanup"
      else
        log "$sid" "SKIP reload cleanup: cycle lock $(cycle_lock_block_reason "$lock")"
      fi
    fi
    [ "$thr" = 1 ] && rm -f "$STATE/$sid.busy-since" 2>/dev/null
    continue
  fi

  if [ -f "$reload_attempt" ]; then
    if [ "$(( now - $(mtime "$reload_attempt") ))" -ge "$PAGE_AFTER" ]; then
      if [ -f "$reload_marker" ]; then page_stuck "$sid" reload-pending
      else page_stuck "$sid" reload-attempt; fi
    fi
    log "$sid" "DEFER tmux staged-input lock: refusing all session sends until a newer idle turn or pane-owner change"
    continue
  fi
  [ "$reload_retired_exit" = 1 ] && continue
  # Nothing to serve yet: the compaction the owed reload waits for is running.
  [ "$owed_status" = waiting ] && continue

  # --- over threshold and working: raise the request the session never filed --
  # Only on the plain threshold path: a pending request (either kind) never gets
  # here with thr=1, and limit-wait, cooldown, cycle-lock and stuck sessions were
  # already skipped above. The clock <sid>.busy-since is "<start> <last>": start
  # of the stretch as first SEEN (a lower bound, so it can only delay a request),
  # last = latest observation. It resets whenever the pane is not working
  # (idle, or parked at a menu/prompt for the human), a Stop was recorded after
  # it began, or the observations have a gap.
  if [ "$thr" = 1 ]; then
    bsf="$STATE/$sid.busy-since"
    if mux_awaiting_human || ! mux_working; then
      rm -f "$bsf" 2>/dev/null
    else
      bs=0; bl=0
      [ -f "$bsf" ] && read -r bs bl < "$bsf" 2>/dev/null
      case "$bs$bl" in ''|*[!0-9]*) bs=0; bl=0 ;; esac
      idle_at=0; [ -f "$STATE/$sid.idle" ] && idle_at=$(cat "$STATE/$sid.idle" 2>/dev/null)
      case "$idle_at" in ''|*[!0-9]*) idle_at=0 ;; esac
      if [ "$bs" -eq 0 ] || [ "$idle_at" -gt "$bs" ] || [ "$(( now - bl ))" -gt "$BUSY_GAP" ]; then
        bs=$now
      fi
      printf '%s %s\n' "$bs" "$now" > "$bsf.tmp.$$" 2>/dev/null && mv -f "$bsf.tmp.$$" "$bsf" 2>/dev/null
      busy_min=$(( (now - bs) / 60 ))
      if [ "$busy_min" -ge "$BUSY_MIN" ] \
         && [ ! -f "$STATE/$sid.handoff-request" ] && [ ! -f "$STATE/$sid.compact-request" ]; then
        if [ ! -f "$STATE/auto-handoff.armed" ]; then
          log "$sid" "REQUEST would raise (threshold, busy ${busy_min}m) [dry-run]"
        # --if-absent: the session may file its own between the check above and
        # the write; the writer creates atomically and leaves its marker alone.
        elif "$_HERE/request-handoff.sh" "$sid" --if-absent --reason "threshold, busy ${busy_min}m" >/dev/null 2>&1; then
          rm -f "$bsf" 2>/dev/null
        else
          log "$sid" "REQUEST threshold writer failed (busy ${busy_min}m) — retry next sweep"
        fi
      fi
    fi
  fi

  # A seat past its line whose pane has stayed covered: tell a person once,
  # after the loop (alert_deliver), so no send delays any watcher.
  covered_due "$sid" && alert_queue+=("$sid")

  log "$sid" "SWEEP re-arming watcher ($reason, aborts=$aborts)"
  setsid "$WATCH" "$sid" </dev/null >/dev/null 2>&1 &
done

alert_deliver
episode_deliver
clear_dead_owner_flags
reap_dead_sessions
sweep_summary

# If the sweep covered more eligible marker identities than its detailed-page
# budget, send one final page with the count. This page is outside that budget.
if page_count_read && [ "$PAGE_SUMMARY_COUNT" -gt 0 ]; then
  _notify_page "-" "autodev: $PAGE_SUMMARY_COUNT additional stale marker(s) were covered by this sweep's page budget"
fi

exit 0
