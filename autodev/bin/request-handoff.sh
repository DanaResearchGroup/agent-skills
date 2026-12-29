#!/usr/bin/env bash
# request-handoff.sh — voluntarily ask the auto-handoff watcher to hand off THIS
# agent session at the next idle Stop, even below the context threshold.
#
# Why: the watcher normally runs the host's handoff skill -> /compact ->
# reload only when context % > THRESHOLD. A session quiesced at a clean phase
# boundary that KNOWS its next phase is heavy has no way to hand off *before*
# opening it. This helper drops a `~/agents/state/<sid>.handoff-request` marker,
# which the watcher treats as a second trigger path that bypasses ONLY the
# threshold gate — every other safety gate (cooldown, pane-live, pane-ownership,
# cycle-lock, idle) still applies. The marker has a TTL in the watcher
# (REQUEST_MAX_AGE), so a forgotten request cannot fire arbitrarily far in the
# future.
#
# This helper NEVER triggers anything itself. It only writes (or removes) the
# marker and logs it; the watcher, on the next idle Stop, does the actual work.
#
# Usage:
#   request-handoff.sh [sid] [--cancel] [--compact-only]
#     (no args)      raise a handoff-request (full handoff -> /compact -> reload)
#     --compact-only raise a compact-request instead: the handoff is ALREADY
#                    written, so the watcher skips a second handoff and compacts +
#                    reloads. Defers (files no marker) if the watcher is already
#                    mid-cycle — but still records the per-session reload pointer,
#                    since that is the common case and the pointer is what makes
#                    the in-flight cycle reload OUR handoff.
#     --handoff <p>  absolute path of the handoff just written; recorded as the
#                    per-session reload pointer .latest.<sid>. Always pass it:
#                    without it --compact-only refuses unless .latest.<sid>
#                    already names an existing file and no compaction has used
#                    that pointer up. The shared .latest is never copied. A path
#                    that is itself a symbolic link is refused.
#     --cancel       remove a pending request for the current session (pairs with
#                    --compact-only to cancel a compact-request)
#     --reason <t>   label for the log line: "REQUEST raised (<t>)" in place of
#                    "(voluntary <kind>)". Log text only.
#     --if-absent    create the marker only if no handoff-request exists and no
#                    compact-request exists before the write; otherwise leave the
#                    session's request untouched and log "REQUEST skipped". If a
#                    compact-request appears after the atomic link, leave both:
#                    the watcher then compacts onto the handoff the session
#                    filed, when that request is valid. Used by the sweep's
#                    threshold path. Not valid with --compact-only/--cancel.
#     sid            operate on an explicit session id instead of auto-resolving
#                    (order-independent with flags; mainly for testing/scripts)
#
# Exit status: 0 on success (marker written/removed, or already absent on cancel),
# 2 on a usage error (bad flag / unresolvable or unsafe sid / --compact-only with
# no --handoff and no valid .latest.<sid>; no marker is filed then).

set -u

: "${AUTODEV_HOME:=$HOME/agents}"; export AUTODEV_HOME
STATE="$AUTODEV_HOME/state"
LOGDIR="$AUTODEV_HOME/logs"
LOG="$LOGDIR/auto-handoff.log"

_HERE="$(cd "$(dirname "$0")" && pwd)"
[ -f "$_HERE/lock-lib.sh" ] && . "$_HERE/lock-lib.sh"
# mux-lib gives mux_owner_file() for the reverse pane->owner lookup. Optional:
# without it we fall back to the host agent's session-id environment.
[ -f "$_HERE/mux-lib.sh" ] && . "$_HERE/mux-lib.sh"
# request-lib gives pointer_handoff(), the one reader of a session's pointer, and
# own_pointer_stands(), the one rule for when a compaction has used it up.
# Without it --compact-only takes every pointer as none and asks for --handoff.
# shellcheck source=/dev/null
[ -f "$_HERE/request-lib.sh" ] && . "$_HERE/request-lib.sh"

usage(){ echo "usage: $(basename "$0") [sid] [--cancel] [--compact-only] [--handoff <path>] [--reason <text>] [--if-absent]" >&2; exit 2; }

# --- parse args (a lone non-flag token is an explicit sid) ---
# --compact-only raises a *compact-request* instead of a handoff-request: the
# session has ALREADY written its handoff and only needs the watcher to finish
# (skip handoff, go straight to /compact -> reload). It also records the
# per-session reload pointer .latest.<sid>.
# --handoff <path> names the handoff this session just wrote. ALWAYS pass it:
# without it --compact-only refuses unless this session's own .latest.<sid>
# already names an existing handoff and no compaction has used that pointer up.
# It never falls back to the shared, machine-wide .latest, which names whichever
# session handed off last.
CANCEL=0
COMPACT_ONLY=0
SID_ARG=""
HANDOFF=""
want_handoff=0
REASON=""
want_reason=0
IF_ABSENT=0
for a in "$@"; do
  if [ "$want_handoff" = 1 ]; then HANDOFF="$a"; want_handoff=0; continue; fi
  if [ "$want_reason" = 1 ]; then REASON="$a"; want_reason=0; continue; fi
  case "$a" in
    --cancel) CANCEL=1 ;;
    --compact-only) COMPACT_ONLY=1 ;;
    --handoff) want_handoff=1 ;;
    --handoff=*) HANDOFF="${a#--handoff=}" ;;
    --reason) want_reason=1 ;;
    --reason=*) REASON="${a#--reason=}" ;;
    --if-absent) IF_ABSENT=1 ;;
    -h|--help) usage ;;
    -*) echo "unknown option: $a" >&2; usage ;;
    *) [ -n "$SID_ARG" ] && { echo "too many arguments" >&2; usage; }; SID_ARG="$a" ;;
  esac
done
[ "$want_handoff" = 1 ] && { echo "--handoff requires a path" >&2; usage; }
[ "$want_reason" = 1 ] && { echo "--reason requires a text" >&2; usage; }
if [ "$IF_ABSENT" = 1 ] && { [ "$COMPACT_ONLY" = 1 ] || [ "$CANCEL" = 1 ]; }; then
  echo "--if-absent applies only to raising a handoff-request" >&2; usage
fi
# The reason lands in a shared log: same charset discipline as the sid.
case "$REASON" in *[!A-Za-z0-9\ ,._:=-]*) echo "refusing unsafe --reason" >&2; exit 2 ;; esac

# --- resolve this session's sid ---
# Priority: explicit arg > host session env > reverse pane-owner file.
#
# The env var is the AUTHORITATIVE identity of the calling process — it cannot
# mis-name us as a different session. The reverse pane-owner file is a *shared*,
# last-writer-wins resource: because herdr recycles short pane ids, a stale entry
# can name a DIFFERENT live session that now occupies "our" pane id, and the
# watcher's ownership gate would then happily hand THAT session off. So the env
# var wins, and the pane-owner file is only a fallback for an older host that
# doesn't export it. If BOTH resolve and DISAGREE, we refuse to guess (it
# signals a recycled pane, or the helper being run from a subagent whose child
# sid differs from the pane's owner) and require an explicit sid.
pane_owner_sid(){
  command -v mux_owner_file >/dev/null 2>&1 || return 1
  local o v
  if [ "${HERDR_ENV:-}" = "1" ] && [ -n "${HERDR_PANE_ID:-}" ]; then
    # A named herdr server (a seat) keys its owner files by its own tag. The
    # pane id comes from this env, so its server does too, as registration
    # records it; the default server keeps the untagged file.
    o=$(mux_owner_file herdr "$HERDR_PANE_ID" "$(mux_server_tag "$(mux_env_socket)")")
    v=$(cat "$o" 2>/dev/null)
    [ -n "$v" ] && { printf '%s' "$v"; return 0; }
  fi
  if [ -n "${TMUX_PANE:-}" ]; then
    o=$(mux_owner_file tmux "$TMUX_PANE"); v=$(cat "$o" 2>/dev/null)
    [ -n "$v" ] && { printf '%s' "$v"; return 0; }
  fi
  return 1
}

if [ -n "$SID_ARG" ]; then
  sid="$SID_ARG"
else
  env_sid=""
  for candidate in "${CLAUDE_CODE_SESSION_ID:-}" "${CODEX_SESSION_ID:-}" "${CODEX_THREAD_ID:-}"; do
    [ -z "$candidate" ] && continue
    if [ -n "$env_sid" ] && [ "$env_sid" != "$candidate" ]; then
      echo "refusing to guess: agent session environment ids disagree" >&2
      echo "pass the target sid explicitly: $(basename "$0") <sid>" >&2
      exit 2
    fi
    env_sid="$candidate"
  done
  pane_sid=$(pane_owner_sid || true)
  if [ -n "$env_sid" ] && [ -n "$pane_sid" ] && [ "$env_sid" != "$pane_sid" ]; then
    echo "refusing to guess: session env id '$env_sid' disagrees with pane owner '$pane_sid'" >&2
    echo "(recycled pane, or run from a subagent) — pass the target sid explicitly: $(basename "$0") <sid>" >&2
    exit 2
  fi
  sid="${env_sid:-$pane_sid}"
  [ -n "$sid" ] || { echo "could not resolve session id — pass it explicitly: $(basename "$0") <sid>" >&2; exit 2; }
fi

# --- sid safety guard: positive charset only. The sid becomes part of a file
# path we create/remove AND is written verbatim into the shared log, so anything
# outside [A-Za-z0-9._-] (path separators, "..", whitespace, control/ANSI bytes)
# is refused — that blocks path traversal and log injection in one check. Real
# session ids are UUIDs, well within this set. ---
case "$sid" in
  ""|*[!A-Za-z0-9._-]*) echo "refusing unsafe session id: '$sid'" >&2; exit 2 ;;
esac

mkdir -p "$STATE" "$LOGDIR" 2>/dev/null
log(){ printf '%s [%s] %s\n' "$(date +'%Y.%m.%d %H.%M.%S')" "$sid" "$*" >> "$LOG"; }

# Which marker this invocation operates on. compact-only uses a distinct marker
# so the watcher can tell "already handed off, just compact" from "do the full
# handoff+compact cycle" — they must not alias.
if [ "$COMPACT_ONLY" = 1 ]; then
  req="$STATE/$sid.compact-request"; kind="compact-request"
else
  req="$STATE/$sid.handoff-request"; kind="handoff-request"
fi

if [ "$CANCEL" = 1 ]; then
  if [ -e "$req" ]; then
    rm -f "$req" 2>/dev/null
    log "REQUEST cancelled (voluntary, $kind)"
    echo "$kind cancelled for $sid"
  else
    echo "no pending $kind for $sid"
  fi
  exit 0
fi

# --- record the per-session reload pointer, BEFORE any early return. ---
# Recording which handoff WE wrote is pure bookkeeping about ourselves: it is
# idempotent, races nothing, and is correct whether or not a cycle gets filed. So
# it must not sit behind the deferral check below — and this ordering is not a
# nicety. The deferral is the NORMAL case on the threshold path: the watcher
# itself sends the /handoff, so its cycle lock is always live while the handoff
# skill runs, and a pointer written after the check would therefore never be
# written on the harness's most common route. The reload would then tell the
# session that it has no handoff, since the watcher reads no other pointer.
#
# --handoff names the file the caller just wrote, so nothing shared is consulted.
# Without it, see the refusal below: the shared .latest is never copied.
per="$AUTODEV_HOME/handoffs/.latest.$sid"
if [ "$COMPACT_ONLY" = 1 ] && [ -n "$HANDOFF" ]; then
  case "$HANDOFF" in
    /*) ;;
    *) echo "--handoff must be an absolute path: '$HANDOFF'" >&2; exit 2 ;;
  esac
  # pointer_handoff takes no such path, so a pointer to it would count as none.
  [ -L "$HANDOFF" ] && { echo "--handoff names a symbolic link, pass the path of the handoff file itself: '$HANDOFF'" >&2; exit 2; }
  [ -f "$HANDOFF" ] || { echo "--handoff names a missing file: '$HANDOFF'" >&2; exit 2; }
  mkdir -p "$AUTODEV_HOME/handoffs" 2>/dev/null
  ptmp="$per.tmp.$$"
  printf '%s\n' "$HANDOFF" > "$ptmp" 2>/dev/null && mv -f "$ptmp" "$per" 2>/dev/null ||
    { rm -f "$ptmp" 2>/dev/null; echo "failed to write $per" >&2; exit 2; }
  log "pointer .latest.$sid -> $HANDOFF (explicit)"
elif [ "$COMPACT_ONLY" = 1 ]; then
  # --- no --handoff: file only on a pointer this session already owns. ---
  # The shared .latest names whichever seat handed off last. Copying it here
  # (the old fallback) once set a seat's pointer to another seat's handoff, and
  # the reload would have resumed the wrong mission. So without --handoff the
  # marker is filed only when .latest.<sid> stands (own_pointer_stands in
  # request-lib.sh): it names a handoff by the rules of pointer_handoff, which the
  # reload reads it by too, and the last compaction has not used it up. Anything
  # else refuses, here, before the deferral, so no path files a marker the
  # reload cannot honour.
  #
  # There is deliberately NO check that the target's file NAME holds the sid.
  # The handoff skill names files "<YYYY.MM.DD HH.MM.SS> handoff-<topic>.md",
  # with no sid (on 2026-11-26, 25 of 1466 files in handoffs/ held one), so such
  # a check would refuse every normal pointer. The proof of ownership is where
  # the pointer came from: .latest.<sid> is written only by an explicit
  # --handoff for that sid (above), never from the shared .latest.
  if ! own_pointer_stands "$STATE" "$AUTODEV_HOME/handoffs" "$sid" 2>/dev/null; then
    why=".latest.$sid does not name an existing handoff"
    pointer_handoff "$per" >/dev/null 2>&1 && why="the last compaction used up .latest.$sid"
    log "COMPACT-REQUEST refused — no --handoff and no valid .latest.$sid"
    echo "refusing --compact-only for $sid: no --handoff, and $why; pass --handoff <absolute path> of the handoff this session wrote (no marker filed)" >&2
    exit 2
  fi
fi

# --- compact-only: defer when a watcher cycle is already in progress. ---
# If the watcher holds this session's cycle lock, it is (or is about to be) doing
# the /handoff -> /compact -> reload itself. Filing a compact-request here would
# survive that cycle and fire a SECOND, spurious /compact on the reloaded session.
# So detect the live lock and defer — the watcher will compact on its own. The
# pointer above is already recorded or verified, so that cycle reloads OUR handoff.
# Best-effort only: from a sandboxed session the watcher's pid is in another PID
# namespace, `kill -0` fails, and the marker is filed anyway. The watcher drops
# such a marker once its own compaction lands; that, not this check, is what
# prevents the double compact.
if [ "$COMPACT_ONLY" = 1 ]; then
  lock="$STATE/$sid.cycle.lock"
  if command -v autodev_lock_path_present >/dev/null 2>&1 && autodev_lock_path_present "$lock"; then
    autodev_lock_read_owner "$lock"
    lpid=$lock_owner_pid
    if [ -n "$lpid" ] && kill -0 "$lpid" 2>/dev/null; then
      log "COMPACT-REQUEST deferred — watcher cycle in progress (pid $lpid)"
      echo "auto-handoff watcher is already mid-cycle for $sid — it will compact; no marker filed"
      echo "(reload pointer .latest.$sid names this session's handoff, so that cycle reloads it)"
      exit 0
    fi
  fi
fi

# Soft sanity check: the watcher can only act with BOTH a context file (it reads
# pct and exits early without one) AND a registered pane. If EITHER is missing the
# request is valid but won't fire until the gap closes (usually the next statusline
# render), so warn precisely rather than promising the next idle Stop. We still
# write the marker — it's harmless, idempotent, and typically becomes live shortly.
have_ctx=0;  [ -e "$STATE/$sid.ctx" ] && have_ctx=1
have_pane=0; { [ -e "$STATE/$sid.herdr-pane" ] || [ -e "$STATE/$sid.tmux-pane" ]; } && have_pane=1
warn=""
[ "$have_ctx" = 0 ]  && warn="${warn}no .ctx; "
[ "$have_pane" = 0 ] && warn="${warn}no registered pane; "

# Atomic write via tmp+mv so we (a) never follow a symlink at "$req" and truncate
# its target, and (b) set a clean, current mtime for the watcher's TTL. The marker
# body stays empty — mtime is the whole contract.
tmp="$req.tmp.$$"
if [ "$IF_ABSENT" = 1 ]; then
  # Atomic create-if-absent: `ln` fails when the target exists, so a marker the
  # session files at any moment before this line is never replaced (an mv would
  # swap in a new inode and mtime; the mtime is the request's identity to
  # page_stuck). A compact-request is checked before the link. If one appears
  # after our link, leave both markers: the watcher sorts them out (a valid
  # compact-request turns its cycle compact-only), and unlinking our marker after
  # an inode check would race with a session replacing it via tmp+mv.
  skip(){ rm -f "$tmp" 2>/dev/null; log "REQUEST skipped (session filed its own)"
          echo "session already filed its own request for $sid — nothing raised"; exit 0; }
  [ -e "$STATE/$sid.compact-request" ] && skip
  : > "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; echo "failed to write $req" >&2; exit 2; }
  if ! ln "$tmp" "$req" 2>/dev/null; then
    if [ -e "$req" ] || [ -L "$req" ]; then
      skip
    fi
    rm -f "$tmp" 2>/dev/null
    echo "failed to write $req" >&2
    exit 2
  fi
  if [ -e "$STATE/$sid.compact-request" ]; then
    log "REQUEST raised alongside a session compact-request (handoff-request supersedes)"
  fi
  rm -f "$tmp" 2>/dev/null
else
  : > "$tmp" 2>/dev/null && mv -f "$tmp" "$req" 2>/dev/null || {
    rm -f "$tmp" 2>/dev/null; echo "failed to write $req" >&2; exit 2; }
fi

log "REQUEST raised (${REASON:-voluntary $kind}${warn:+; ${warn%; }})"
act="hand off"; [ "$COMPACT_ONLY" = 1 ] && act="compact and reload"
if [ -n "$warn" ]; then
  echo "$kind raised for $sid, but it will NOT fire yet — ${warn%; }" >&2
  echo "(it becomes live once the session registers; the watcher acts on the next idle Stop after that)" >&2
else
  echo "$kind raised for $sid — the auto-handoff watcher will $act at the next idle Stop"
fi
exit 0
