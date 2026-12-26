#!/usr/bin/env bash
# SessionStart hook (matcher/source: compact), shared by Claude Code and Codex.
# It records compaction completion and injects this session's reload instruction.
input=$(cat)
: "${AUTODEV_HOME:=$HOME/agents}"; export AUTODEV_HOME
STATE="$AUTODEV_HOME/state"
mkdir -p "$STATE" 2>/dev/null

sid=$(printf '%s' "$input" | jq -r '.session_id // empty')
tpath=$(printf '%s' "$input" | jq -r '.transcript_path // empty')
[ -z "$sid" ] && [ -n "$tpath" ] && sid=$(basename "$tpath" .jsonl)

# Read THIS session's own pointer, and only it. Built-in auto-compaction can fire
# with no handoff, while the shared .latest pointer may belong to another live
# session. Missing session-local state therefore fails closed. The pointer is read
# by pointer_handoff (request-lib.sh), as the watcher reads it; without that lib
# it counts as none.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
[ -f "$HERE/request-lib.sh" ] && . "$HERE/request-lib.sh"
ctx="A compaction just occurred and no handoff is registered for THIS session. Do not adopt another session's handoff from $AUTODEV_HOME/handoffs — re-orient from this session's own transcript and continue, or ask the user."
delivered=""
if [ -n "$sid" ] && hf=$(pointer_handoff "$AUTODEV_HOME/handoffs/.latest.$sid" 2>/dev/null); then
  ctx="A handoff was written just before this compaction. Read it now and continue execution from where it leaves off: $hf"
  delivered=$hf
fi

# <sid>.compact-handoff records which handoff this context carries (an empty
# line for the fail-closed text). It is written after <sid>.compacted, so a
# record not older than that stamp belongs to this compaction; a failed write
# removes the last one. request-lib.sh reads it: a turn completed after the
# compaction had this handoff in view, so a reload the watcher could not type
# for it is retired, not lost (I-1090).
[ -n "$sid" ] && printf '%s\n' "$(date +%s)" > "$STATE/$sid.compacted" 2>/dev/null
case "$sid" in
  ''|*/*|*..*) ;;
  *) rec="$STATE/$sid.compact-handoff"
     { printf '%s\n' "$delivered" > "$rec.tmp.$$" && mv -f "$rec.tmp.$$" "$rec"; } 2>/dev/null ||
       rm -f "$rec.tmp.$$" "$rec" 2>/dev/null ;;
esac
jq -n --arg c "$ctx" '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$c}}'
exit 0
