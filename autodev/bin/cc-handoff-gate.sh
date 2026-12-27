#!/usr/bin/env bash
# Claude Code PreToolUse hook: once this session has filed a compact-request or
# handoff-request, stop it starting new work so its turn can end.
#
# Why: the watcher only sends /compact into an IDLE pane (keys sent into a busy
# agent queue instead of running). A session that keeps working after filing its
# request never goes idle — a /goal manager ran one 6 h turn, filed four
# requests, and every one expired unserved. This gate denies every tool call
# except the ones that finish the handoff. The model ends its turn, the Stop
# hook fires the watcher, the watcher compacts.
#
# Escalation: a plain deny only ASKS the model to stop, and /goal re-prompts it.
# The first two denials of one request return deny + reason; from the third on
# the hook returns {"continue":false,...}, which stops Claude outright.
#
# During the watcher's live handoff phase, all tools except delegated work and
# background Bash can finish the handoff. Otherwise the allow-list is minimal:
# writes under handoffs/, request-handoff.sh, reading this
# session's own state files / the handoffs dir, and the exact read-only and
# pointer-writing shapes the handoff skill runs after filing.
#
# Liveness aid, not a security boundary: ANY error fails OPEN (exit 0, no
# output). The gate is also a no-op when the request is already satisfied (a
# compaction is newer than it), when the watcher can never act, so denying would
# deadlock the session, or when bypassed. The watcher can never act when:
#   - no pane is registered, or
#   - a herdr pane is registered but the watcher refused it and wrote
#     $STATE/<sid>.unreachable (ownership refused, pane gone, screen presence
#     unproved). A worker once sat 6.5 h like this, every tool denied. Each
#     request gets one notice: call AskUserQuestion now, saying automation cannot
#     reach the pane and the user must type /compact in it. A pending question
#     shows the pane as blocked in the fleet view, where prose in a long turn
#     scrolls past. The notice comes from whichever event fires first: the first
#     tool call is held once with it (later calls pass), or, when the session
#     files the request and ends its turn with no further tool call, the Stop
#     hook runs this script with --stop and that Stop is blocked once with it.
#     If a turn then ends with no AskUserQuestion call, the next Stop repeats it
#     once. The Stop hook's prose "type /compact" fallback never fires for such
#     a request. A Persona seat is the exception: it is never told to open a
#     menu, since that menu is the cover that parks an unattended seat. Its
#     notice tells it to end its turn, its Stop is never blocked, and the
#     sweep's stuck-seat alert reaches a person if the pane stays unreachable,
#     whatever the reason in the flag.
#     Staleness: a successful herdr reachability check (mux_session_reachable)
#     removes an ownership, no-pane or pane-gone flag, and herdr registration
#     skips its throttle while the flag exists, so such a flag lasts only until
#     the next re-check (status-line render, Stop, watcher, and this gate
#     before any notice). A Claude session's "screen presence unproved:" flag
#     names a live pane the watcher types into, so it never gives the notice
#     (I-449): the request is gated as on any reachable pane. The flag clears
#     on evidence (mux_presence_flag_recheck in mux-lib.sh) here, at a Stop,
#     at each sweep pass and at a landed send. The flag is written once per episode,
#     so its mtime is the episode start and usually predates the request: it is
#     NOT compared with the request's mtime. Nothing on the tmux path clears the
#     flag, so a tmux-only binding ignores it (tmux ownership is last-render-wins).
#     Bound: that gating ends at the first of (a) the compaction (the request is
#     satisfied), (b) the flag clearing (this episode is over; a later flag
#     starts a new one), and (c) AUTODEV_GATE_BOUND seconds (600) from the
#     first call it held the request under the flag, measured from the epoch
#     in <sid>.gate-bound.<key>, a stamp only this gate writes. On (c) the
#     request is released for good (<sid>.gate-released.<key>): one GATE-RELEASE
#     line in the handoff log, the sweep's covered-pane Slack line once per
#     episode (alert-lib.sh, the same <sid>.covered-alert record), and tools
#     pass. Without the bound a compact that never came held every tool, so the
#     seat could not even write its own record.
# A second bound, for a request on any pane whose sends were refused (I-1485): a
# watcher that cannot type /compact, for whatever reason, must not leave the tools
# held. The watcher keeps the time of the first refused send for the request in
# <sid>.gate-refused.<key> (request-lib.sh); a landed send removes it. When
# AUTODEV_GATE_REFUSED_BOUND seconds (900) have passed since then and no
# compaction came, this gate releases the request as in (c): the same claim file,
# one GATE-RELEASE line with the class and length of the last refusal, and one
# alert to Slack and the Method Persona. The request stays filed and the watcher
# goes on trying. With no refused send there is no such bound: the turn did not
# end, and to end it is what this gate is for.
# AskUserQuestion is allowed in every state, so the question is never denied.
# Bypasses:
#   AUTODEV_NO_HANDOFF_GATE=1        this process tree
#   $STATE/<sid>.no-handoff-gate     this session
#   $STATE/disable-handoff-gate      every session
# Claude Code only; Codex hooks have a different contract and are out of scope.

# --stop: called by cc-stop-hook.sh with the Stop event. Exit 3 means this script
# owns the pending request's user instruction (stdout, if any, is the Stop block);
# any other exit leaves the Stop hook's own fallback in charge. Not gated on the
# fallback's arming or threshold: a filed request on a refused pane is enough.
mode=pretool
[ "${1:-}" = --stop ] && mode=stop

input=$(cat) || exit 0
command -v jq >/dev/null 2>&1 || exit 0
# The allow-list resolves real paths; without realpath it cannot be evaluated, and
# denying every file tool for the life of a pending request would be the failure.
command -v realpath >/dev/null 2>&1 || exit 0
: "${AUTODEV_HOME:=$HOME/agents}"
STATE="$AUTODEV_HOME/state"
HANDOFFS="$AUTODEV_HOME/handoffs"
_HERE="$(cd "$(dirname "$0")" && pwd)"
[ -f "$_HERE/lock-lib.sh" ] && . "$_HERE/lock-lib.sh" || exit 0
# shellcheck source=/dev/null
[ -f "$_HERE/request-lib.sh" ] && . "$_HERE/request-lib.sh" || exit 0

sid=$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null) || exit 0
case "$sid" in ""|*[!A-Za-z0-9._-]*) exit 0 ;; esac

[ -n "${AUTODEV_NO_HANDOFF_GATE:-}" ] && exit 0
[ -f "$STATE/disable-handoff-gate" ] && exit 0
[ -f "$STATE/$sid.no-handoff-gate" ] && exit 0

tool=""
if [ "$mode" = pretool ]; then
  tool=$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null) || exit 0
  [ -n "$tool" ] || exit 0
fi

# Newest still-unsatisfied request for THIS session (pending_request_keys in
# request-lib.sh). Compared with -nt (sub-second where the filesystem has it): a
# compaction strictly newer than the request satisfies it; an exact tie is kept,
# since a lost request parks the session while a kept one costs at most one extra
# /compact. The key is the request's mtime in ns, so two requests filed within one
# second are still told apart.
req_key=0
pending_keys=" "
keys=$(pending_request_keys "$STATE" "$sid") || exit 0
for m in $keys; do
  pending_keys="$pending_keys$m "
  [ "$m" -gt "$req_key" ] && req_key=$m
done
# The watcher can only act on a session with a registered pane.
[ -e "$STATE/$sid.herdr-pane" ] || [ -e "$STATE/$sid.tmux-pane" ] || exit 0

# The bounds' markers (see header) of requests that are over go: a compaction
# satisfied them, which is end (a), or a newer request took their place. That the
# request is not there is no proof (I-1485): the watcher takes it away for the
# length of its send and puts it back with its old time when the send is refused,
# while a background agent of the session can call this gate. A marker lost there
# starts the bound again, or releases and alerts a second time. A request the bound
# released passes for good.
comp_key=$(date -r "$STATE/$sid.compacted" +%s%N 2>/dev/null) || comp_key=0
for f in "$STATE/$sid".gate-bound.* "$STATE/$sid".gate-refused.* "$STATE/$sid".gate-released.*; do
  [ -e "$f" ] || [ -L "$f" ] || continue
  m=${f##*.}
  case "$pending_keys" in *" $m "*) continue ;; esac
  case "$m" in
    ''|*[!0-9]*) ;;
    *) [ "$comp_key" -gt "$m" ] || [ "$req_key" -gt "$m" ] || continue ;;
  esac
  rm -f "$f" 2>/dev/null
done
[ "$mode" = pretool ] && [ "$req_key" != 0 ] && [ -e "$STATE/$sid.gate-released.$req_key" ] && exit 0

# A "screen presence unproved" flag names a pane the watcher types into: the
# pane is live and ours, only its screen was covered at the last send. It is
# never a reason to ask the human (I-449: the menu this notice ordered was
# itself the cover that kept the watcher out, for hours). Re-check the screen
# now; a clear composer drops the flag. Either way the request is gated as on
# any reachable pane, so the turn ends and the watcher's next attempt (at this
# Stop, or the sweep within 3 minutes) serves it. A pane that stays covered is
# the sweep's to report: needs-owner.list and one Slack line, never a menu.
# Any other flag is re-checked too before it can order a menu: one written by
# a process that could not reach the backend (a sandboxed command; seen in the
# I-449 first-use run) named a live pane "not live", and the notice then
# ordered the very menu that covers it. mux_session_reachable removes an
# ownership, no-pane or pane-gone flag when the pane is live and ours now.
presence_flag=0
if [ -s "$STATE/$sid.herdr-pane" ] && [ -f "$STATE/$sid.unreachable" ] && [ -f "$_HERE/mux-lib.sh" ]; then
  # shellcheck source=/dev/null
  . "$_HERE/mux-lib.sh"
  [ -f "$_HERE/limit-lib.sh" ] && . "$_HERE/limit-lib.sh"
  # Only a pane live and ours now is one the watcher will type into; a pane
  # gone or taken keeps the notice below (nothing else can reach it).
  if mux_session_reachable "$sid" >/dev/null 2>&1; then
    presence_flag=1
    mux_presence_flag_recheck "$sid" >/dev/null 2>&1 || true
  fi
fi

# gate_release_notify <held seconds>: end (c), once per request: one log line,
# then the covered-pane Slack line through the sweep's own record, so the
# episode gets one line whichever of the two sends first.
gate_release_notify(){
  local held=$1 f="$STATE/$sid.covered" since="" kind="" text_since
  [ -f "$_HERE/alert-lib.sh" ] && . "$_HERE/alert-lib.sh" || return 0
  [ -f "$_HERE/threshold-lib.sh" ] && . "$_HERE/threshold-lib.sh"
  alert_log "$sid" "GATE-RELEASE a handoff request was held ${held}s (bound ${gate_bound}s) under a covered screen (screen presence unproved) and no /compact came; tools pass for this request"
  # The episode is <sid>.covered (the watcher records each refused send). The
  # flag still stands after the re-check above, so the screen is covered now:
  # record that, which starts an episode when none is current.
  [ -f "$f" ] && read -r _ _ kind _ < "$f" 2>/dev/null
  case "$kind" in menu|login|other) ;; *) kind=other ;; esac
  autodev_cover_record "$sid" "$kind" 2>/dev/null || return 0
  read -r since _ < "$f" 2>/dev/null || return 0
  case "$since" in ''|*[!0-9]*) return 0 ;; esac
  # The line's minutes: since the episode began, or since this gate first held
  # the request, whichever is earlier.
  text_since=$since; [ "$gate_start" -lt "$since" ] && text_since=$gate_start
  # shellcheck disable=SC2034,SC2154  # al_* and alert_text: alert-lib.sh's interface
  _gate_slack(){
    alert_record_read "$sid"
    if [ "$al_episode" != "$since" ]; then al_episode=$since; al_slack=""; al_lane=""; fi
    alert_sent "$al_slack" && return 0
    alert_record_write "$sid" || return 0   # record before sending, as the sweep does
    alert_covered_text "$sid" "$kind" "$text_since"
    alert_slack_once "$sid" "$alert_text"
  }
  if [ -n "${AUTODEV_NO_FLOCK:-}" ] || ! command -v flock >/dev/null 2>&1; then
    _gate_slack
  else
    ( flock -w "${AUTODEV_ALERT_LOCK_WAIT:-10}" 9 || exit 0; _gate_slack ) 9>"$STATE/$sid.page.lock"
  fi
  return 0
}

# The bound (see header). Only a request (a numeric key, not a live cycle) on a
# pane this gate just found live and ours is bounded here.
if [ "$presence_flag" = 1 ]; then
  if [ ! -f "$STATE/$sid.unreachable" ]; then
    # (b) The flag cleared: the pane is clear, the watcher serves the request
    # at this turn's end, and this episode's bound is over.
    rm -f "$STATE/$sid".gate-bound.* 2>/dev/null
  elif [ "$mode" = pretool ] && case "$req_key" in ''|0|*[!0-9]*) false ;; esac; then
    gate_bound=${AUTODEV_GATE_BOUND:-600}
    case "$gate_bound" in ''|*[!0-9]*) gate_bound=600 ;; esac
    stamp="$STATE/$sid.gate-bound.$req_key"
    now=$(date +%s)
    gate_start=$(head -n1 "$stamp" 2>/dev/null)
    case "$gate_start" in
      ''|*[!0-9]*)
        # None yet, or not a stamp of ours (unreadable, a link): write it.
        rm -f "$stamp" 2>/dev/null
        (set -C; printf '%s\n' "$now" > "$stamp") 2>/dev/null
        gate_start=$(head -n1 "$stamp" 2>/dev/null)
        # A bound that cannot be measured fails open, as every error here does.
        case "$gate_start" in ''|*[!0-9]*) exit 0 ;; esac ;;
    esac
    if [ $(( now - gate_start )) -ge "$gate_bound" ]; then
      # (c) One claim per request: parallel calls release it once.
      (set -C; : > "$STATE/$sid.gate-released.$req_key") 2>/dev/null &&
        gate_release_notify "$(( now - gate_start ))"
      exit 0
    fi
  fi
fi

# ...and only on a herdr pane it has not refused (see header). mux_init prefers
# a non-empty herdr binding, so that is the binding the flag describes.
if [ -s "$STATE/$sid.herdr-pane" ] && [ -f "$STATE/$sid.unreachable" ] && [ "$presence_flag" = 0 ]; then
  # No request (a live cycle alone): stand down silently; that cycle aborts.
  [ "$req_key" != 0 ] || exit 0
  notice="$STATE/$sid.unreachable-notice.$req_key"
  asked="$STATE/$sid.unreachable-asked.$req_key"
  # The reason is the watcher's own text; keep one printable line of it.
  why=$(head -n 1 "$STATE/$sid.unreachable" 2>/dev/null | tr -cd '[:print:]' | cut -c1-200)
  why=${why:-reason unknown}
  # A Persona seat (threshold-lib.sh's test: its working folder is under
  # ~/Persona/<name>/) runs unattended, and an open menu is the very cover that
  # parks it and holds its lane messages. It is never told to open one, for any
  # reason in the flag: it ends its turn, the watcher retries at every sweep,
  # and if the pane stays unreachable the sweep's stuck-seat alert
  # (auto-handoff-sweep.sh) reaches a person on Slack and persona:method. The
  # sweep judges a Persona seat from <sid>.workdir alone, so a folder known only
  # from this hook's cwd is written there first: the seat this gate spares the
  # menu is the seat the sweep alerts for. Without threshold-lib.sh, the menu is
  # kept.
  persona=0
  if [ -f "$_HERE/threshold-lib.sh" ] && . "$_HERE/threshold-lib.sh"; then
    if [ ! -s "$STATE/$sid.workdir" ]; then
      wd=$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null | head -n 1)
      if [ -n "$wd" ]; then
        { printf '%s\n' "$wd" > "$STATE/$sid.workdir.tmp.$$" &&
          mv -f "$STATE/$sid.workdir.tmp.$$" "$STATE/$sid.workdir"; } 2>/dev/null ||
          rm -f "$STATE/$sid.workdir.tmp.$$" 2>/dev/null
      fi
    fi
    autodev_persona_seat "$STATE" "$sid" && persona=1
  fi
  # <sid>.spared proves a live seat was spared the menu while this flag stood.
  # The sweep alerts for a pane not owned or gone only on that proof, so a
  # session that died with its request pending, its pane since recycled or
  # closed, pages no one.
  [ "$persona" = 1 ] && touch "$STATE/$sid.spared" 2>/dev/null
  if [ "$persona" = 1 ]; then
    ask="automation cannot reach this session's pane ($why), so no /compact will arrive yet. This is a Persona seat: do not call AskUserQuestion, since a menu covers the pane and holds its lane messages. Finish the step in hand and end your turn; the watcher retries at every sweep, and if the pane stays unreachable a person is alerted on Slack and persona:method."
  else
    ask="automation cannot reach this session's pane ($why), so no /compact will arrive. Before any other work, call the AskUserQuestion tool now with one question: say that automation cannot reach this pane ($why) and that the user must type /compact in this pane. Offer the options \"I will type /compact now\" (Recommended) and \"Continue without compacting\"."
  fi
  # One notice per request. noclobber makes the claim atomic, so parallel tool
  # calls and a racing Stop deliver it once. A claim drops the markers of older
  # requests that are gone or satisfied, and keeps those of every request still
  # pending, so cancelling a newer request does not re-notify an older one. Keys
  # above req_key belong to requests filed after the scan above; keep them too.
  claim_notice() {
    (set -C; : > "$notice") 2>/dev/null || return 1
    local f k
    for f in "$STATE/$sid".unreachable-notice.* "$STATE/$sid".unreachable-asked.* "$STATE/$sid".unreachable-repeat.*; do
      k=${f##*.}
      case "$k" in ''|*[!0-9]*) continue ;; esac
      [ "$k" -lt "$req_key" ] || continue
      case "$pending_keys" in *" $k "*) ;; *) rm -f "$f" 2>/dev/null ;; esac
    done
    return 0
  }
  if [ "$mode" = stop ] && [ "$persona" = 1 ]; then
    # A Persona seat's turn has ended, which is what its notice asks for. A
    # Stop block would only start another turn. Claim the notice so the Stop
    # hook's prose fallback stays silent too, and let the Stop launch the
    # watcher, which retries the pane.
    claim_notice || true
    exit 3
  fi
  if [ "$mode" = stop ]; then
    if [ ! -f "$notice" ]; then
      # The session filed the request and ended its turn with no tool call: this
      # Stop gives the notice. A claim lost to a racing caller means the notice
      # was given (silent, still owned); a claim that failed for any other
      # reason leaves the Stop fallback in charge.
      if claim_notice; then
        jq -nc --arg r "Handoff pending, but $ask" '{decision:"block",reason:$r}'
        exit 3
      fi
      [ -f "$notice" ] && exit 3
      exit 0
    fi
    # Repeat once per request, and only if no question was asked. A failed claim
    # means no repeat, but ownership holds, so no prose notice follows.
    if [ ! -f "$asked" ] && (set -C; : > "$STATE/$sid.unreachable-repeat.$req_key") 2>/dev/null; then
      jq -nc --arg r "Your turn ended without asking the user. Handoff pending, but $ask" \
        '{decision:"block",reason:$r}'
    fi
    exit 3
  fi
  if [ "$tool" = AskUserQuestion ]; then
    # Record the question only after the notice, so an earlier unrelated one
    # does not cancel the repeat.
    [ -f "$notice" ] && : > "$asked" 2>/dev/null
    exit 0
  fi
  # Any claim failure fails open (no notice, allow).
  claim_notice || exit 0
  tail_="Tools are not gated for this request: after asking, retry this call and carry on."
  [ "$persona" = 1 ] && tail_="Tools are not gated for this request."
  jq -nc --arg r "handoff pending, but $ask $tail_" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
fi
[ "$mode" = pretool ] || exit 0

# The alert of a request released after refused sends: one Slack line and one lane
# line to the Method Persona. Recorded in <sid>.compact-wait-alert under the
# request's time, where the sweep's 30-minute alarm for the same request reads it.
# A covered-pane episode that is current names the same pane: what the sweep has sent
# for it counts here, and what goes out here counts there.
# shellcheck disable=SC2034,SC2154  # al_* and alert_text: alert-lib.sh's interface
_gate_refused_alert(){ # $1 = minutes since the first refusal, $2 = the last refusal
  local since="" last="" c_slack="" c_lane="" ep=$(( req_key / 1000000000 ))
  # The compaction can have come while this waited for the page lock.
  comp_key=$(date -r "$STATE/$sid.compacted" +%s%N 2>/dev/null) || comp_key=0
  if [ "$comp_key" -gt "$req_key" ]; then
    alert_log "$sid" "ALERT not sent: the session compacted after its request was released"
    return 0
  fi
  [ -f "$STATE/$sid.covered" ] && read -r since last _ < "$STATE/$sid.covered" 2>/dev/null
  case "$since" in ''|*[!0-9]*) since="" ;; esac
  case "$last" in ''|*[!0-9]*) since="" ;; esac
  [ -n "$since" ] && [ $(( now - last )) -gt "${AUTODEV_COVER_GAP:-900}" ] && since=""
  if [ -n "$since" ]; then
    alert_record_read "$sid"
    [ "$al_episode" = "$since" ] && { c_slack=$al_slack; c_lane=$al_lane; }
  fi
  alert_record_read "$sid" compact-wait
  if [ "$al_episode" != "$ep" ]; then al_episode=$ep; al_slack=""; al_lane=""; fi
  alert_sent "$al_slack" || al_slack=$c_slack
  alert_sent "$al_lane" || al_lane=$c_lane
  # Record before sending, as the sweep does.
  alert_record_write "$sid" compact-wait || return 0
  if ! alert_sent "$al_slack" || ! alert_sent "$al_lane"; then
    alert_refused_text "$sid" "$1" "$2"
    alert_slack_once "$sid" "$alert_text" compact-wait || return 0
    alert_lane_once "$sid" "$alert_text" "$sid:gate-refused:$req_key" compact-wait || return 0
  fi
  [ -n "$since" ] || return 0
  al_episode=$since
  alert_record_write "$sid" || return 0
}

# The second bound (see header). A stamp is evidence that a send was refused; one
# that is a link, that cannot be read, or that holds no usable time, is written
# again with the time now, so the request is still bounded.
case "$req_key" in 0|*[!0-9]*) refused="" ;; *) refused="$STATE/$sid.gate-refused.$req_key" ;; esac
if [ -n "$refused" ] && { [ -e "$refused" ] || [ -L "$refused" ]; }; then
  refused_bound=${AUTODEV_GATE_REFUSED_BOUND:-900}
  case "$refused_bound" in ''|*[!0-9]*) refused_bound=900 ;; esac
  now=$(date +%s)
  if ! first=$(gate_refused_since "$refused" "$now"); then
    first=$now
    # A bound that cannot be measured fails open, as every error here does.
    gate_refused_write "$refused" "$first" "$(gate_refused_what "$refused")" || exit 0
  fi
  if [ $(( now - first )) -ge "$refused_bound" ]; then
    what=$(gate_refused_what "$refused")
    # One claim per request, the claim of (c): parallel calls, and the two bounds,
    # release it once.
    released="$STATE/$sid.gate-released.$req_key"
    (set -C; : > "$released") 2>/dev/null || exit 0
    # Look again under the claim: a send can have landed, or the watcher can have
    # taken the request for a new try, since the first look. Then nothing is held
    # now, and there is nothing to release.
    if ! pending_request_keys "$STATE" "$sid" | grep -qxF "$req_key" ||
       [ "$(gate_refused_since "$refused" "$now")" != "$first" ]; then
      rm -f "$released" 2>/dev/null
      exit 0
    fi
    # shellcheck source=/dev/null
    [ -f "$_HERE/alert-lib.sh" ] && . "$_HERE/alert-lib.sh" || exit 0
    # shellcheck source=/dev/null
    [ -f "$_HERE/threshold-lib.sh" ] && . "$_HERE/threshold-lib.sh"
    alert_log "$sid" "GATE-RELEASE a handoff request was held for $(( now - first ))s (bound ${refused_bound}s) since its first refused send (last refusal: $what) and no /compact came; tools pass for this request"
    # mux-lib.sh and the pane: for the seat's name in the alert.
    # shellcheck source=/dev/null
    command -v mux_init >/dev/null 2>&1 || { [ -f "$_HERE/mux-lib.sh" ] && . "$_HERE/mux-lib.sh"; }
    command -v mux_init >/dev/null 2>&1 && mux_init "$sid" >/dev/null 2>&1
    held_min=$(( (now - first) / 60 ))
    if [ -n "${AUTODEV_NO_FLOCK:-}" ] || ! command -v flock >/dev/null 2>&1; then
      _gate_refused_alert "$held_min" "$what" >/dev/null 2>&1
    else
      ( flock -w "${AUTODEV_ALERT_LOCK_WAIT:-10}" 9 ||
          { alert_log "$sid" "ALERT page lock busy — no alert for this release; the sweep tells of a compact-request pending 30 min"; exit 0; }
        _gate_refused_alert "$held_min" "$what" ) 9>"$STATE/$sid.page.lock" >/dev/null 2>&1
    fi
    exit 0
  fi
fi

# Housekeeping also takes the cycle lock. Only a phase marker naming its live
# owner proves the watcher has entered /handoff, before the session files a
# request. An abandoned marker cannot engage the gate on its own.
cycle_live=0
lock="$STATE/$sid.cycle.lock"
if autodev_lock_path_present "$lock"; then
  autodev_lock_read_owner "$lock"
  lpid=$lock_owner_pid
  phase_pid=$(cat "$STATE/$sid.cycle-handoff" 2>/dev/null) || phase_pid=
  if [ -n "$lpid" ] && [ "$phase_pid" = "$lpid" ] && kill -0 "$lpid" 2>/dev/null; then
    cycle_live=1
    if [ "$req_key" = 0 ]; then
      # Stable across hook calls, distinct when a later cycle replaces the lock.
      cycle_key=$(autodev_lock_object_signature "$lock") || exit 0
      req_key="cycle:$lpid:$cycle_key"
    fi
  fi
fi
[ "$req_key" != 0 ] || exit 0

# --- path helpers ------------------------------------------------------------
# Two kinds of caller. Bash commands are expanded by the shell AFTER this hook
# approves them, so $HOME / ~ spellings are legitimate there (matched textually,
# then checked against the real filesystem). File tools (Write, Read, ...) never
# expand anything: they take an absolute path, and only that is accepted.
# Either way the REAL path must stay inside the directory — a symlink in
# handoffs/ pointing out must not carry a write with it.
rest=""
strip_dir() { # $1 = word, $2 = handoffs|state ; sets $rest
  local w=$1 p
  local -a pre
  if [ "$2" = handoffs ]; then
    pre=("$HANDOFFS" '$HOME/agents/handoffs' '${HOME}/agents/handoffs' '~/agents/handoffs' '$AUTODEV_HOME/handoffs' '${AUTODEV_HOME}/handoffs')
  else
    pre=("$STATE" '$HOME/agents/state' '${HOME}/agents/state' '~/agents/state' '$AUTODEV_HOME/state' '${AUTODEV_HOME}/state')
  fi
  for p in "${pre[@]}"; do
    case "$w" in "$p"/*) rest=${w#"$p"/}; return 0 ;; esac
  done
  return 1
}
no_dotdot() { case "/$1/" in */../*) return 1 ;; esac; return 0; }
# real_inside <path> <dir>: <path> resolves (symlinks followed, not required to exist) to <dir> or below it.
real_inside() {
  local rp rd
  rp=$(realpath -m -- "$1" 2>/dev/null) && rd=$(realpath -m -- "$2" 2>/dev/null) || return 1
  case "$rp" in "$rd"|"$rd"/*) return 0 ;; esac
  return 1
}
# readable_ok (Bash words): under handoffs/, or this session's own state file.
readable_ok() {
  local w=$1 s
  no_dotdot "$w" || return 1
  if strip_dir "$w" handoffs; then real_inside "$HANDOFFS/$rest" "$HANDOFFS"; return; fi
  if strip_dir "$w" state; then
    case "$rest" in */*) return 1 ;; esac
    for s in "$sid" '$sid' '${sid}'; do
      case "$rest" in "$s".*|"$s") real_inside "$STATE/$rest" "$STATE"; return ;; esac
    done
  fi
  return 1
}
# latest_ok (Bash words): a handoffs/.latest* file (pointer writes).
latest_ok() {
  no_dotdot "$1" || return 1
  strip_dir "$1" handoffs || return 1
  case "$rest" in */*) return 1 ;; .latest*) real_inside "$HANDOFFS/$rest" "$HANDOFFS"; return ;; esac
  return 1
}
# File tools: absolute, real path under handoffs/ (or, for reads, this session's state file).
file_write_ok() { case "$1" in /*) real_inside "$1" "$HANDOFFS" ;; *) return 1 ;; esac; }
file_read_ok() {
  local rp rs
  case "$1" in /*) ;; *) return 1 ;; esac
  real_inside "$1" "$HANDOFFS" && return 0
  rp=$(realpath -m -- "$1" 2>/dev/null) && rs=$(realpath -m -- "$STATE" 2>/dev/null) || return 1
  case "$rp" in "$rs"/*) rp=${rp#"$rs"/} ;; *) return 1 ;; esac
  case "$rp" in */*) return 1 ;; "$sid"|"$sid".*) return 0 ;; esac
  return 1
}

declare -A VARS=()
unq() { local w=$1; w=${w//\"/}; w=${w//\'/}; printf '%s' "$w"; }
resolve() { # $1 = word -> path text, resolving variables set earlier in this command
  local w; w=$(unq "$1")
  case "$w" in
    '$'[A-Za-z_]*|'${'*'}')
      local n=${w#\$}; n=${n#\{}; n=${n%\}}
      if [ -n "${VARS[$n]+x}" ]; then printf '%s' "${VARS[$n]}"; return; fi ;;
  esac
  printf '%s' "$w"
}

# --- one simple statement of a Bash command ----------------------------------
stmt_ok() {
  local s=$1 cmd w
  s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}
  s=${s#do }; s=${s#\{ }; s=${s% \}}; s=${s#then }
  s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}
  case "$s" in ""|done|break|fi|true|"}"|"{") return 0 ;; esac

  # 'for x in "word" "word"' — loop header
  if [[ "$s" =~ ^for\ [A-Za-z_][A-Za-z0-9_]*\ in\ [-A-Za-z0-9_./\$\"\{\}~\ ]+$ ]]; then return 0; fi

  # NAME=value — remember handoffs/.latest* targets so $tmp resolves later
  if [[ "$s" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(\"[^\"]*\"|\'[^\']*\'|[^[:space:]\"\']*)$ ]]; then
    local n=${BASH_REMATCH[1]} v; v=$(unq "${BASH_REMATCH[2]}")
    VARS[$n]=$v
    return 0
  fi

  # [ -x "path" ]
  if [[ "$s" =~ ^\[\ -[a-z]\ \"[^\"]*\"\ \]$ ]]; then return 0; fi

  # printf ... > handoffs/.latest*   (the only output redirection allowed)
  if [[ "$s" =~ ^printf\ (.*)\ \>\ ([^[:space:]]+)$ ]]; then
    local pargs=${BASH_REMATCH[1]} ptarget=${BASH_REMATCH[2]}
    [[ "$pargs" =~ ^[-A-Za-z0-9_./\$\"\'\{\}%\\~\ ]+$ ]] || return 1
    latest_ok "$(resolve "$ptarget")" && return 0
    return 1
  fi
  case "$s" in *'>'*|*'<'*) return 1 ;; esac

  read -r cmd s <<<"$s"
  case "$cmd" in
    ls|cat|stat)
      local -a words; read -ra words <<<"$s"
      for w in "${words[@]}"; do
        case "$w" in -*) continue ;; esac
        readable_ok "$(resolve "$w")" || return 1
      done
      [ "${#words[@]}" -gt 0 ] || return 1
      return 0 ;;
    mv)
      local -a words; read -ra words <<<"$s"
      [ "${#words[@]}" -eq 2 ] || return 1
      latest_ok "$(resolve "${words[0]}")" && latest_ok "$(resolve "${words[1]}")" ;;
    bash|sh)
      [[ "$s" =~ ^(\"?[^[:space:]\"]*request-handoff\.sh\"?|\"?\$\{?rh\}?\"?)([\ ].*)?$ ]] || return 1
      [[ "${BASH_REMATCH[2]:-}" =~ ^[-A-Za-z0-9_=./:@,+\$\"\'\{\}~\ ]*$ ]] ;;
    *) return 1 ;;
  esac
}

bash_ok() {
  local c=$1 stmt
  case "$c" in *'$('*|*'`'*|*'<'*|*'('*|*')'*) return 1 ;; esac
  c=${c//2>\/dev\/null/}; c=${c//2>&1/}; c=${c//>\/dev\/null/}
  c=${c//&&/;}; c=${c//||/;}; c=${c//$'\n'/;}
  case "$c" in *'|'*|*'&'*) return 1 ;; esac
  local IFS=';'
  # shellcheck disable=SC2086
  set -f; set -- $c; set +f
  IFS=$' \t\n'
  for stmt in "$@"; do stmt_ok "$stmt" || return 1; done
  return 0
}

allowed() {
  local p
  # Probe: test/test-handoff-gate.sh already uses Agent/Task in synthetic
  # PreToolUse fixtures; slack-ask/SKILL.md documents Bash run_in_background.
  # No captured payload/docs here confirm launch vs resume names, SendMessage,
  # or the background flag's exact nesting. Deny those names conservatively and
  # check tool_input.run_in_background, matching the hook's tool_input envelope.
  case "$tool" in
    AskUserQuestion) return 0 ;;   # a question to the user is never new work
    Agent|Task|SendMessage) return 1 ;;
    Bash)
      p=$(printf '%s' "$input" | jq -r '.tool_input.run_in_background == true' 2>/dev/null) || exit 0
      [ "$p" = true ] && return 1 ;;
  esac
  # The full handoff workflow includes git commits, recording state, and shell
  # setup/migration commands. Only delegated/background work is gated mid-cycle.
  [ "$cycle_live" = 1 ] && return 0
  case "$tool" in
    Write|Edit|MultiEdit|NotebookEdit)
      p=$(printf '%s' "$input" | jq -r '.tool_input.file_path // .tool_input.notebook_path // empty' 2>/dev/null) || exit 0
      [ -n "$p" ] && file_write_ok "$p" ;;
    Read|Grep|Glob|LS)
      p=$(printf '%s' "$input" | jq -r '.tool_input.file_path // .tool_input.path // empty' 2>/dev/null) || exit 0
      [ -n "$p" ] && file_read_ok "$p" ;;
    Bash)
      p=$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
      [ -n "$p" ] && bash_ok "$p" ;;
    *) return 1 ;;
  esac
}

allowed && exit 0

# --- deny, escalating to continue:false from the 3rd denial of this request ----
cnt=0
if [ -f "$STATE/$sid.gate-denials" ]; then
  read -r dk dc < "$STATE/$sid.gate-denials" 2>/dev/null || true
  [ "${dk:-}" = "$req_key" ] && case "${dc:-}" in ''|*[!0-9]*) ;; *) cnt=$dc ;; esac
fi
cnt=$((cnt + 1))
printf '%s %s\n' "$req_key" "$cnt" > "$STATE/$sid.gate-denials.tmp.$$" 2>/dev/null &&
  mv -f "$STATE/$sid.gate-denials.tmp.$$" "$STATE/$sid.gate-denials" 2>/dev/null ||
  rm -f "$STATE/$sid.gate-denials.tmp.$$" 2>/dev/null

if [ "$cnt" -ge 3 ]; then
  printf '%s\n' '{"continue":false,"stopReason":"handoff pending: stopping so the watcher can compact"}'
else
  jq -nc --arg r 'handoff pending: end your turn now so the watcher can compact; do not start new work' \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
fi
exit 0
