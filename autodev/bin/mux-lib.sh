#!/usr/bin/env bash
# mux-lib.sh — terminal-multiplexer abstraction for the autodev watchers.
#
# Lets the auto-handoff / Phoenix watchers drive a Claude Code session whether it
# was launched inside herdr (preferred) or tmux (fallback). herdr wins when a
# session is somehow registered under both (e.g. tmux running inside a herdr pane).
#
# Sourced by:
#   registration side — cc-statusline.sh, cc-stop-hook.sh  (run in CC's env)
#   driver side       — auto-handoff-watch.sh, session-resume-watch.sh (detached),
#                       pm-nudge-sweep.sh (sets MUX/PANE itself, no mux_init)
#
# Registration writes ~/agents/state/<sid>.{herdr-pane,tmux-pane}.
# The driver calls `mux_init "<sid>"` once, which sets two globals:
#     MUX  = herdr | tmux | ""     ("" => no registered pane; caller should skip)
#     PANE = backend pane id       (herdr "w1:p1", tmux "%3")
#     MUX_SESSION = owning session id
# and then runs every pane operation through the mux_* helpers below.
#
# This file only defines constants + functions. Sourcing it runs nothing and
# changes no shell options (a library must not impose `set -eu` on its callers).
# It drops one variable: MUX_SCROLLED_OK, the scrolled-pane opt-in (I-1023),
# which only the auto-handoff watcher may set, after it sources this file. An
# exported copy must not reach pm-nudge or the resume watcher, and unset also
# drops the export flag, so the watcher's own assignment stays in its shell.
unset MUX_SCROLLED_OK

# CC "busy" markers — while any is on screen, typed input is QUEUED, not run.
# Used for tmux busy-detection and as the herdr fallback when agent_status is
# unavailable. Single source of truth (was duplicated in each watcher).
MUX_BUSY_RE='esc to interrupt|Crunching|Compacting|Waiting for [0-9]|Press up to edit queued|Running [0-9]+ (shell|command)|Running .*command…|Running .*shell'

# "Awaiting the human" markers — an open AskUserQuestion menu, a permission
# prompt, or any other dialog. Typed text plus Enter into one of these does not
# queue: it ANSWERS it, with whatever option is pre-highlighted (usually the one
# the agent marked "(Recommended)"), and the agent receives that as the owner's
# decision. So these are matched on the dialog's own chrome, never on question
# wording, and only at the very bottom of the pane, where Claude Code draws the
# live dialog — the same strings further up are transcript, not a dialog.
#
# The tails below exclude a recognized trailing status/footer block first.
# This keeps notices from hiding live dialog chrome while leaving older quoted
# dialog text above the live prompt outside the short matching windows.
#   footer (last 3 non-empty dialog lines, case-insensitive): every question view
#     (single-select, multi-select, multi-question tabs, preview) ends in
#     "Enter to select · … to navigate · Esc to cancel"; permission prompts end
#     in "Esc to cancel · Tab to amend"; MCP forms in "Enter to confirm".
#   cursor (last 4 non-empty lines): a numbered row under the "❯" selector. The
#     "Review your answers" screen draws no footer at all, only
#     "❯ 1. Submit answers / 2. Cancel", so the footer alone misses it. Claude
#     Code may draw U+00A0 (no-break space) after "❯" (I-1046, I-1047). Neither
#     grep nor mawk counts it as [[:space:]] in any locale, so the pattern names
#     its two bytes: as bytes in C, as one character in a UTF-8 locale.
#   yes/no (last 6 non-empty lines): numbered Yes/No rows of a permission prompt
#     from builds that draw neither footer nor cursor on them.
# Fixtures: autodev/test/fixtures/panes/.
MUX_AWAIT_FOOTER_RE='esc to cancel|enter to select|enter to confirm|tab to amend|press enter to continue|\(y/n\)|\[y/n\]'
MUX_AWAIT_CURSOR_RE='^([[:space:]]|'$'\xc2\xa0'')*❯([[:space:]]|'$'\xc2\xa0'')*[0-9]+\.'
MUX_AWAIT_YESNO_RE='^[[:space:]]*(❯[[:space:]]*)?[0-9]+\.[[:space:]]+(Yes|No)([^[:alnum:]]|$)'

# The herdr executable. A seam for the tests and for pm-nudge-sweep.sh, which
# carries its own override (PM_NUDGE_HERDR).
: "${MUX_HERDR:=herdr}"

: "${AUTODEV_HOME:=$HOME/agents}"
: "${STATE:=$AUTODEV_HOME/state}"

# Shared by the Claude status line and the send-boundary presence check.
mux_session_tag(){ printf '⟨cc:%s⟩' "${1:0:8}"; }

# --- herdr server --------------------------------------------------------------
# A named herdr server (`herdr --session <name>`, as factory-machine's seat
# starts) has its own socket and its own pane ids: its first pane is w1:p1, the
# same id as the default server's. herdr tells a pane's CLI its server through
# HERDR_SOCKET_PATH. Registration records a socket other than the default in
# <sid>.herdr-socket; mux_init selects it, so every herdr call for that session
# reaches the server that owns its pane, whatever socket the driver inherited.
# No socket file means the default server.
mux_default_socket(){ printf '%s/herdr/herdr.sock' "${XDG_CONFIG_HOME:-$HOME/.config}"; }

# Export HERDR_SOCKET_PATH for <sid>'s server, or unset it for the default one,
# and set MUX_SERVER_TAG, which keys the reverse owner file by server. Returns 1
# on an unusable socket record: the caller must not fall back to the default
# server, whose w1:p1 is another session's pane.
mux_select_server(){ # $1 sid
  local v=""
  MUX_SERVER_TAG=""
  [ -s "$STATE/$1.herdr-socket" ] && v=$(head -n1 "$STATE/$1.herdr-socket" 2>/dev/null)
  if [ -z "$v" ]; then unset HERDR_SOCKET_PATH; return 0; fi
  case "$v" in /*) ;; *) return 1 ;; esac
  export HERDR_SOCKET_PATH="$v"
  MUX_SERVER_TAG=$(mux_server_tag "$v")
}

# The owner-file key of a server socket: empty for the default server (no
# socket, or the default one), the path's cksum otherwise.
mux_server_tag(){ # $1 socket path
  case "$1" in ""|"$(mux_default_socket)") return 0 ;; esac
  printf '%s' "$1" | cksum | cut -d' ' -f1
}

# The server socket this pane's own environment names, as registration records
# it: empty for the default server or an unusable value.
mux_env_socket(){
  local v="${HERDR_SOCKET_PATH:-}"
  case "$v" in /*) ;; *) return 0 ;; esac
  case "$v" in *$'\n'*) return 0 ;; esac
  [ "$v" = "$(mux_default_socket)" ] && return 0
  printf '%s' "$v"
}

# --- registration side (runs in CC's env, from the hooks) --------------------
# Reverse pane->owner mapping file for a (mux, pane-id) pair. The pane id is
# sanitized (':' and '%' -> '_') so it is a safe flat filename. This is the
# tmux-side source of truth: the last rendered session wins. For herdr, the
# reverse file is combined with the current label and ctx freshness; registration
# replaces an obsolete owner only after validating that evidence. A pane of a
# named herdr server has its own file, keyed by $3 when given, else by
# MUX_SERVER_TAG (set by mux_init). A caller that reads its own pane's file
# passes mux_server_tag of mux_env_socket.
mux_owner_file(){ # $1 = mux, $2 = paneid, $3 = server tag (optional)
  local tag="" st="${3-${MUX_SERVER_TAG:-}}"
  [ "$1" = herdr ] && [ -n "$st" ] && tag="s$st-"
  printf '%s/.paneowner-%s-%s%s' "$STATE" "$1" "$tag" "$(printf '%s' "$2" | tr ':%' '__')"
}

mux_register(){ # $1 = sid
  local sid="$1" f o
  [ -n "$sid" ] || return 0
  case "$sid" in *[!A-Za-z0-9._-]*|.|..) return 0 ;; esac
  if [ "${HERDR_ENV:-}" = "1" ] && [ -n "${HERDR_PANE_ID:-}" ]; then
    # The socket first: the validation below selects the server through it.
    _mux_register_socket "$sid"
    _mux_register_herdr "$sid"
  fi
  # The TAB owning this pane, for the label badges (cache-warm-watch.sh). herdr
  # exports it alongside the pane id; the tab registration remains env-only.
  if [ "${HERDR_ENV:-}" = "1" ] && [ -n "${HERDR_TAB_ID:-}" ]; then
    f="$STATE/$sid.herdr-tab"
    printf '%s\n' "$HERDR_TAB_ID" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f" 2>/dev/null
  fi
  if [ -n "${TMUX_PANE:-}" ]; then
    f="$STATE/$sid.tmux-pane"
    printf '%s\n' "$TMUX_PANE" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f" 2>/dev/null
    o=$(mux_owner_file tmux "$TMUX_PANE")
    printf '%s\n' "$sid" > "$o.tmp" 2>/dev/null && mv "$o.tmp" "$o" 2>/dev/null
  fi
}

# Record this pane's server socket when it is not the default one; drop a stale
# record when the session is back on the default server. Written only on change.
_mux_register_socket(){ # $1 sid
  local f="$STATE/$1.herdr-socket" v cur=""
  v=$(mux_env_socket)
  [ -f "$f" ] && cur=$(head -n1 "$f" 2>/dev/null)
  [ "$v" = "$cur" ] && [ -n "$v" ] && return 0
  if [ -z "$v" ]; then rm -f "$f" 2>/dev/null; return 0; fi
  printf '%s\n' "$v" > "$f.tmp.$$" 2>/dev/null && mv "$f.tmp.$$" "$f" 2>/dev/null
  rm -f "$f.tmp.$$" 2>/dev/null
  return 0
}

# Most statusline renders only read this stamp and the cached binding. Slow
# validation runs on a changed env/binding pair, an unreachable flag, or expiry.
# Cache BOTH ids so a permanently stale inherited env does not defeat the throttle.
_mux_register_herdr(){ # $1 sid
  local sid=$1 f="$STATE/$1.herdr-pane" stamp="$STATE/$1.herdr-register-check"
  local cached="" checked=0 checked_env="" checked_pane="" now
  if [ ! -s "$f" ]; then
    # Never replace a concurrent resolver's result during initial publication.
    printf '%s\n' "$HERDR_PANE_ID" > "$f.tmp.$$" 2>/dev/null &&
      ln "$f.tmp.$$" "$f" 2>/dev/null
    rm -f "$f.tmp.$$" 2>/dev/null
  fi
  [ -s "$f" ] && cached=$(cat "$f" 2>/dev/null)
  [ -f "$stamp" ] && read -r checked checked_env checked_pane < "$stamp"
  case "$checked" in ''|*[!0-9]*) checked=0 ;; esac
  now=$(date +%s)
  if [ -n "$cached" ] && [ ! -f "$STATE/$sid.unreachable" ] &&
     [ "$checked_env" = "$HERDR_PANE_ID" ] && [ "$checked_pane" = "$cached" ] &&
     [ "$(( now - checked ))" -ge 0 ] && [ "$(( now - checked ))" -lt 60 ]; then
    return 0
  fi

  # A background worker can carry the spawning pane's id indefinitely. Prefer
  # the resolved binding, trying the env only when that binding cannot be used.
  if ! mux_session_reachable "$sid" && [ "$PANE" != "$HERDR_PANE_ID" ]; then
    MUX=herdr; MUX_SESSION=$sid; PANE=$HERDR_PANE_ID
    if mux_pane_live && mux_pane_owned_by "$sid"; then
      printf '%s\n' "$PANE" > "$f.tmp.$$" 2>/dev/null && mv "$f.tmp.$$" "$f" 2>/dev/null
    fi
  fi
  if mux_session_reachable "$sid"; then
    if ! _mux_claim_herdr "$sid"; then
      mux_session_reachable "$sid" || true
      return 0
    fi
    # Recheck after the claim; a competing statusline can update its ctx while
    # waiting for the per-pane claim lock. Failed checks retain the visible flag.
    mux_session_reachable "$sid" || return 0
    printf '%s %s %s\n' "$now" "$HERDR_PANE_ID" "$PANE" > "$stamp.tmp.$$" 2>/dev/null &&
      mv "$stamp.tmp.$$" "$stamp" 2>/dev/null
  fi
  return 0
}

# Re-evaluate under the per-pane lock, then atomically REPLACE the reverse file.
# A dead former owner must not reserve a recycled pane forever. flock releases
# automatically on exit, so an interrupted registration leaves no stuck lock.
_mux_claim_herdr(){ # $1 sid; uses the resolved MUX/PANE
  (
    local sid=$1 o
    o=$(mux_owner_file herdr "$PANE")
    command -v flock >/dev/null 2>&1 || return 1
    exec 9>"$o.lock" || return 1
    flock -n 9 || return 1
    mux_pane_owned_by "$sid" || return 1
    printf '%s\n' "$sid" > "$o.tmp.$$" 2>/dev/null &&
      mv "$o.tmp.$$" "$o" 2>/dev/null
  )
}

# --- driver side (runs detached in the watchers) -----------------------------
# Resolve MUX + PANE (+ TAB, when the backend has one) from the registered state
# files. herdr takes precedence.
# Returns 0 when a registration exists, 1 when none (caller should exit).
mux_init(){ # $1 = sid
  local sid="$1" v
  MUX=""; PANE=""; TAB=""; MUX_SESSION="$sid"; MUX_SERVER_TAG=""
  # No pane get of this seat's pane yet: a terminal read for another seat must
  # not name the record a still-offset reset clears (I-1023 r7).
  MUX_VIEW_TERM=""; MUX_VIEW_ASESS=""
  [ -s "$STATE/$sid.herdr-tab" ] && TAB=$(cat "$STATE/$sid.herdr-tab" 2>/dev/null)
  if [ -s "$STATE/$sid.herdr-pane" ]; then
    v=$(cat "$STATE/$sid.herdr-pane" 2>/dev/null)
    if [ -n "$v" ]; then
      mux_select_server "$sid" || return 1
      MUX="herdr"; PANE="$v"; return 0
    fi
  fi
  if [ -s "$STATE/$sid.tmux-pane" ]; then
    v=$(cat "$STATE/$sid.tmux-pane" 2>/dev/null)
    if [ -n "$v" ]; then MUX="tmux"; PANE="$v"; return 0; fi
  fi
  return 1
}

# The pane's working directories, one per line (herdr: cwd and foreground_cwd).
# Prints nothing when unknown. Read-only.
mux_pane_cwd(){
  case "$MUX" in
    tmux)  tmux display-message -p -t "$PANE" '#{pane_current_path}' 2>/dev/null ;;
    herdr) "$MUX_HERDR" pane get "$PANE" 2>/dev/null \
             | jq -r '(.result.pane // .result) | (.cwd, .foreground_cwd)
                      | select(type == "string" and length > 0)' 2>/dev/null ;;
    *) : ;;
  esac
}

# Is the registered pane still live? 0 = live, 1 = gone/unknown.
mux_pane_live(){
  case "$MUX" in
    tmux)  tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -qx "$PANE" ;;
    herdr) "$MUX_HERDR" pane get "$PANE" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

_mux_ctx_fresher(){ # $1 possible live owner, $2 our session
  [ -f "$STATE/$1.ctx" ] &&
    { [ ! -f "$STATE/$2.ctx" ] || [ "$STATE/$1.ctx" -nt "$STATE/$2.ctx" ]; }
}

# Effective owner, shared by every watcher ownership gate. A stale herdr
# agent_session label alone cannot establish that a pane has been recycled.
# A reverse owner yields to our current label when its ctx is missing or not
# newer than ours. A fresher other ctx still proves live ownership and refuses.
# Unknown herdr ownership prints nothing; driving requires positive ownership.
# Returns 2 when the herdr read failed: what it printed then rests on local
# files alone, and every caller that can clear, set or drive treats it as
# unknown (I-903). `[ "$(mux_pane_owner)" = ... ]` drops that return code; test
# ownership with mux_pane_owned_by instead.
mux_pane_owner(){
  local o registered="" hint="" ours="${MUX_SESSION:-}" out="" rc=0
  o=$(mux_owner_file "$MUX" "$PANE")
  [ -s "$o" ] && registered=$(cat "$o" 2>/dev/null)
  if [ "$MUX" != herdr ]; then
    [ -n "$registered" ] && printf '%s\n' "$registered"
    return 0
  fi
  # A failed herdr read is unknown, not "no label": return 2 after printing.
  out=$("$MUX_HERDR" pane get "$PANE" 2>/dev/null) && [ -n "$out" ] || rc=2
  hint=$(printf '%s\n' "$out" \
    | jq -r '(.result.pane // .result).agent_session.value // empty' 2>/dev/null) || rc=2
  # Treat labels/reverse files as ids, never as paths supplied by the backend.
  case "$hint" in *[!A-Za-z0-9._-]*|.|..) hint="" ;; esac
  case "$registered" in *[!A-Za-z0-9._-]*|.|..) registered="" ;; esac
  if [ -n "$registered" ] && [ "$registered" != "$ours" ] &&
     { [ "$hint" != "$ours" ] || _mux_ctx_fresher "$registered" "$ours"; }; then
    printf '%s\n' "$registered"
  elif [ -n "$hint" ] && [ "$hint" != "$ours" ] &&
       _mux_ctx_fresher "$hint" "$ours"; then
    printf '%s\n' "$hint"
  elif [ -n "$ours" ] && { [ "$hint" = "$ours" ] ||
       { [ "$registered" = "$ours" ] && [ -f "$STATE/$ours.ctx" ]; }; }; then
    printf '%s\n' "$ours"
  fi
  return "$rc"
}

# mux_pane_owned_by <sid>: 0 when the pane is proved <sid>'s now. 2 when the
# owner read failed: unknown, so the caller neither clears nor sets a flag and
# does not drive. 1 otherwise.
mux_pane_owned_by(){ # $1 sid
  local o
  o=$(mux_pane_owner) || return 2
  [ -n "$1" ] && [ "$o" = "$1" ]
}

# One flag per unreachable episode. Screen refusals log once per failed guard
# (not per redraw poll), so a later watcher run leaves fresh diagnostic evidence.
# Keep the binding: a temporary refusal must not destroy retries.
mux_mark_unreachable(){ # $1 sid, $2 reason
  local sid=$1 reason=$2 created=0
  case "$sid" in ""|*[!A-Za-z0-9._-]*|.|..) return 1 ;; esac
  if (set -C; printf '%s\n' "$reason" > "$STATE/$sid.unreachable") 2>/dev/null; then
    created=1
  fi
  if [ "$created" = 1 ] || [[ "$reason" == 'screen presence unproved:'* ]]; then
    mkdir -p "$AUTODEV_HOME/logs" 2>/dev/null
    printf '%s [%s] UNREACHABLE %s\n' "$(date +'%Y.%m.%d %H.%M.%S')" "$sid" "$reason" \
      >> "$AUTODEV_HOME/logs/auto-handoff.log"
  fi
  return 1
}

# mux_clear_unreachable <sid> <reason>: remove <sid>.unreachable and log one
# CLEAR line with the reason. Every clear goes through here (I-903): a flag that
# vanished without a line left no trace of why. Logs only when this call removed
# the flag, so two racing clears write one line. 0 = removed.
mux_clear_unreachable(){ # $1 sid, $2 reason
  local sid=$1 reason=$2
  case "$sid" in ""|*[!A-Za-z0-9._-]*|.|..) return 1 ;; esac
  rm "$STATE/$sid.unreachable" 2>/dev/null || return 1
  mkdir -p "$AUTODEV_HOME/logs" 2>/dev/null
  printf '%s [%s] CLEAR unreachable: %s\n' "$(date +'%Y.%m.%d %H.%M.%S')" "$sid" "$reason" \
    >> "$AUTODEV_HOME/logs/auto-handoff.log"
  return 0
}

# --- the unreachable episode, read by auto-handoff-sweep.sh's stuck-seat alert --
# <sid>.covered holds "<since> <last> <kind>": the first and the latest refusal
# of this episode, both epoch seconds. kind is menu | login | other for a screen
# that covers the composer (the watcher records those at its send), or owner |
# nopane for a Persona seat whose pane is not its own or is gone (the sweep
# records those at its reachability check). A refusal that finds no episode, or
# one after a compaction later than <since>, or after a gap of more than
# AUTODEV_COVER_GAP since <last>, starts a new one: nobody watched the pane in
# between. Only a refusal recorded here starts an episode; an <sid>.unreachable
# flag alone never does. A landed send deletes the file (the watcher's
# cover_clear), and so does the sweep when it finds the seat reachable again.
AUTODEV_COVER_GAP=900
autodev_cover_record(){ # $1 sid, $2 kind
  local sid=$1 kind=$2 f="$STATE/$1.covered" now since="" last="" comp=0 tmp
  case "$sid" in ""|*[!A-Za-z0-9._-]*|.|..) return 1 ;; esac
  now=$(date +%s)
  [ -f "$f" ] && read -r since last _ < "$f" 2>/dev/null
  case "$since" in ''|*[!0-9]*) since="" ;; esac
  case "$last" in ''|*[!0-9]*) since="" ;; esac
  [ -f "$STATE/$sid.compacted" ] && comp=$(head -n1 "$STATE/$sid.compacted" 2>/dev/null)
  case "$comp" in ''|*[!0-9]*) comp=0 ;; esac
  if [ -z "$since" ] || [ $(( now - last )) -gt "$AUTODEV_COVER_GAP" ] || [ "$comp" -ge "$since" ]; then
    since=$now
  fi
  tmp="$f.tmp.$$.${BASHPID:-0}"
  { printf '%s %s %s\n' "$since" "$now" "$kind" > "$tmp" && mv -f "$tmp" "$f"; } 2>/dev/null ||
    { rm -f "$tmp" 2>/dev/null; return 1; }
}

# A pane id may have been renumbered. Resolve only a unique exact session label,
# then validate current ownership before publishing it. No pid/tty heuristic:
# a daemon-hosted background conversation may have no attached pane at all.
mux_resolve_herdr(){
  local found old=$PANE
  found=$("$MUX_HERDR" pane list 2>/dev/null | jq -er --arg sid "$MUX_SESSION" '
    [.result.panes[]? | select(.agent_session.value == $sid) | .pane_id]
    | select(length == 1) | .[0] | select(type == "string" and length > 0)' 2>/dev/null) || return 1
  PANE=$found
  if ! mux_pane_live || ! mux_pane_owned_by "$MUX_SESSION"; then
    PANE=$old
    return 1
  fi
  printf '%s\n' "$PANE" > "$STATE/$MUX_SESSION.herdr-pane.tmp.$$" &&
    mv "$STATE/$MUX_SESSION.herdr-pane.tmp.$$" "$STATE/$MUX_SESSION.herdr-pane"
}

# _mux_pane_gone_proved: 0 when herdr answers a pane list and $PANE is not in
# it. 1 when the list call failed, its reply is no pane list, or the pane is
# listed (then the failed `pane get` was a failed read, not a gone pane).
_mux_pane_gone_proved(){
  local listing
  listing=$("$MUX_HERDR" pane list 2>/dev/null) || return 1
  printf '%s\n' "$listing" | jq -e '.result.panes | type == "array"' >/dev/null 2>&1 || return 1
  ! printf '%s\n' "$listing" | jq -e --arg p "$PANE" 'any(.result.panes[]; .pane_id == $p)' >/dev/null 2>&1
}

# Positive reachability gate for herdr; tmux retains its prior unknown-owner
# behavior. Re-run at the send boundary as well as before taking cycle locks.
# On a refusal, MUX_UNREACHABLE_KIND says why: nopane (none registered, or gone)
# or owner (live, but not proved ours), or unknown (a herdr call or read failed).
# Unknown is not gone (I-903): it neither sets nor clears <sid>.unreachable.
# During a herdr API outage every `pane get` failed, and each was flagged
# "not live" here; a failed read now leaves the flag as it stands.
# shellcheck disable=SC2034  # MUX_UNREACHABLE_KIND is read by auto-handoff-sweep.sh
mux_session_reachable(){ # $1 sid
  local sid=$1 owner orc=0
  MUX_OWNER=""; MUX_UNREACHABLE_KIND=nopane
  mux_init "$sid" || {
    mux_mark_unreachable "$sid" 'no pane registered'
    return 1
  }
  if ! mux_pane_live; then
    if [ "$MUX" != herdr ]; then
      mux_mark_unreachable "$sid" "registered pane $PANE is not live; no unique session match"
      return 1
    fi
    if ! mux_resolve_herdr; then
      if _mux_pane_gone_proved; then
        mux_mark_unreachable "$sid" "registered pane $PANE is not live; no unique session match"
      else
        MUX_UNREACHABLE_KIND=unknown
      fi
      return 1
    fi
  fi
  owner=$(mux_pane_owner) || orc=$?
  if [ "$MUX" = herdr ] && [ "$orc" = 2 ]; then
    MUX_UNREACHABLE_KIND=unknown
    return 1
  fi
  MUX_OWNER=$owner; MUX_UNREACHABLE_KIND=owner
  if { [ -n "$owner" ] && [ "$owner" != "$sid" ]; } ||
     { [ "$MUX" = herdr ] && [ "$owner" != "$sid" ]; }; then
    mux_mark_unreachable "$sid" "pane $PANE ownership refused (owner: ${owner:-unproved})"
    return 1
  fi
  # Labels/mtimes cannot clear a screen refusal. Only a later send-boundary
  # screen check can confirm recovery; registration must not read the screen.
  if [ "$MUX" != herdr ] || [ "$(cat "$STATE/$sid.runtime" 2>/dev/null)" != claude ] ||
     ! grep -q '^screen presence unproved:' "$STATE/$sid.unreachable" 2>/dev/null; then
    mux_clear_unreachable "$sid" "pane $PANE is live and ours" || true
  fi
  MUX_UNREACHABLE_KIND=""
  return 0
}

# Check the SAME pane immediately before a herdr keystroke. Resolving a new
# pane mid-cycle could send the tail of an old cycle into another attachment.
# One read of the screen-presence test: 0 when the newest rendered session at
# the live bottom of the pane is ours. A tag left above another session's short
# screen cannot prove presence. Leaves the text it read in MUX_PRESENCE_SCREEN.
# _mux_refuse_unowned retries it at the send boundary; the sweep's stuck-seat
# alert asks it once, so both judge a covered screen by the same test.
mux_screen_present_once(){
  local tag
  tag=$(mux_session_tag "$MUX_SESSION")
  MUX_PRESENCE_SCREEN=""
  mux_read_screen 200 MUX_PRESENCE_SCREEN &&
    { [ "$MUX_SCREEN_SOURCE" != visible ] || [ "$MUX_SCREEN_AT_BOTTOM" = 1 ]; } &&
    [ "$(printf '%s\n' "$MUX_PRESENCE_SCREEN" | awk 'NF' | tail -n 12 | tr -d '\n' |
         grep -oE '⟨cc:[A-Za-z0-9._-]{1,8}⟩' | tail -n 1)" = "$tag" ]
}

# _mux_send_owned: 0 when the pane is live and proved ours. A pane gone or held
# by another session refuses and flags; a failed owner read is unknown and
# refuses without touching the flag (I-903).
_mux_send_owned(){
  local rc=1
  mux_pane_live && { mux_pane_owned_by "$MUX_SESSION"; rc=$?; }
  case "$rc" in
    0) return 0 ;;
    2) MUX_REFUSAL_REASON='owner-unknown'
       printf 'mux: refused: the owner of pane %s could not be read\n' "$PANE" >&2 ;;
    *) MUX_REFUSAL_REASON=ownership
       mux_mark_unreachable "$MUX_SESSION" "pane $PANE lost live ownership before send" ;;
  esac
  return 1
}

_mux_refuse_unowned(){
  local screen tag attempt snapshot present=0
  [ "$MUX" = herdr ] && [ -n "${MUX_SESSION:-}" ] || return 0
  _mux_send_owned || return 1
  if [ "$(cat "$STATE/$MUX_SESSION.runtime" 2>/dev/null)" = claude ]; then
    tag=$(mux_session_tag "$MUX_SESSION")   # named in the refusal below
    # Compaction can leave the bottom region blank during a redraw. Keep this
    # bounded and at the send boundary; recheck ownership after every wait.
    for attempt in 1 2 3 4 5; do
      if [ "$attempt" -gt 1 ]; then
        sleep "${AUTODEV_POLL:-1}"
        _mux_send_owned || return 1
      fi
      if mux_screen_present_once; then
        present=1
        break
      fi
    done
    screen=$MUX_PRESENCE_SCREEN
    if [ "$present" != 1 ]; then
      MUX_REFUSAL_REASON=presence
      # Keep screen contents out of the shared log. A private temporary file
      # also replaces a pre-existing snapshot with permissive mode safely.
      snapshot=$(umask 077; mktemp "$STATE/$MUX_SESSION.unreachable-screen.XXXXXX")
      if [ -n "$snapshot" ]; then
        if printf '%s\n' "$screen" | awk 'NF' | tail -n 15 > "$snapshot" &&
           mv -f "$snapshot" "$STATE/$MUX_SESSION.unreachable-screen"; then :
        else rm -f "$snapshot"; fi
      fi
      mux_mark_unreachable "$MUX_SESSION" "screen presence unproved: pane $PANE lacks a live bottom-most $tag before send"
      return 1
    fi
    if grep -q '^screen presence unproved:' "$STATE/$MUX_SESSION.unreachable" 2>/dev/null; then
      mux_clear_unreachable "$MUX_SESSION" "pane $PANE shows $tag at its live bottom before send" || true
    fi
    # A dialog may have opened while we waited, including on an own-prompt
    # send whose original permission to bypass that check is now stale.
    if [ "$attempt" -gt 1 ] && mux_awaiting_human; then
      MUX_REFUSAL_REASON=dialog
      return 1
    fi
  fi
  return 0
}

# mux_presence_flag_recheck <sid>: re-run the send boundary's screen test on a
# "screen presence unproved" <sid>.unreachable. 0 = the pane is live and ours,
# our session tag is at the live bottom, the composer box is empty and no
# dialog is open; the flag (and the session's needs-owner.list line) is removed
# then, unless it changed while the screen was read (newer evidence). 1 = no
# such flag, or the screen is still covered or unreadable: the flag stays.
# Shared by the sweep, the Stop hook and the PreToolUse gate (I-449): before
# this, only a later send cleared the flag, so one written under a picker that
# then closed outlived the picker by hours.
mux_presence_flag_recheck(){
  local sid=$1 f="$STATE/$1.unreachable" before banner
  banner="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/limit-banner.py"
  case "$sid" in ""|*[!A-Za-z0-9._-]*|.|..) return 1 ;; esac
  grep -q '^screen presence unproved:' "$f" 2>/dev/null || return 1
  before=$(stat -c '%Y %s' "$f" 2>/dev/null; cat "$f" 2>/dev/null)
  [ "$(cat "$STATE/$sid.runtime" 2>/dev/null)" = claude ] || return 1
  mux_init "$sid" && [ "$MUX" = herdr ] || return 1
  mux_pane_live && mux_pane_owned_by "$sid" || return 1
  mux_screen_present_once || return 1
  [ -f "$banner" ] || return 1
  printf '%s\n' "$MUX_PRESENCE_SCREEN" | python3 "$banner" --composer-clear >/dev/null 2>&1 || return 1
  mux_awaiting_human && return 1
  [ "$(stat -c '%Y %s' "$f" 2>/dev/null; cat "$f" 2>/dev/null)" = "$before" ] || return 1
  mux_clear_unreachable "$sid" "pane $PANE shows a clear, live composer" || return 1
  command -v autodev_needs_owner_clear >/dev/null 2>&1 && autodev_needs_owner_clear "$STATE" "$sid"
  return 0
}

# herdr agent state for the pane: prints idle|working|blocked|done|unknown.
# Prints nothing under tmux (no native state; callers fall back to the scrape).
mux_status(){
  case "$MUX" in
    herdr) "$MUX_HERDR" pane get "$PANE" 2>/dev/null \
             | grep -o '"agent_status":"[^"]*"' | head -1 | cut -d'"' -f4 ;;
    *) : ;;
  esac
}

# Print recent pane text (for the Phoenix usage-limit banner scrape).
mux_capture(){
  case "$MUX" in
    tmux)  tmux capture-pane -t "$PANE" -p 2>/dev/null ;;
    herdr) "$MUX_HERDR" pane read "$PANE" --source recent --lines 200 2>/dev/null ;;
    *) : ;;
  esac
}

# Print recent unwrapped text, falling back to the possibly wrapped viewport.
# Optional $2 names a caller variable, avoiding a subshell when it also needs
# MUX_SCREEN_SOURCE and MUX_SCREEN_AT_BOTTOM for the visible-screen safeguards.
# Non-zero when neither source can be read; blank output still means fail safe.
mux_read_screen(){ # $1 = recent line limit (default 80), $2 = output variable
  local text at_bottom=0
  MUX_SCREEN_SOURCE=recent-unwrapped
  MUX_SCREEN_AT_BOTTOM=0
  case "$MUX" in
    herdr)
      if ! text=$("$MUX_HERDR" pane read "$PANE" --source recent-unwrapped --lines "${1:-80}" --format text 2>/dev/null) ||
         [ -z "$(printf '%s' "$text" | tr -d '[:space:]')" ]; then
        MUX_SCREEN_SOURCE=visible
        # Bracket the viewport read so both dialog and presence checks can
        # reject visible text when it is not confirmed at the live bottom.
        mux_herdr_visible_at_bottom && at_bottom=1
        text=$("$MUX_HERDR" pane read "$PANE" --source visible --format text 2>/dev/null) || return 1
        if [ "$at_bottom" = 1 ] && mux_herdr_visible_at_bottom; then
          MUX_SCREEN_AT_BOTTOM=1
        fi
      fi ;;
    tmux) text=$(tmux capture-pane -J -p -t "$PANE" 2>/dev/null) || return 1 ;;
    *) return 1 ;;
  esac
  if [ -n "${2:-}" ]; then printf -v "$2" '%s' "$text"; else printf '%s\n' "$text"; fi
}

# 0 = the pane text on stdin ends in a dialog waiting on the human. Pure: reads
# stdin only, so the fixtures test exactly what the watchers run.
mux_text_awaiting_human(){
  local bottom
  bottom=$(MUX_AWAIT_FOOTER_RE="$MUX_AWAIT_FOOTER_RE" \
    MUX_AWAIT_CURSOR_RE="$MUX_AWAIT_CURSOR_RE" \
    MUX_AWAIT_YESNO_RE="$MUX_AWAIT_YESNO_RE" awk '
    function terminal_footer(s, count) {
      # Never discard dialog chrome, even in a footer-looking row. ENVIRON
      # preserves regex backslashes without awk -v interpreting them again.
      if (tolower(s) ~ ENVIRON["MUX_AWAIT_FOOTER_RE"] ||
          s ~ ENVIRON["MUX_AWAIT_CURSOR_RE"] ||
          s ~ ENVIRON["MUX_AWAIT_YESNO_RE"]) return 0
      if (s ~ /^[[:space:]]*✔ Update installed · Restart to apply$/ ||
          s ~ /^[[:space:]]*Context:/ ||
          s ~ /^[[:space:]]*Background tasks:/ ||
          s ~ /^[[:space:]]*(⏵⏵[[:space:]]*)?auto mode on([[:space:]]|$)/ ||
          s ~ /^[[:space:]]*[^[:alnum:]]*AUTO-HANDOFF:.*⟨cc:[A-Za-z0-9._-]+⟩/) return 1
      count=gsub(/─/, "", s)
      gsub(/[[:space:]]/, "", s)
      return count >= 3 && length(s) == 0
    }
    { if (NF) row[++n]=$0 }
    END {
      while (n > 0 && terminal_footer(row[n])) n--
      for (i=1; i<=n; i++) print row[i]
    }' | tail -n 6)
  printf '%s\n' "$bottom" | tail -n 3 | grep -Eiq "$MUX_AWAIT_FOOTER_RE" && return 0
  printf '%s\n' "$bottom" | tail -n 4 | grep -Eq "$MUX_AWAIT_CURSOR_RE" && return 0
  printf '%s\n' "$bottom" | grep -Eq "$MUX_AWAIT_YESNO_RE"
}

# 0 = the pane is waiting on the HUMAN (open question menu, permission prompt,
# any dialog), so nothing may be typed into it. Fails SAFE: an unreadable or
# blank pane counts as awaiting. Elsewhere this library fails open as a cost
# control; here failing open forges an owner decision, so it must not.
# herdr's own detector reports these dialogs as `blocked` (its claude manifest,
# rule live_blocked_form), which is trusted as a positive but never as a
# negative — `idle` is still checked against the screen.
mux_live_prompt_footer(){
  local screen tail
  screen=$(cat)
  tail=$(printf '%s\n' "$screen" | awk 'NF' | tail -n 8)
  [ -n "$tail" ] || return 1
  printf '%s\n' "$tail" | awk '
    function rule(s, count) {
      count=gsub(/─/, "", s)
      gsub(/[[:space:]]/, "", s)
      return count >= 3 && length(s) == 0
    }
    function mode_line(s) {
      return tolower(s) ~ /auto mode|shortcut|shift.*tab|for agents/
    }
    function right_notice(s, indent, body) {
      if (match(s, /^[[:space:]]+/) != 1) return 0
      indent=RLENGTH
      if (indent < 24) return 0
      body=substr(s, indent + 1)
      return body ~ /^✔ Update installed · Restart to apply$/ ||
             body ~ /^new task[?] \/clear to save [0-9]+([.][0-9]+)?k tokens$/
    }
    {
      row[++n]=$0
      if ($0 ~ /^[[:space:]]*❯([[:space:]]|$)/) prompt=n
    }
    END {
      mode=n
      if (right_notice(row[n])) mode=n-1
      if (mode < 1 || !mode_line(row[mode]) || !prompt || prompt < 2 || prompt + 1 >= mode) exit 1
      if (!rule(row[prompt-1]) || !rule(row[prompt+1])) exit 1
    }'
}

# Remove the verified live prompt footer by structure: the lower rule beneath
# the standalone prompt glyph and every live footer row after it. This keeps
# notice rows from pushing an open menu's own footer out of the matcher window.
mux_visible_dialog_text(){
  awk '
    function rule(s, count) {
      count=gsub(/─/, "", s)
      gsub(/[[:space:]]/, "", s)
      return count >= 3 && length(s) == 0
    }
    { if (NF) row[++n]=$0 }
    END {
      for (i=n-1; i>=2; i--) {
        if (row[i] ~ /^[[:space:]]*❯([[:space:]]|$)/ &&
            rule(row[i-1]) && i+1 <= n && rule(row[i+1])) {
          for (j=1; j<=i; j++) print row[j]
          exit 0
        }
      }
      exit 1
    }'
}

mux_herdr_visible_at_bottom(){
  local info
  info=$("$MUX_HERDR" pane get "$PANE" 2>/dev/null) || return 1
  printf '%s\n' "$info" | python3 -c '
import json
import sys

try:
    offset = json.load(sys.stdin)["result"]["pane"]["scroll"]["offset_from_bottom"]
except (json.JSONDecodeError, KeyError, TypeError):
    sys.exit(1)

sys.exit(0 if type(offset) is int and offset == 0 else 1)
' >/dev/null 2>&1
}

mux_awaiting_human(){
  local out dialog
  [ "$MUX" = herdr ] && [ "$(mux_status)" = blocked ] && return 0
  mux_read_screen 80 out || return 0
  [ -n "$(printf '%s' "$out" | tr -d '[:space:]')" ] || return 0
  if [ "$MUX" = herdr ] && [ "$MUX_SCREEN_SOURCE" = visible ]; then
    [ "$MUX_SCREEN_AT_BOTTOM" = 1 ] || return 0
    printf '%s\n' "$out" | mux_live_prompt_footer || return 0
    dialog=$(printf '%s\n' "$out" | mux_visible_dialog_text) || return 0
    printf '%s\n' "$dialog" | mux_text_awaiting_human
    return $?
  fi
  printf '%s\n' "$out" | mux_text_awaiting_human
}

# 0 = the pane is running a turn (typed input would queue). Not the same as
# busy: a pane parked at a menu is busy but not working. Under herdr use native
# agent_status; fall back to the text scrape when state is unknown or under tmux.
mux_working(){
  local st
  case "$MUX" in
    herdr)
      st=$(mux_status)
      case "$st" in
        working)           return 0 ;;
        blocked|idle|done) return 1 ;;
        *) mux_capture | tail -15 | grep -Eq "$MUX_BUSY_RE" ;; # unknown => scrape
      esac ;;
    tmux)  tmux capture-pane -t "$PANE" -p 2>/dev/null | tail -15 | grep -Eq "$MUX_BUSY_RE" ;;
    *) return 1 ;;
  esac
}

# 0 = pane is BUSY (typed input would queue, or would answer a dialog), 1 = safe
# to send. A pane awaiting the human is busy: every watcher's retry loop then
# waits it out exactly as it waits out a running turn. herdr `blocked` (parked at
# a question/permission menu) is busy too: an injected Enter would answer it.
mux_busy(){
  MUX_BUSY_REASON=dialog
  mux_awaiting_human && return 0
  [ "$MUX" = herdr ] && [ "$(mux_status)" = blocked ] && return 0
  MUX_BUSY_REASON=busy
  mux_working
}

# A stable human label to re-assert after compaction (the tmux session name).
# herdr has no tmux-style session name — prints empty, so callers skip /rename.
mux_session_name(){
  case "$MUX" in
    tmux)  tmux display-message -p -t "$PANE" '#{session_name}' 2>/dev/null ;;
    *) : ;;
  esac
}

# --- tab label (the one surface that repaints while Claude Code is idle) -----
# Claude Code renders its status line only on conversation updates, so nothing
# time-varying can live there. The multiplexer's own tab bar can: herdr repaints
# it independently of the agent. These two are what cache-warm-watch.sh drives.
#
# tmux is a deliberate no-op here, following mux_session_name's precedent of
# printing nothing for the backend it cannot serve: tmux window names are shared
# by every pane in the window, so a per-session badge would fight its neighbours.

# Print the tab's current label; non-zero (and nothing) if the tab is gone.
mux_tab_label(){
  [ -n "${TAB:-}" ] || return 1
  case "$MUX" in
    herdr) "$MUX_HERDR" tab get "$TAB" 2>/dev/null \
             | grep -o '"label":"[^"]*"' | head -1 | cut -d'"' -f4 ;;
    *) return 1 ;;
  esac
}

# Set the tab's label. Non-zero if the backend has no tab or the call failed.
mux_tab_rename(){ # $1 = label
  [ -n "${TAB:-}" ] || return 1
  case "$MUX" in
    herdr) "$MUX_HERDR" tab rename "$TAB" "$1" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

# --- sending: every keystroke into a pane goes through here -----------------
# Each sender below refuses, returning MUX_REFUSED (3) and typing nothing, while
# mux_awaiting_human holds, the tmux session has a staged-input lock, or the
# composer is not clear and quiet (the composer guard below, I-970). The check
# sits here, at the keystroke, rather than
# only in mux_busy, because this is the one place no caller can route around:
# a future sender that forgets mux_busy still cannot answer a question, and the
# check runs as late as possible, after any wait the caller did. Senders expose
# the guard in MUX_REFUSAL_REASON so callers can log why a retry was deferred;
# nothing escalates a refusal into a send.
MUX_REFUSED=3
_mux_refuse_staged_attempt(){
  [ "$MUX" = tmux ] || return 1
  [ "${MUX_ATTEMPT_SEND:-0}" = 1 ] && return 1
  local sid=${MUX_SESSION:-}
  [ -n "$sid" ] || sid=$(mux_pane_owner)
  [ -n "$sid" ] || return 1
  [ -f "$STATE/$sid.reload-attempt" ] || return 1
  MUX_REFUSAL_REASON=staged-input
  printf 'mux: refusing tmux input for session %s: staged-input lock is active\n' "$sid" >&2
  return 0
}
_mux_refuse_if_awaiting(){
  _mux_refuse_unowned || return 1
  mux_awaiting_human || return 0
  MUX_REFUSAL_REASON=dialog
  printf 'mux: refused: pane %s is awaiting the human (open question or prompt)\n' "$PANE" >&2
  return 1
}

# --- composer guard (I-970): never type over a person -------------------------
# A watcher once typed /handoff into a seat whose input line held the owner's
# unsent text, and the half-written message went out with it. So before any
# keystroke the composer at the live bottom of the pane must be the harness's
# empty composer (limit-banner.py --composer-clear), and it must read the same
# twice, MUX_QUIET_S apart, on every pane (focused or not, herdr or tmux): a
# change between the reads is a key the person just pressed. Before a send of
# text, a composer that holds only Claude Code's faint suggested prompt counts as
# empty (I-1494, _mux_suggestion_region). Text in the composer, a placeholder the detector does not know, a screen it cannot read,
# and a scrolled pane (unless MUX_SCROLLED_OK lets an unfocused one through,
# I-1023 below) all refuse with reason composer-busy. Callers defer that
# like a dialog and retry on their next tick; a send deferred that way for
# MUX_DEFER_NOTICE_S leaves the seat and its owner one lane notice each
# (below). MUX_SLEEP and
# MUX_CLOCK are the clock seams the tests fake; MUX_COMPOSER_WAIT keeps the last
# wait.
#
# Threat model (Methods order 486.1). The guard protects against accidental
# drafts: any free text a person types into the composer, on one line or many,
# whatever it says. It does not protect against a draft built to mimic the
# empty composer or the status rows under it. Two limits follow, and no check
# here holds them; the row shapes are not narrowed further to chase them:
#   - a fake empty box typed inside a draft (a rule line, a bare ❯, a rule
#     line) reads as the live composer, and the draft above it as transcript;
#   - typed text that fits a status-row shape (limit-banner.py CLAUDE_STATUS)
#     reads as that status row.
# Two more limits are named, not fixed (I-1023 r5):
#   - the send is not atomic: between the last `pane get` and the keys there is
#     a short window in which a person can focus the pane and type, or a menu
#     can open. herdr has no conditional send; the upstream request covers it.
#   - at the live bottom a focused pane takes the line, as on main. This change
#     does not alter the focused-at-bottom rule.
# A draft of whitespace alone (blank lines, spaces, a tab, U+3000) is a draft
# too, and a blank line typed between the two reads is a change (I-1023 r5);
# on tmux, whose read may keep row padding, trailing spaces alone cannot be
# judged.
MUX_QUIET_S=30
# After our own staged text, let the harness draw it before the first read, so
# a slow redraw is not taken for the person's key.
MUX_STAGE_SETTLE_S=1
: "${MUX_SLEEP:=sleep}"
MUX_STAGED_PANE=""   # set by mux_stage_text; read once by the next mux_send_key
# An Enter more than this after its stage is not "at once": it gets the full
# two-read guard, with the staged text expected in the composer.
MUX_PAIR_GAP_S=10
MUX_BANNER_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/limit-banner.py"

# claude | codex from the session's runtime; any when the caller has no session
# (pm-nudge-sweep sets MUX/PANE only).
_mux_harness(){
  local rt=""
  [ -n "${MUX_SESSION:-}" ] && rt=$(cat "$STATE/$MUX_SESSION.runtime" 2>/dev/null)
  case "$rt" in claude|codex) printf '%s' "$rt" ;; *) printf any ;; esac
}

# 0 = the pane shows its live bottom (herdr offset 0, tmux not in copy mode).
_mux_pane_at_bottom(){
  case "$MUX" in
    herdr) mux_herdr_visible_at_bottom ;;
    tmux)  [ "$(tmux display-message -p -t "$PANE" '#{pane_in_mode}' 2>/dev/null)" = 0 ] ;;
    *) return 1 ;;
  esac
}

# --- a scrolled pane (I-1023) --------------------------------------------------
# A pane left scrolled up is not by itself a person: on 12-13 an idle,
# unfocused manager seat sat 6 rows up and refused its reload on every sweep
# until the PI noticed. A sender that sets MUX_SCROLLED_OK=1 (the auto-handoff
# watcher, for the reload, /handoff and /compact it owes) may pass a scrolled
# herdr pane when the pane is unfocused and the screen was read from the
# scrollback (`pane read --source recent-unwrapped`, which carries the live
# bottom whatever the viewport shows), never from the viewport fallback. The
# two reads still apply, and they must agree on the scroll offset and the
# focus too: a pane scrolled or focused during the wait had a person at it.
# The offset and focus are read once more after the second read, right before
# the keys go (_mux_view_held), under the caller's same lock. A focused
# scrolled pane, a pane whose focus cannot be read, and tmux copy mode (keys
# there go to copy mode, not the composer) refuse as before. Every other sender
# keeps the plain refusal: this file drops an inherited MUX_SCROLLED_OK (top).
#
# Still-offset rule (I-1023 r4, Methods order 486.1). Before the two reads may
# pass a scrolled pane, the pane must also have sat unfocused at the same
# offset for MUX_SCROLL_STILL_S, seen on two reads that far apart (two watcher
# passes, 3 min apart each). The first sighting is kept per pane and per herdr
# terminal (`terminal_id` in `pane get`: another server's pane with the same id
# is another terminal) in $STATE/scroll-still/<pane>.<terminal>, as
# "<offset> <boot id> <uptime s> <session key>". The session key joins our
# session and the agent session herdr reports in the pane, so sessions A, then
# B, then A again in one pane restart the clock. The elapsed time is monotonic
# (I-1023 r5): the kernel's uptime under one boot id, so a wall-clock jump does
# not count and a reboot restarts the clock. A changed offset, a focused pane,
# the live bottom, a `blocked` pane, a pane get that fails, a new terminal or
# session, a record that cannot be read, and any refusal on the way to the keys
# other than this hold itself (a dialog, a presence refusal, an unreadable
# screen, a draft, the watcher's busy gate) start the clock again, for this
# pane's record only: never the record of another server's pane of the same id
# (I-1023 r7). A record that cannot be removed, or with no terminal known
# cannot be read (I-1037), leaves a mark in
# $STATE/scroll-still-reset/<pane>.<our session>, and this seat's pane is held
# until a later reset succeeds. Until the rule holds the pane is
# held: it refuses as composer-busy (scrolled-held), as a scrolled pane did
# before I-1023.
MUX_SCROLL_STILL_S=600   # tests set it after sourcing; the environment cannot
# MUX_MONO_CLOCK, when set, is a command that prints "<boot id> <seconds>": the
# tests' seam for the monotonic clock, as MUX_CLOCK is for the wall clock.

# "<boot id> <whole seconds since boot>"; non-zero when either is unreadable.
_mux_mono(){
  local boot="" up="" rest
  if [ -n "${MUX_MONO_CLOCK:-}" ]; then
    read -r boot up rest < <("$MUX_MONO_CLOCK" 2>/dev/null)
  else
    read -r boot < /proc/sys/kernel/random/boot_id 2>/dev/null
    read -r up rest < /proc/uptime 2>/dev/null
    up=${up%%.*}
  fi
  [[ "$boot" =~ ^[A-Za-z0-9-]{1,64}$ ]] && [[ "$up" =~ ^[0-9]{1,12}$ ]] || return 1
  printf '%s %s\n' "$boot" "$up"
}

# The pane's part of a record name: one safe word, no glob character.
_mux_still_pane(){
  [ -n "${STATE:-}" ] && [ -n "${PANE:-}" ] && [ -n "${MUX_SESSION:-}" ] || return 1
  printf '%s' "$PANE" | tr -c 'A-Za-z0-9._-' '_'
}
# The record of this pane on MUX_VIEW_TERM, the terminal of the last pane get.
_mux_still_file(){
  local p
  p=$(_mux_still_pane) && [ -n "${MUX_VIEW_TERM:-}" ] || return 1
  printf '%s/scroll-still/%s.%s' "$STATE" "$p" \
    "$(printf '%s' "$MUX_VIEW_TERM" | tr -c 'A-Za-z0-9._-' '_')"
}
# Our session and the pane's agent session (MUX_VIEW_ASESS), as one safe word.
_mux_still_key(){
  printf '%s/%s' "${MUX_SESSION:-}" "${MUX_VIEW_ASESS:-}" | tr -c 'A-Za-z0-9._-' '_'
}

# Something other than "unfocused at one offset" was seen: the clock restarts
# for this pane only (I-1023 r7). Another herdr server can hold a pane of the
# same id, and its record is its own. With the terminal known (MUX_VIEW_TERM,
# set by the pane get) the reset clears that one record, <pane>.<terminal>.
# With none known yet (a refusal before any pane get) it clears this pane's
# records that carry our session in their key: another seat on another server
# has another session. A record that cannot be read, or whose read gives no
# key, may be ours: it is kept, never removed unproven, and counts as left
# (I-1037, I-1047 r3), since it may be read again later with its old start.
# Non-zero when a record may be left (a folder that cannot be written or
# listed, a folder at the record's name, a record that cannot be read or has no
# key): a mark, kept per pane and per our session, then holds this seat's pane
# until a later reset succeeds.
_mux_still_sess(){ printf '%s' "${MUX_SESSION:-}" | tr -c 'A-Za-z0-9._-' '_'; }
_mux_still_reset(){
  local p f d s left=0 mark skey
  p=$(_mux_still_pane) || return 0
  s=$(_mux_still_sess)
  d="$STATE/scroll-still"
  mark="$STATE/scroll-still-reset/$p.$s"
  if [ -e "$d" ] && { [ ! -r "$d" ] || [ ! -x "$d" ]; }; then
    left=1   # its records cannot be listed, so none can be shown gone
  elif [ -n "${MUX_VIEW_TERM:-}" ] && [ "$MUX_VIEW_TERM" != unknown ]; then
    f=$(_mux_still_file) || return 1
    rm -f "$f" 2>/dev/null
    if [ -e "$f" ] || [ -L "$f" ]; then left=1; fi
  else
    for f in "$d/$p".*; do   # a glob that matches nothing stays literal: skipped
      [ -e "$f" ] || [ -L "$f" ] || continue
      skey=""
      # Not a readable regular file (unreadable, a link that leads nowhere or
      # to a folder, a folder): it may be ours, so it is kept and the reset
      # fails (I-1037). An open that fails after the checks counts the same.
      if [ ! -f "$f" ] || [ ! -r "$f" ]; then
        left=1; continue
      fi
      # Not `! { ...; } < "$f"`: bash skips the `!` when the redirect of a
      # compound command fails, so that form never refuses. 2>/dev/null goes
      # first: redirects run left to right, and the open's error is quiet.
      { read -r _ _ _ skey || :; } 2>/dev/null < "$f" || { left=1; continue; }
      # A read that gives no key (a folder there since the checks, an empty or
      # cut-short record, a read error) proves nothing: kept, and the reset
      # fails (I-1047 r3). Only a key of another session is skipped.
      [ -n "$skey" ] || { left=1; continue; }
      case "$skey" in "${s}_"*) ;; *) continue ;; esac
      rm -f "$f" 2>/dev/null
      if [ -e "$f" ] || [ -L "$f" ]; then left=1; fi
    done
  fi
  if [ "$left" = 0 ]; then
    [ ! -e "$mark" ] || rm -f "$mark" 2>/dev/null
    [ ! -e "$mark" ] && return 0
    printf 'mux: cannot clear the failed-reset mark %s; pane %s stays held\n' "$mark" "$PANE" >&2
    return 1
  fi
  if ! { mkdir -p "${mark%/*}" 2>/dev/null && : > "$mark" 2>/dev/null; }; then
    printf 'mux: cannot mark the failed reset in %s either\n' "$mark" >&2
  fi
  printf 'mux: cannot reset the scroll record of pane %s in %s; the scrolled pane stays held until a reset succeeds\n' \
    "$PANE" "$d" >&2
  return 1
}

# 0 = the pane has sat unfocused at offset $1 for MUX_SCROLL_STILL_S. Otherwise
# record this sighting (a first one, a changed offset, or an unreadable record
# restarts the clock) and refuse.
_mux_scroll_still(){ # $1 = the offset just read, the pane unfocused
  local f now boot key seen="" sboot="" since="" skey="" extra=""
  f=$(_mux_still_file) || return 1
  if [ -e "$STATE/scroll-still-reset/$(_mux_still_pane).$(_mux_still_sess)" ] && ! _mux_still_reset; then
    return 1
  fi
  if ! read -r boot now < <(_mux_mono) || [ -z "${now:-}" ]; then
    printf 'mux: cannot read the monotonic clock; pane %s stays held\n' "$PANE" >&2
    return 1
  fi
  key=$(_mux_still_key)
  [ -f "$f" ] && read -r seen sboot since skey extra < "$f" 2>/dev/null
  if [ "$seen" = "$1" ] && [ "$sboot" = "$boot" ] && [ "$skey" = "$key" ] && [ -z "$extra" ] &&
     [[ "$since" =~ ^[0-9]{1,12}$ ]] && [ "$since" -le "$now" ]; then
    [ $(( now - since )) -ge "$MUX_SCROLL_STILL_S" ] && return 0
    printf 'mux: pane %s held: %s rows up, unfocused, still for %ss of %ss\n' \
      "$PANE" "$1" $(( now - since )) "$MUX_SCROLL_STILL_S" >&2
    return 1
  fi
  # Whatever sits at the record's name goes first: mv would move the record
  # INTO a directory or a link to one there, and the clock would never run.
  rm -f "$f" 2>/dev/null
  if [ ! -e "$f" ] && [ ! -L "$f" ] && mkdir -p "${f%/*}" 2>/dev/null &&
     printf '%s %s %s %s\n' "$1" "$boot" "$now" "$key" > "$f.tmp.$$" 2>/dev/null &&
     mv -f "$f.tmp.$$" "$f" 2>/dev/null; then
    printf 'mux: pane %s held: %s rows up, unfocused, first seen at this offset\n' \
      "$PANE" "$1" >&2
  else
    rm -f "$f.tmp.$$" 2>/dev/null
    printf 'mux: cannot record the scroll offset in %s; the scrolled pane stays held\n' "$f" >&2
  fi
  return 1
}

# Print "<offset_from_bottom> <focused> <agent_status> <terminal_id> <agent
# session>" from one herdr `pane get`, where <focused> is true, false or
# unknown (missing or not a boolean), <agent_status> is herdr's word, or
# unknown, and the last two are herdr's ids, or unknown when missing or not one
# safe word; non-zero when the offset is missing or ill-typed.
_mux_herdr_view(){
  local info
  info=$("$MUX_HERDR" pane get "$PANE" 2>/dev/null) || return 1
  printf '%s\n' "$info" | python3 -c '
import json
import re
import sys

try:
    pane = json.load(sys.stdin)["result"]["pane"]
    offset = pane["scroll"]["offset_from_bottom"]
except (json.JSONDecodeError, KeyError, TypeError):
    sys.exit(1)
if type(offset) is not int or offset < 0:
    sys.exit(1)
focused = pane.get("focused")
status = pane.get("agent_status")
if type(status) is not str or not status.isalpha():
    status = "unknown"
def word(v):
    ok = type(v) is str and re.fullmatch(r"[A-Za-z0-9._-]{1,128}", v)
    return v if ok else "unknown"
session = pane.get("agent_session")
session = session.get("value") if type(session) is dict else None
print(offset, str(focused).lower() if type(focused) is bool else "unknown", status,
      word(pane.get("terminal_id")), word(session))
' 2>/dev/null
}

# 0 = the pane may be read as at its live bottom. Sets MUX_COMPOSER_VIEW, which
# the second read must match: "0" at the bottom (focus is not part of it there,
# as before), "<offset> unfocused <terminal> <agent session>" for a scrolled
# pane let through. A `blocked` pane refuses at any offset (why=blocked), from
# this same reply: at the live bottom this is the last `pane get` before the
# keys go (I-1023 r3). A scrolled pane whose terminal or agent session herdr
# does not name has no record to key: it refuses as scrolled.
_mux_composer_view(){
  local view offset focused status
  MUX_COMPOSER_VIEW=""
  if [ "$MUX" != herdr ] || [ "${MUX_SCROLLED_OK:-0}" != 1 ]; then
    _mux_pane_at_bottom || return 1
    MUX_COMPOSER_VIEW=0
    return 0
  fi
  view=$(_mux_herdr_view) || { _mux_still_reset; return 1; }
  read -r offset focused status MUX_VIEW_TERM MUX_VIEW_ASESS <<< "$view"
  if [ "$status" = blocked ]; then _mux_still_reset; MUX_COMPOSER_WHY=blocked; return 1; fi
  if [ "$offset" = 0 ]; then _mux_still_reset; MUX_COMPOSER_VIEW=0; return 0; fi
  if [ "$focused" != false ]; then
    _mux_still_reset
    [ "$focused" = true ] && MUX_COMPOSER_WHY=scrolled-focused
    return 1
  fi
  if [ "$MUX_SCREEN_SOURCE" = visible ] || [ "$MUX_VIEW_TERM" = unknown ] ||
     [ "$MUX_VIEW_ASESS" = unknown ]; then
    _mux_still_reset
    return 1
  fi
  if ! _mux_scroll_still "$offset"; then MUX_COMPOSER_WHY=scrolled-held; return 1; fi
  MUX_COMPOSER_VIEW="$offset unfocused $MUX_VIEW_TERM $MUX_VIEW_ASESS"
  printf 'mux: pane %s is scrolled %s rows up and unfocused: reading its live bottom from the scrollback\n' \
    "$PANE" "$offset" >&2
}

# 0 = the view $1 (a MUX_COMPOSER_VIEW) still holds now. A pane at its live
# bottom ("0") passes as before; a scrolled one is read once more, after the
# second screen read and right before the send, and must be at the same offset,
# still unfocused, and not `blocked` (a menu or dialog opened since the reads;
# the same reply, no further call). Any change (focus, scroll, a dialog, an
# unreadable pane) refuses as a person at the pane.
_mux_view_held(){ # $1 = the view both reads agreed on
  local view offset focused status term asess
  [ "$1" = 0 ] && return 0
  view=$(_mux_herdr_view) || { _mux_still_reset; return 1; }
  read -r offset focused status term asess <<< "$view"
  [ "$focused" = false ] && [ "$offset unfocused $term $asess" = "$1" ] &&
    [ "$status" != blocked ] && return 0
  _mux_still_reset   # the still-offset clock restarts too (I-1023 r4)
  return 1
}

# Print the composer region of the plain read $1 when the composer in it holds
# nothing but Claude Code's faint suggested prompt; else non-zero (I-1494). Plain
# text cannot tell a suggestion from a draft, so the pane is read once more, from
# the same source, with its codes; limit-banner.py's only_suggestion judges the
# pair. No bash variable can hold a NUL, so the NUL between the two is certain.
_mux_suggestion_region(){ # $1 = the plain read, $2 = its MUX_SCREEN_SOURCE
  local coded lines=(--lines 200)
  [ "$MUX" = herdr ] && [ "$(_mux_harness)" = claude ] || return 1
  [ "$2" = visible ] && lines=()
  coded=$("$MUX_HERDR" pane read "$PANE" --source "$2" "${lines[@]}" --format ansi 2>/dev/null) || return 1
  printf '%s\n\0%s\n' "$1" "$coded" |
    python3 "$MUX_BANNER_PY" --composer-clear --suggestion --region --harness claude --exact-spaces 2>/dev/null
}

# One read of the composer: 0 when it is empty (or holds exactly $1; or, with
# "suggestion" as $2, holds only a faint suggested prompt), with the
# composer region left in MUX_COMPOSER_REGION and the view in MUX_COMPOSER_VIEW;
# MUX_COMPOSER_WHY says why not. On a `text` refusal MUX_COMPOSER_CLASS holds
# limit-banner.py's "class=<kind> len=<n>": what it read as text, for the log,
# never the text itself (I-1046), and MUX_COMPOSER_SAW the same in words, for
# a person reading the log or a notice. Both empty after any other outcome.
_mux_composer_read(){ # [$1 = expected text], [$2 = suggestion]
  local screen source out line exact=()
  local re='^composer-clear: refused (class=[a-z-]+ len=[0-9]+)(: ([a-z0-9 ,:;()-]+))?$'
  # herdr's read carries no row padding: a space past the one after ❯ was typed.
  [ "$MUX" = herdr ] && exact=(--exact-spaces)
  MUX_COMPOSER_REGION=""
  MUX_COMPOSER_CLASS="" MUX_COMPOSER_SAW=""
  MUX_COMPOSER_WHY=unreadable
  mux_read_screen 200 screen || return 1
  source=$MUX_SCREEN_SOURCE
  [ -n "$(printf '%s' "$screen" | tr -d '[:space:]')" ] || return 1
  MUX_COMPOSER_WHY=scrolled
  _mux_composer_view || return 1
  MUX_COMPOSER_WHY=text
  # The region goes to stdout only when clear, the class line to stderr only
  # on a refusal, so one capture holds either. Of a refusal's output only a
  # line of exactly that shape is kept: a traceback never reaches the log.
  if out=$(printf '%s\n' "$screen" |
      python3 "$MUX_BANNER_PY" --composer-clear --region --harness "$(_mux_harness)" \
        ${1:+--expect "$1"} "${exact[@]}" 2>&1); then
    MUX_COMPOSER_REGION=$out
    MUX_COMPOSER_WHY=""
    return 0
  fi
  while IFS= read -r line; do
    [[ $line =~ $re ]] || continue
    MUX_COMPOSER_CLASS=${BASH_REMATCH[1]} MUX_COMPOSER_SAW=${BASH_REMATCH[3]}
    break
  done <<< "$out"
  if [ "${2:-}" = suggestion ] && [[ $MUX_COMPOSER_CLASS == "class=box-text "* ]] &&
     out=$(_mux_suggestion_region "$screen" "$source"); then
    MUX_COMPOSER_REGION=$out
    MUX_COMPOSER_CLASS="" MUX_COMPOSER_SAW="" MUX_COMPOSER_WHY=""
    return 0
  fi
  return 1
}

# The whole composer guard. Run last, just before the keystroke: two reads with
# the quiet wait between, and the dialog/ownership guard again after the wait,
# since what it proved before the wait is stale by then. A composer-busy
# refusal counts toward the long-wait notice; $1 names the send for it. Only a
# send of text passes "suggestion": a key such as Enter or Tab may accept the
# suggested prompt, so before a bare key it still refuses (I-1494).
_mux_refuse_composer_busy(){ # $1 = what is sent, [$2 = our staged text, expected in the composer], [$3 = suggestion]
  local first first_view
  MUX_COMPOSER_WAIT=""
  if _mux_composer_read "${2:-}" "${3:-}"; then
    first=$MUX_COMPOSER_REGION
    first_view=$MUX_COMPOSER_VIEW
    MUX_COMPOSER_WAIT=$MUX_QUIET_S
    "$MUX_SLEEP" "$MUX_COMPOSER_WAIT"
    _mux_refuse_if_awaiting || return 1
    # The caller's idle check is 30 s old now. A message the person typed and
    # submitted inside the wait can leave the composer empty in both reads
    # while its turn runs; that Enter was a key in the wait.
    if mux_working; then
      MUX_COMPOSER_WHY=turn-started
    elif _mux_composer_read "${2:-}" "${3:-}"; then
      [ "$MUX_COMPOSER_REGION" = "$first" ] && [ "$MUX_COMPOSER_VIEW" = "$first_view" ] &&
        _mux_view_held "$first_view" && return 0
      MUX_COMPOSER_WHY=changed
    fi
  fi
  _mux_composer_refused "${1:-}"
}

# The check between the two sends of one line (the tmux literal then Enter, or
# mux_stage_text then the Enter that follows it at once). The quiet window
# before the first send covers the pair, so this is one read, no second wait:
# after a short settle for the harness to draw our text, the composer must hold
# exactly our text. Any key the person pressed since our send shows in it. One
# send of a line so costs one quiet window, not two: a caller with a time budget
# (the PM nudge's service unit) counts MUX_QUIET_S + MUX_STAGE_SETTLE_S per send.
_mux_refuse_composer_changed(){ # $1 = our staged text, $2 = what is sent
  MUX_COMPOSER_WAIT=""
  "$MUX_SLEEP" "$MUX_STAGE_SETTLE_S"
  _mux_composer_read "$1" && return 0
  _mux_composer_refused "${2:-$1}"
}

_mux_composer_refused(){ # $1 = what is sent
  MUX_REFUSAL_REASON=composer-busy
  printf 'mux: refused: pane %s composer is not clear and quiet (%s)%s%s\n' "$PANE" "$MUX_COMPOSER_WHY" \
    "${MUX_COMPOSER_CLASS:+ $MUX_COMPOSER_CLASS}" "${MUX_COMPOSER_SAW:+: $MUX_COMPOSER_SAW}" >&2
  _mux_defer_note "${1:-}"
  return 1
}

# --- long wait: one lane notice per deferred send (I-970) ---------------------
# A send the composer guard keeps refusing is a tool waiting on a person who is
# typing. After MUX_DEFER_NOTICE_S of refusals the seat gets ONE line in its
# lane inbox through session-send (never a raw pane send), naming the tool, what
# it waits to type and the refusal reason. Nothing pages. The count is per pane
# and per sending tool (MUX_SENDER, default the script name), kept in
# $STATE/composer-defer/<pane>[.<session>].<sender> as two lines:
#   <first refusal epoch> <last refusal epoch> <notified 0|1>
#   <what the tool waits to type>
# The owner's copy of the notice (I-1023, below) keeps its own flag beside it,
# <file>.owner, holding the episode's first refusal epoch. It is written only
# once session-send answers DELIVERED or QUEUED, so a failed owner notice is
# tried again on the next refusal of the same episode, and only then.
# A send that goes through removes the file, so the next deferral starts at 0.
# A refusal more than MUX_DEFER_GAP_S after the previous one starts at 0 too:
# the tool stopped trying in between (the timers tick every 3 min), so it was
# not refused on each tick. Only composer-busy counts: a dialog has its own
# covered-pane alert, and an ownership refusal must never message the session
# that now owns the pane.
MUX_DEFER_NOTICE_S=600
MUX_DEFER_GAP_S=420

_mux_now(){ if [ -n "${MUX_CLOCK:-}" ]; then "$MUX_CLOCK"; else date +%s; fi; }
# alert-lib.sh, the sibling file that holds the lane's text rule, once.
_mux_alert_lib(){
  local lib
  command -v alert_lane_clean >/dev/null 2>&1 && return 0
  lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/alert-lib.sh"
  # shellcheck disable=SC1090,SC1091  # a sibling file, found at run time
  [ -f "$lib" ] && . "$lib"
}
# Text (stdin) as the lane takes it, at most $1 characters: alert-lib.sh's
# alert_lane_clean, the one copy of the rule; printable ASCII alone when that
# file cannot be found, which the rule takes too.
_mux_lane_clean(){ # $1 = max characters
  _mux_alert_lib
  if command -v alert_lane_clean >/dev/null 2>&1; then
    alert_lane_clean "$1"
  else
    LC_ALL=C tr -cd ' -~' | cut -c1-"$1"
  fi
}
_mux_sender(){ local s=${MUX_SENDER:-${0##*/}}; printf '%s' "${s%.sh}"; }
# The session is in the name when the caller knows it: herdr recycles pane ids,
# and a new session in the pane must not inherit the old one's count.
_mux_defer_file(){
  [ -n "${STATE:-}" ] && [ -n "${PANE:-}" ] || return 1
  printf '%s/composer-defer/%s.%s' "$STATE" \
    "$(printf '%s%s' "$PANE" "${MUX_SESSION:+.$MUX_SESSION}" | tr -c 'A-Za-z0-9._-' '_')" \
    "$(_mux_sender | tr -c 'A-Za-z0-9._-' '_')"
}

# A send went through: the next deferral of this tool on this pane starts at 0.
_mux_defer_clear(){
  local f
  f=$(_mux_defer_file) || return 0
  rm -f "$f" "$f.owner" 2>/dev/null
  return 0
}

# Count one composer-busy refusal of $1; send the notice once it is due.
_mux_defer_note(){ # $1 = what the tool waits to type
  local f now first="" last="" notified="" what
  f=$(_mux_defer_file) || return 0
  now=$(_mux_now) || return 0
  case "$now" in ''|*[!0-9]*) return 0 ;; esac
  # It goes into both notices, so it takes the lane's text rule (I-1023 r7).
  what=$(printf '%s' "${1:-?}" | _mux_lane_clean 200)
  what=${what:-?}
  [ -f "$f" ] && read -r first last notified < "$f" 2>/dev/null
  case "$first:$last:$notified" in
    *[!0-9:]*|:*|*::*|*:) first=$now notified=0 ;;   # no record, or a malformed one
    *) if [ "$now" -lt "$last" ] || [ $(( now - last )) -gt "$MUX_DEFER_GAP_S" ]; then
         first=$now notified=0
       fi ;;
  esac
  if [ "$notified" = 0 ] && [ $(( now - first )) -ge "$MUX_DEFER_NOTICE_S" ]; then
    # Record before sending: a notice whose record cannot be kept would repeat
    # on every tick.
    _mux_defer_write "$f" "$first" "$now" 1 "$what" || return 0
    _mux_defer_notice "$what" $(( (now - first) / 60 )) "$first"
  else
    _mux_defer_write "$f" "$first" "$now" "$notified" "$what" || return 0
  fi
  # The owner's copy: due with the seat's, retried until the lane takes it.
  [ "$notified" = 1 ] || [ $(( now - first )) -ge "$MUX_DEFER_NOTICE_S" ] || return 0
  [ "$(head -n1 "$f.owner" 2>/dev/null)" = "$first" ] && return 0
  _mux_defer_owner_notice "$what" $(( (now - first) / 60 )) "$first" || return 0
  printf '%s\n' "$first" > "$f.owner" 2>/dev/null ||
    printf 'mux: cannot record the owner notice in %s.owner; the lane id keeps it single\n' "$f" >&2
  return 0
}

_mux_defer_write(){ # $1 file, $2 first, $3 last, $4 notified, $5 what
  if mkdir -p "${1%/*}" 2>/dev/null &&
     printf '%s %s %s\n%s\n' "$2" "$3" "$4" "$5" > "$1.tmp.$$" 2>/dev/null &&
     mv -f "$1.tmp.$$" "$1" 2>/dev/null; then
    return 0
  fi
  rm -f "$1.tmp.$$" 2>/dev/null
  printf 'mux: cannot record the deferral in %s; no long-wait notice\n' "$1" >&2
  return 1
}

# ": <words>" of the last refusal (MUX_COMPOSER_SAW), for a notice; else nothing.
_mux_saw_words(){ printf '%s' "${MUX_COMPOSER_SAW:+: $MUX_COMPOSER_SAW}"; }

_mux_defer_notice(){ # $1 what, $2 minutes waited, $3 first refusal epoch
  local text
  text="autodev: $(_mux_sender) has waited $2 min to type [$1] into this seat; every try was refused:"
  text="$text ${MUX_REFUSAL_REASON:-composer-busy} (${MUX_COMPOSER_WHY:-unknown})$(_mux_saw_words). It types only"
  text="$text when the input line is empty and no key arrived for ${MUX_QUIET_S} s."
  mux_lane_notice "$3" "$text"
}

# --- the owner's copy of the long-wait notice (I-1023) -------------------------
# The seat's own lane is read by nobody when the seat itself is the one parked:
# on 12-13 a manager seat sat refused for good and only the PI noticed. So the
# same episode's notice also goes, once, to the seat's owner, through the same
# sender (mux_lane_notice with a persona:<name> target). Never Slack, never the
# PI: the target is always a Persona's lane.
# mux_seat_owner_lane <sid>: print that target, or nothing.
#   Persona seat (workdir under $AUTODEV_PERSONA_ROOT/<name>/): the Method
#     Persona (AUTODEV_ALERT_LANE_TO, default persona:method, the sweep's
#     stuck-seat route); nothing for the Method seat itself. Only a
#     persona:<name> value is taken from AUTODEV_ALERT_LANE_TO: any other form
#     (a raw pane id could be the PI's) names no owner, and stderr says why.
#   PM manager seat (workdir is a plane's primary checkout: it holds
#     .pm/config.json and a .git folder, where a worktree has a .git file):
#     persona:<the config's persona>; nothing when the plane names none, when
#     the config is not exactly one JSON object, or when the name is not plain
#     [A-Za-z0-9_-] (a trailing newline included).
# The workdir is resolved first (realpath -m: symbolic links, "..") so its
# spelling cannot change the owner. A workdir that is not an absolute path
# (relative, an unexpanded "~"), that does not resolve (a link loop), or that
# cannot be read, names no owner.
mux_seat_owner_lane(){ # $1 sid
  local sid=$1 wd="" name to lib
  case "$sid" in ""|*[!A-Za-z0-9._-]*|.|..) return 0 ;; esac
  [ -f "$STATE/$sid.workdir" ] && wd=$(head -n1 "$STATE/$sid.workdir" 2>/dev/null)
  case "$wd" in /*) ;; *) return 0 ;; esac
  wd=$(realpath -m -- "$wd" 2>/dev/null) && [ -n "$wd" ] || return 0
  if ! command -v autodev_persona_name >/dev/null 2>&1; then
    lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/threshold-lib.sh"
    # shellcheck disable=SC1090,SC1091  # a sibling file, found at run time
    [ -f "$lib" ] && . "$lib"
  fi
  command -v autodev_persona_name >/dev/null 2>&1 || return 0
  name=$(autodev_persona_name "$wd")
  if [ -n "$name" ]; then
    to=${AUTODEV_ALERT_LANE_TO:-persona:method}
    case "$to" in
      persona:*[!A-Za-z0-9_-]*|persona:) ;;
      persona:*) [ "persona:${name,,}" = "${to,,}" ] || printf '%s\n' "$to"
                 return 0 ;;
    esac
    printf 'mux: no owner notice for seat %s: AUTODEV_ALERT_LANE_TO=%s is not persona:<name>\n' \
      "$sid" "$to" >&2
    return 0
  fi
  [ -f "$wd/.pm/config.json" ] && [ -d "$wd/.git" ] || return 0
  # -j prints the name as is (no newline added, none stripped by the $( ) below,
  # thanks to the "." sentinel); -s makes a second document or trailing junk
  # fail the whole read rather than print a first value. The name is checked
  # inside jq too: Bash's $( ) drops a NUL, so "teac\u0000her" would reach the
  # case below as "teacher".
  name=$(jq -j -s 'if length == 1 and (.[0].persona | type) == "string"
      and (.[0].persona | test("\\A[A-Za-z0-9_-]+\\z")) then .[0].persona else empty end' \
    "$wd/.pm/config.json" 2>/dev/null && printf .) || return 0
  name=${name%.}
  case "$name" in ""|*[!A-Za-z0-9_-]*) return 0 ;; esac
  printf 'persona:%s\n' "$name"
}

# 0 only when the owner's lane took the notice (DELIVERED or QUEUED); 1 when
# there is no owner or the send failed, so the caller tries again next refusal.
_mux_defer_owner_notice(){ # $1 what, $2 minutes waited, $3 first refusal epoch
  local to label text
  [ -n "${MUX_SESSION:-}" ] || return 1
  to=$(mux_seat_owner_lane "$MUX_SESSION")
  [ -n "$to" ] || return 1
  # The lane refuses control and format characters (an emoji's zero-width
  # joiner is one): alert-lib.sh's label cleaner, the one copy, drops them.
  _mux_alert_lib
  if command -v alert_label_clean >/dev/null 2>&1; then
    label=$(mux_tab_label 2>/dev/null | head -n1 | alert_label_clean)
  else
    label=""
  fi
  text="autodev: $(_mux_sender) has waited $2 min to type [$1] into the seat in pane $PANE"
  text="$text (tab \"${label:-unknown}\"); every try was refused:"
  text="$text ${MUX_REFUSAL_REASON:-composer-busy} (${MUX_COMPOSER_WHY:-unknown})$(_mux_saw_words). It types only"
  text="$text when the input line is empty and no key arrived for ${MUX_QUIET_S} s; the seat's"
  text="$text own lane has the same notice."
  mux_lane_notice "$3" "$text" "$to"
}

# One line to a lane inbox through session-send, never a raw pane send;
# nothing pages. The inbox is the seat's own (its pane) unless $3 names another
# target (persona:<name>). $1 seeds the message id, so a retry with the same
# seed resumes the same message instead of sending a second one. A tmux pane
# has no lane inbox: a notice to the seat itself goes to stderr (the caller's
# log) only. 0 = the lane took it (DELIVERED or QUEUED), or a tmux seat's line
# was logged; 1 = the send failed.
mux_lane_notice(){ # $1 = id seed, $2 = text, [$3 = target]
  local cmd=${AUTODEV_LANE_CMD:-} sender mid out rc text=$2 to=${3:-$PANE}
  sender=$(_mux_sender)
  if [ -z "${3:-}" ] && [ "$MUX" != herdr ]; then
    printf 'mux: %s on pane %s: a tmux pane has no lane inbox, no notice: %s\n' \
      "$sender" "$PANE" "$text" >&2
    return 0
  fi
  [ -n "$cmd" ] || cmd=$(command -v session-send 2>/dev/null) || cmd="$HOME/.local/bin/session-send"
  # For another target the seed also holds the pane and the agent session: two
  # seats with one owner must not share a message id, even when two herdr
  # servers each have a pane of that id.
  mid="m-$(printf '%s:%s:%s%s' "$PANE" "$sender" "$1" "${3:+:${MUX_SESSION:-}:$3}" | sha256sum | cut -c1-12)"
  local -a runner=()
  command -v timeout >/dev/null 2>&1 && runner=(timeout 30)
  out=$("${runner[@]}" "$cmd" --to "$to" --from "autodev-$sender" --id "$mid" --wait 1 \
    "$text" 2>&1 </dev/null); rc=$?
  [ "$rc" = 75 ] && rc=0
  if [ "$rc" = 0 ]; then
    printf 'mux: lane notice %s about pane %s sent to %s (%s)\n' "$mid" "$PANE" "$to" "$sender" >&2
  else
    printf 'mux: lane notice %s about pane %s to %s failed rc=%s: %s\n' "$mid" "$PANE" "$to" "$rc" \
      "$(printf '%s' "$out" | head -n 1)" >&2
    return 1
  fi
  return 0
}

# A refusal on the way to the keys restarts the still-offset clock (I-1023 r5),
# unless it is that hold itself: a dialog, a presence refusal, an unreadable
# screen or a draft seen in between is not a pane sitting still. Only for the
# sender that may pass a scrolled pane; another sender's refusal (a plain
# `scrolled` from pm-nudge) says nothing about the watcher's clock.
_mux_refused_reset(){
  [ "${MUX_SCROLLED_OK:-0}" = 1 ] && [ "${MUX_COMPOSER_WHY:-}" != scrolled-held ] || return 0
  _mux_still_reset || true
}

# A caller with a hard deadline sets MUX_SEND_DEADLINE (epoch seconds): the
# watcher's post-compaction redraw retry (I-1090), whose keys must not land
# past its span. The quiet wait and the screen reads before the keys run long,
# and the caller cannot see them, so the bound is checked here, after them and
# just before the keys: refuse, typing nothing, unless the keys land before the
# deadline. `date +%s` drops the fraction, so a whole second equal to the
# deadline already refuses. tmux types Enter one stage settle after the
# literal and a screen read, and refusing after the literal would leave it
# staged, so that settle plus a second for the read is counted before it.
# Those reads are not bounded, so `late` (I-1090 r3) checks again just before
# Enter, on the real clock with no padding: the settle and reads are spent.
# Past it, Enter is not sent and the literal stays staged (MUX_LINE_STAGED=1,
# so the watcher saves the staged state and locks session sends). No C-u goes
# either: it is a key past the deadline, and could erase what a person typed.
# Unset, or not a whole number, means no deadline: every other sender is
# unchanged. Not a composer refusal: it neither counts toward the long-wait
# notice nor restarts the still-offset clock.
_mux_refuse_past_deadline(){ # [$1 = late: after the tmux literal, before Enter]
  local d=${MUX_SEND_DEADLINE:-} now
  case "$d" in ''|*[!0-9]*) return 0 ;; esac
  now=$(date +%s)
  [ "${1:-}" != late ] && [ "$MUX" = tmux ] && now=$(( now + ${MUX_STAGE_SETTLE_S%%.*} + 1 ))
  [ "$now" -lt "$d" ] && return 0
  MUX_REFUSAL_REASON=deadline MUX_COMPOSER_WHY=deadline
  if [ "${1:-}" = late ]; then
    printf 'mux: refused: pane %s deadline passed before Enter; text left staged\n' "$PANE" >&2
  else
    printf 'mux: refused: pane %s deadline passed during the send guard; not sending\n' "$PANE" >&2
  fi
  return 1
}

# Send one literal line followed by Enter (the /handoff, /compact, continue text).
# tmux needs two commands for that operation, so re-check after staging the
# literal text and immediately before Enter: a dialog can open, or the person
# can start typing, between the two commands. In that race, leave the text
# staged and refuse the decisive key. The quiet window before the literal covers
# both sends; between them the composer must hold exactly our literal
# (_mux_refuse_composer_changed: one read, no second wait).
mux_send_line(){ # $1 = text
  # tmux stages the literal before the final guard. Callers persisting a retry
  # must be able to distinguish a refusal before staging from one that may have
  # left text in the input line.
  MUX_LINE_STAGED=0
  MUX_REFUSAL_REASON=""
  MUX_COMPOSER_WHY="" MUX_COMPOSER_CLASS="" MUX_COMPOSER_SAW=""
  MUX_STAGED_PANE=""
  _mux_refuse_staged_attempt && { _mux_refused_reset; return "$MUX_REFUSED"; }
  _mux_refuse_if_awaiting || { _mux_refused_reset; return "$MUX_REFUSED"; }
  _mux_refuse_composer_busy "$1" "" suggestion || { _mux_refused_reset; return "$MUX_REFUSED"; }
  _mux_refuse_past_deadline || return "$MUX_REFUSED"
  case "$MUX" in
    tmux)  MUX_LINE_STAGED=1
           tmux send-keys -t "$PANE" -l "$1" || return 1
           _mux_refuse_if_awaiting || { _mux_refused_reset; return "$MUX_REFUSED"; }
           _mux_refuse_composer_changed "$1" "$1" || { _mux_refused_reset; return "$MUX_REFUSED"; }
           _mux_refuse_past_deadline late || return "$MUX_REFUSED"
           tmux send-keys -t "$PANE" Enter || return 1 ;;
    herdr) "$MUX_HERDR" pane run "$PANE" "$1" >/dev/null 2>&1 || return 1 ;;
    *) return 1 ;;
  esac
  _mux_defer_clear
}

# Type literal text into the input line WITHOUT Enter (pm-nudge --stage-only).
# Guarded too: in a select menu the typed characters are keystrokes, and a digit
# picks an option. A successful stage is remembered (MUX_STAGED_TEXT/PANE/AT),
# so the Enter that follows it expects that text, and only it, in the composer.
mux_stage_text(){ # $1 = text
  MUX_REFUSAL_REASON=""
  MUX_COMPOSER_WHY="" MUX_COMPOSER_CLASS="" MUX_COMPOSER_SAW=""
  MUX_STAGED_PANE=""
  _mux_refuse_staged_attempt && { _mux_refused_reset; return "$MUX_REFUSED"; }
  _mux_refuse_if_awaiting || { _mux_refused_reset; return "$MUX_REFUSED"; }
  _mux_refuse_composer_busy "$1" "" suggestion || { _mux_refused_reset; return "$MUX_REFUSED"; }
  case "$MUX" in
    tmux)  tmux send-keys -t "$PANE" -l "$1" || return 1 ;;
    herdr) "$MUX_HERDR" pane send-text "$PANE" "$1" >/dev/null 2>&1 || return 1 ;;
    *) return 1 ;;
  esac
  MUX_STAGED_PANE=$PANE MUX_STAGED_TEXT=$1 MUX_STAGED_AT=$(_mux_now)
}

# Send a single named key (e.g. Escape) with no literal text.
#   --own-prompt  skip the dialog and composer guards. ONLY for a dialog the
#                 caller itself opened a moment ago with its own command in this
#                 same cycle (Codex's /compact confirmation), where no human
#                 question can be open.
mux_send_key(){ # [--own-prompt] $1 = key
  local expect="" now
  MUX_REFUSAL_REASON=""
  MUX_COMPOSER_WHY="" MUX_COMPOSER_CLASS="" MUX_COMPOSER_SAW=""
  _mux_refuse_staged_attempt && { _mux_refused_reset; return "$MUX_REFUSED"; }
  case "${1:-}" in
    --own-prompt)
      _mux_refuse_unowned || { _mux_refused_reset; return "$MUX_REFUSED"; }
      shift ;;
    *) [ -n "${MUX_STAGED_PANE:-}" ] && [ "$MUX_STAGED_PANE" = "$PANE" ] && expect=$MUX_STAGED_TEXT
       MUX_STAGED_PANE=""
       _mux_refuse_if_awaiting || { _mux_refused_reset; return "$MUX_REFUSED"; }
       now=$(_mux_now)
       if [ -n "$expect" ] && [ $(( now - ${MUX_STAGED_AT:-0} )) -le "$MUX_PAIR_GAP_S" ] 2>/dev/null; then
         _mux_refuse_composer_changed "$expect" "$expect" || { _mux_refused_reset; return "$MUX_REFUSED"; }
       elif [ -n "$expect" ]; then
         _mux_refuse_composer_busy "$expect" "$expect" || { _mux_refused_reset; return "$MUX_REFUSED"; }
       else
         _mux_refuse_composer_busy "$1" || { _mux_refused_reset; return "$MUX_REFUSED"; }
       fi ;;
  esac
  case "$MUX" in
    tmux)  tmux send-keys -t "$PANE" "$1" || return 1 ;;
    herdr) "$MUX_HERDR" pane send-keys "$PANE" "$1" >/dev/null 2>&1 || return 1 ;;
    *) return 1 ;;
  esac
  _mux_defer_clear
}
