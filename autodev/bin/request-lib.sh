# request-lib.sh — when is a compact/handoff request still worth honouring?
# Sourced by auto-handoff-watch.sh and auto-handoff-sweep.sh; they MUST agree.
#
# Age never decides. A /goal session can run one turn for hours with the pane
# never idle, so a perfectly good request outlives any TTL and was being deleted
# unserved. A request is stale only when it has been SATISFIED or cannot be:
#   compact-request  the session's own pointer (handoffs/.latest.<sid>) does not
#                    stand (own_pointer_stands): it names no handoff, or the
#                    POINTER is OLDER than the session's last compaction
#                    (<sid>.compacted) — that compaction already consumed it.
#                    The age of the handoff file it names never counts: a later
#                    edit of an old handoff must not revive a spent request.
#   handoff-request  asks for a handoff that is not written yet, so no pointer is
#                    expected; stale only once a compaction is newer than the request.
# Comparisons use -nt (sub-second where available); an exact tie keeps the request,
# since a lost request parks the session while a kept one costs one extra /compact.
# $1 = state dir, $2 = handoffs dir, $3 = sid, $4 = compact-request|handoff-request,
# $5 = optional path of the request file to judge (default: the live marker)
request_valid() {
  local state=$1 handoffs=$2 sid=$3 kind=$4 req comp
  req=${5:-$state/$sid.$kind}; comp="$state/$sid.compacted"
  [ -f "$req" ] || return 1
  if [ "$kind" = handoff-request ]; then
    [ -f "$comp" ] || return 0
    ! [ "$comp" -nt "$req" ]
    return
  fi
  own_pointer_stands "$state" "$handoffs" "$sid"
}

# The keys of the requests that hold a session's tools, one per line: the mtime in
# ns of each compact-request and handoff-request that no compaction has satisfied.
# A re-filed request gets its old mtime back, so its key stays; a new request has
# a new one. The one rule for the gate (cc-handoff-gate.sh) and for the stamps the
# watcher writes for it. 1 when a time cannot be read.
pending_request_keys() { # $1 = state dir, $2 = sid
  local k f
  for k in compact-request handoff-request; do
    f="$1/$2.$k"
    [ -f "$f" ] || continue
    [ -f "$1/$2.compacted" ] && [ "$1/$2.compacted" -nt "$f" ] && continue
    date -r "$f" +%s%N 2>/dev/null || return 1
  done
}

# <sid>.gate-refused.<key> (I-1485): a send for a pending request was refused.
#   line 1  epoch seconds of the first refusal for the request with that key
#   line 2  the last refusal, "class=<word> len=<n>", never a text of the screen
# The watcher writes it; the gate releases the request AUTODEV_GATE_REFUSED_BOUND
# seconds after line 1. A landed send removes it, a new request has another key.
#
# Print line 1 when the stamp is a plain file that holds a time not later than
# now; 1 for a link, an unreadable file, no number, or a time in the future.
gate_refused_since() { # $1 = stamp, $2 = now
  local t=""
  [ -f "$1" ] && ! [ -L "$1" ] || return 1
  { IFS= read -r t < "$1"; } 2>/dev/null
  case "$t" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#t}" -le 12 ] || return 1
  t=$(( 10#$t ))
  [ "$t" -le "$2" ] || return 1
  printf '%s\n' "$t"
}
# Print line 2 when it has its shape, else class=unknown len=0.
gate_refused_what() { # $1 = stamp
  local w="" _
  [ -f "$1" ] && ! [ -L "$1" ] && { { IFS= read -r _ && IFS= read -r w; } < "$1"; } 2>/dev/null
  [[ $w =~ ^class=[a-z-]{1,40}\ len=[0-9]{1,9}$ ]] || w="class=unknown len=0"
  printf '%s\n' "$w"
}
# Write a stamp. 1 when it cannot be written (a folder in its place). The dot before
# the temporary name keeps it out of each glob over the session's markers.
gate_refused_write() { # $1 = stamp, $2 = first refusal epoch, $3 = "class=... len=..."
  local tmp="${1%/*}/.${1##*/}.tmp.$$"
  [ -L "$1" ] && rm -f "$1" 2>/dev/null
  if [ ! -d "$1" ] && { printf '%s\n%s\n' "$2" "$3" > "$tmp" && mv -f "$tmp" "$1"; } 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  return 1
}

# <sid>.gate-released.<key> (I-1485): the gate released the request with that key, so
# the session's tools pass. The same two lines as the stamp: since when the request
# was held or its sends refused, and what the last refusal saw. The sweep reads it
# with the two readers above and tells people.

# Print the paths of a session's markers <sid>.<kind>.<key>, one per line, for each
# given kind. A key is a plain number right after the kind; any other name is not a
# marker, and no loop over the markers may touch it.
gate_markers() { # $1 = state dir, $2 = sid, $3... = kinds
  local dir=$1 sid=$2 k f
  shift 2
  for k in "$@"; do
    for f in "$dir/$sid.$k".*; do
      case "${f#"$dir/$sid.$k."}" in ''|*[!0-9]*) continue ;; esac
      printf '%s\n' "$f"
    done
  done
}

# Remove a stale request without ever deleting a valid one. Judging then rm'ing is
# a race: between the two, the session can land a new handoff pointer (or file a
# new request), and a plain rm would destroy it. So: claim the file with an atomic
# mv, judge the CLAIMED file again, and only then delete; if it turned valid,
# put it back — never over a newer request filed meanwhile (mv -n).
# Returns 0 if a stale request was removed, 1 otherwise (valid, or none).
remove_stale_request() { # same args as request_valid
  local state=$1 sid=$3 kind=$4 req claim
  req="$state/$sid.$kind"
  request_valid "$@" && return 1
  [ -f "$req" ] || return 1
  claim="$req.stale.$$"
  mv -f "$req" "$claim" 2>/dev/null || return 1   # lost the race to another cleaner
  if request_valid "$1" "$2" "$3" "$4" "$claim"; then
    mv -n "$claim" "$req" 2>/dev/null
    rm -f "$claim" 2>/dev/null                    # still there only if a newer request won
    return 1
  fi
  rm -f "$claim" 2>/dev/null
  return 0
}

# Print the handoff that a session's own pointer file (handoffs/.latest.<sid>)
# names; 1, printing nothing, when the pointer counts as none (I-1473): it is
# missing or a link, symbolic or hard (which could be another session's pointer),
# it holds more than one line, or its line is not the absolute path of an
# existing file that is not itself a symbolic link. A link higher up in that path
# is allowed.
pointer_handoff() { # $1 = pointer file
  local p links
  [ -f "$1" ] && ! [ -L "$1" ] || return 1
  # -c is the form of Linux, -f that of macOS; with neither, the count is unknown.
  links=$(stat -c %h "$1" 2>/dev/null) || links=$(stat -f %l "$1" 2>/dev/null) || return 1
  [ "$links" = 1 ] || return 1
  # The "." keeps the newlines at the end, which $( ) would drop uncounted.
  p=$(cat "$1" 2>/dev/null && printf .) || return 1
  p=${p%.}; p=${p%$'\n'}
  case "$p" in *$'\n'*) return 1 ;; /*) ;; *) return 1 ;; esac
  [ -f "$p" ] && ! [ -L "$p" ] || return 1
  printf '%s' "$p"
}

# 0 when a session's own pointer still stands: it names a handoff, and no
# compaction completed after the pointer was written (one that did has used it
# up). With no <sid>.compacted the session never compacted; a tie keeps the
# pointer. The one freshness rule, for request_valid, the watcher, the
# SessionStart hook and request-handoff.sh.
own_pointer_stands() { # $1 = state dir, $2 = handoffs dir, $3 = sid, [$4 = pointer file to judge]
  local ptr=${4:-$2/.latest.$3}
  pointer_handoff "$ptr" >/dev/null && ! [ "$1/$3.compacted" -nt "$ptr" ]
}

# Remove a session's own pointer that does not stand, and never a good one:
# request-handoff.sh can put a new pointer in place between the look and the
# removal. As in remove_stale_request: claim, judge the claimed file, put it back
# when it is good, never over a newer one. A rename keeps the mtime, so the
# claimed file is judged by the time it was written.
# Only a regular file or a symbolic link is claimed: rm could not remove a folder
# that was renamed away, and its claim would stay behind.
# Returns 0 when no pointer that stands is left, 1 when one stands, 2 when
# something that is neither a file nor a link lies there, which stays.
drop_spent_pointer() { # $1 = state dir, $2 = handoffs dir, $3 = sid
  local per="$2/.latest.$3" claim="$2/.latest.$3.stale.$$"
  own_pointer_stands "$1" "$2" "$3" && return 1
  [ -e "$per" ] && ! [ -f "$per" ] && ! [ -L "$per" ] && return 2
  if mv -f "$per" "$claim" 2>/dev/null; then
    own_pointer_stands "$1" "$2" "$3" "$claim" && mv -n "$claim" "$per" 2>/dev/null
    rm -f "$claim" 2>/dev/null   # spent, or good but a newer pointer is there
  fi
  ! own_pointer_stands "$1" "$2" "$3"
}

# The reload line the watcher types after a compaction, and its fail-closed
# variant for a session with no handoff of its own. The watcher builds the line
# here, and reload_line_handoff reads the handoff back out of a saved marker, so
# the two cannot drift apart.
RELOAD_LINE_PRE='Read the handoff at "'
RELOAD_LINE_POST='" and continue execution from where it leaves off.'
RELOAD_LINE_NONE_PRE='A compaction just occurred, but no handoff is registered for THIS session.'
reload_line_for() { # $1 = handoff path; prints the reload line (no newline)
  printf '%s%s%s' "$RELOAD_LINE_PRE" "$1" "$RELOAD_LINE_POST"
}
reload_line_none() { # $1 = handoffs dir; prints the fail-closed reload line
  printf '%s Do not read another session'"'"'s handoff from %s — re-orient from this session'"'"'s own transcript and continue, or ask the user.' \
    "$RELOAD_LINE_NONE_PRE" "$1"
}
# Print the handoff path a reload line names, or nothing for the fail-closed
# line. Non-zero for a line of neither shape.
reload_line_handoff() { # $1 = reload line
  local l=$1
  case "$l" in
    "$RELOAD_LINE_PRE"*"$RELOAD_LINE_POST")
      l=${l#"$RELOAD_LINE_PRE"}
      printf '%s' "${l%"$RELOAD_LINE_POST"}"
      return 0 ;;
    "$RELOAD_LINE_NONE_PRE"*) return 0 ;;
  esac
  return 1
}

# 0 when the SessionStart hook of the latest compaction already put the
# marker's own handoff into the session's context (I-1090). The hook
# (sessionstart-compact.sh) stamps <sid>.compacted, then writes
# <sid>.compact-handoff: the handoff path it injected, or an empty line for its
# fail-closed text. Claude Code attaches that additionalContext to the first
# turn after the compaction, whatever message starts it: a lane message, a
# scheduled task or a task notification. So a completed turn newer than the
# marker read the same instruction the reload would have typed. Without that
# record (an older hook, a failed write, a record older than the compaction, or
# another handoff) nothing proves it, and the reload stays owed.
reload_handoff_delivered() { # $1 = state, $2 = sid, $3 = marker
  local rec="$1/$2.compact-handoff" comp="$1/$2.compacted" line want got
  [ -f "$rec" ] && [ -r "$rec" ] && [ -f "$comp" ] || return 1
  ! [ "$comp" -nt "$rec" ] || return 1
  line=$(head -n 1 "$3" 2>/dev/null) || return 1
  want=$(reload_line_handoff "$line") || return 1
  got=$(head -n 1 "$rec" 2>/dev/null) || return 1
  [ "$got" = "$want" ]
}

# Prints new-handoff-request or new-handoff when the session filed a handoff
# request, or wrote a handoff, after the marker; 1 otherwise. Both reload
# markers (reload-pending and reload-owed) are retired by this.
reload_newer_handoff_reason() { # $1 = state, $2 = handoffs, $3 = sid, $4 = marker
  if [ -f "$1/$3.handoff-request" ] && [ "$1/$3.handoff-request" -nt "$4" ]; then
    printf 'new-handoff-request\n'
    return 0
  fi
  if [ -f "$2/.latest.$3" ] && [ "$2/.latest.$3" -nt "$4" ]; then
    printf 'new-handoff\n'
    return 0
  fi
  return 1
}

# <sid>.reload-owed (I-1201): the watcher sent /compact, its wait ended before
# the compaction did, and so the reload line is owed once the compaction ends.
# reload-pending cannot say this: the sweep types on it at once. The format is
# a contract with another tool:
#   line 1  epoch seconds when /compact was sent (the clock of <sid>.compacted)
#   line 2  the reload line, exactly as reload-pending holds it
# Its limit counts from "since", the smallest of: line 1, when it is a whole
# number of at most 12 digits; the file's mtime; its ctime. It is valid while
# now - since < RELOAD_OWED_TTL, and not valid when since lies in the future.
# since does not depend on when it is read, so a marker past its limit does not
# come back; and nothing sets a ctime by hand, so no stamp in the file or on it
# moves the limit past one hour from the last change to the file.
RELOAD_OWED_TTL=3600

# _reload_owed_read <file>: sets owed_anchor ("since" above) and owed_since, the
# time /compact was sent: line 1, or empty when line 1 is not a number or is
# later than the ctime (the watcher takes line 1 before it writes the file).
# When the file times cannot be read, line 1 alone counts; owed_anchor is empty
# when there is no time at all. 1 when the file is gone.
_reload_owed_read() {
  local f=$1 times mt ct
  owed_since=""; owed_anchor=""
  [ -f "$f" ] || return 1
  times=$(stat -c '%Y %Z' "$f" 2>/dev/null) \
    || times=$(stat -f '%m %c' "$f" 2>/dev/null) || times=""
  owed_since=$(head -n 1 "$f" 2>/dev/null) || owed_since=""
  case "$owed_since" in
    ''|*[!0-9]*) owed_since="" ;;
    *) if [ "${#owed_since}" -gt 12 ]; then
         owed_since=""
       else
         owed_since=$(( 10#$owed_since ))
       fi ;;
  esac
  owed_anchor=$owed_since
  [ -n "$times" ] || return 0
  mt=${times% *}; ct=${times#* }
  [ -n "$owed_since" ] && [ "$owed_since" -gt "$ct" ] && owed_since=""
  owed_anchor=${owed_since:-$ct}
  [ "$mt" -ge "$owed_anchor" ] || owed_anchor=$mt
  return 0
}

# What an owed reload needs now. Read-only; the watcher acts on it under the
# cycle lock, the sweep reads it to decide whether to wake the watcher.
#   compacted            the compaction ended after the /compact was sent, inside
#                        the window: promote it to reload-pending
#   new-handoff-request  retired (reload_newer_handoff_reason)
#   new-handoff          retired
#   expired              the window closed with no compaction, or the marker is
#                        not valid (since lies in the future, or has no time)
#   waiting              the compaction has not ended: send nothing else
# 1 when there is no marker.
reload_owed_status() { # $1 = state, $2 = handoffs, $3 = sid, [$4 = now]
  local state=$1 handoffs=$2 sid=$3 f="$1/$3.reload-owed" now=${4:-} cv
  [ -n "$now" ] || now=$(date +%s)
  _reload_owed_read "$f" || return 1
  if [ -z "$owed_anchor" ] || [ "$owed_anchor" -gt "$now" ]; then
    printf 'expired\n'; return 0
  fi
  cv=$(head -n 1 "$state/$sid.compacted" 2>/dev/null) || cv=""
  case "$cv" in ''|*[!0-9]*) cv=0 ;; esac
  [ "${#cv}" -le 12 ] || cv=0
  cv=$(( 10#$cv ))
  # Compared with the send time: an mtime set to before it must not let the
  # compaction before this one promote the marker.
  if [ "$cv" -gt "${owed_since:-$owed_anchor}" ] &&
     [ "$cv" -lt $(( owed_anchor + RELOAD_OWED_TTL )) ]; then
    printf 'compacted\n'; return 0
  fi
  reload_newer_handoff_reason "$state" "$handoffs" "$sid" "$f" && return 0
  if [ "$now" -ge $(( owed_anchor + RELOAD_OWED_TTL )) ]; then
    printf 'expired\n'; return 0
  fi
  printf 'waiting\n'
}

# A refused post-compaction reload is obsolete once its session has filed or
# written a newer handoff, or has completed a turn, after the hook's proof
# record, that the compaction's own SessionStart hook gave this handoff
# (reload_handoff_delivered). A completed
# turn without that proof does not retire it: the turn may have been a lane
# message the session answered without ever reading the handoff. Shared by the
# watcher and the sweeper so they agree on when a durable retry is superseded.
reload_marker_retire_reason() { # $1 = state, $2 = handoffs, $3 = sid, $4 = marker
  local state=$1 handoffs=$2 sid=$3 marker=$4
  reload_newer_handoff_reason "$state" "$handoffs" "$sid" "$marker" && return 0
  # The turn must also have ended after the proof record: the hook writes
  # .compacted, then .compact-handoff, and the watcher can save the marker
  # between the two, so an .idle newer than the marker can still predate the
  # record, from a turn that ended before the handoff was delivered.
  if [ -f "$state/$sid.idle" ] && [ "$state/$sid.idle" -nt "$marker" ] &&
     [ "$state/$sid.idle" -nt "$state/$sid.compact-handoff" ] &&
     reload_handoff_delivered "$state" "$sid" "$marker"; then
    printf 'completed-turn\n'
    return 0
  fi
  return 1
}
