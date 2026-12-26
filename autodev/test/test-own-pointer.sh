#!/usr/bin/env bash
# I-1473: a session is only ever pointed to a handoff that it named itself.
#
# On 2026-12-26 a session filed its handoff and a compact-request while a
# cold-cache cycle was waiting for its pane. The watcher sent /handoff all the
# same; that turn wrote no new pointer; the session's own pointer was then older
# than the /handoff, so the watcher took the path in the machine-wide
# handoffs/.latest, which another session had written seconds before.
#
# Pinned here: the watcher never reads the shared file; an own pointer newer than
# the last compaction stands, whatever its age against /handoff; any other is
# dropped and the session is told so; a compact-request filed before the cycle
# commits makes it compact-only; a pointer that is a link, holds two lines, or
# names a relative or missing path counts as none.

. "$(dirname "$0")/lib.sh"

SID=14731473-1473-1473-1473-147314731473

LOGF() { cat "$AUTODEV_HOME/logs/auto-handoff.log" 2>/dev/null; }
sent() { cat "$SB/sent.log" 2>/dev/null; }
count_sent() { grep -cxF -- "$1" "$SB/sent.log" 2>/dev/null || true; }
reload_of() { printf 'Read the handoff at "%s" and continue execution from where it leaves off.' "$1"; }
NONE='A compaction just occurred, but no handoff is registered for THIS session.'

# wait_until <seconds> <command...>: poll until the command succeeds.
wait_until() {
  local end=$(( $(date +%s) + $1 )); shift
  until "$@"; do
    [ "$(date +%s)" -lt "$end" ] || return 1
    sleep 0.1
  done
}
in_log() { LOGF | grep -qF -- "$1"; }
was_sent() { sent | grep -qxF -- "$1"; }

setup() { # $1 = pct
  sandbox_new
  stub_mux
  # The pane is busy while $SB/busy exists; each reading leaves $SB/was-read.
  cat >> "$BIN/mux-lib.sh" <<'STUB'
mux_busy(){ : > "$SB/was-read"; [ -f "$SB/busy" ]; }
STUB
  arm
  session_new "$SID" "$1" "w1:p1"
  export MUX_LIVE_PANES="w1:p1" MUX_BUSY=0
  export AUTODEV_SETTLE=0 AUTODEV_POLL=1 AUTODEV_PRECHECK=30 AUTODEV_WAIT_IDLE=30 \
    AUTODEV_WAIT_COMPACT=30 AUTODEV_COMPACT_IDLE_WAIT=10
  H="$AUTODEV_HOME/handoffs"
  PER="$H/.latest.$SID"
  OURS="$H/2026.01.02 00.00.00 handoff-green-kettle.md"
  NEWER="$H/2026.01.03 00.00.00 handoff-green-kettle-again.md"
  FOREIGN="$H/2026.01.02 00.00.09 handoff-blue-lantern.md"
  printf 'ours\n' > "$OURS"
}

# own_pointer <when>: this session named $OURS at that time.
own_pointer() { printf '%s\n' "$OURS" > "$PER"; touch -d "$1" "$PER" "$OURS"; }
compacted_at() { date -d "$1" +%s > "$STATE/$SID.compacted"; touch -d "$1" "$STATE/$SID.compacted"; }

# The other session of the machine writes its handoff and the shared file.
other_session() { printf 'not ours\n' > "$FOREIGN"; printf '%s\n' "$FOREIGN" > "$H/.latest"; }

# Each odd form of a pointer names (or leads to) a real handoff, so only the
# form itself can make it count as none; "missing" names no file.
odd_pointer() { # $1 = link | two-lines | relative | missing
  rm -f "$PER"
  case "$1" in
    link) printf '%s\n' "$OURS" > "$SB/elsewhere"; ln -s "$SB/elsewhere" "$PER" ;;
    two-lines) printf '%s\n%s\n' "$OURS" "$OURS" > "$PER" ;;
    relative) printf '%s\n' "handoffs/${OURS##*/}" > "$PER" ;;
    missing) printf '%s\n' "$H/2026.01.04 00.00.00 handoff-gone.md" > "$PER" ;;
  esac
}

# The session's side of a cycle. On /handoff the other session writes first,
# then $1 runs (what this session's turn writes), then the turn ends. On
# /compact $2 runs, then the real SessionStart hook reports the compaction.
session_side() { # $1 = command at /handoff, $2 = command at /compact
  (
    hd=0
    for _ in $(seq 1 300); do
      if [ "$hd" = 0 ] && was_sent /handoff; then
        other_session; ${1:-:}
        printf '%s\n' "$(( $(date +%s) + 1 ))" > "$STATE/$SID.idle"; hd=1
      fi
      if was_sent /compact; then
        ${2:-:}
        sleep 1.1   # the watcher wants a stamp of a later second than its send
        printf '{"session_id":"%s"}' "$SID" | bash "$BIN/sessionstart-compact.sh" > "$SB/hook.out"
        exit 0
      fi
      [ -f "$SB/side-stop" ] && exit 0
      sleep 0.1
    done
  ) &
  side=$!
}
# The watcher runs from AUTODEV_HOME, where the relative form does resolve.
watch() { ( cd "$AUTODEV_HOME" && bash "$BIN/auto-handoff-watch.sh" "$SID" ) >/dev/null 2>&1; }
cycle() { session_side "$@"; watch; : > "$SB/side-stop"; wait "$side" 2>/dev/null; }

assert_reload() { # $1 = label, $2 = own | newer | none
  local want
  case "$2" in own) want=$(reload_of "$OURS") ;; newer) want=$(reload_of "$NEWER") ;; esac
  if [ "$2" = none ]; then
    assert_contains "$1: the reload says there is no handoff" "$(sent)" "$NONE"
    assert_not_contains "$1: and names no file" "$(sent)" "Read the handoff at"
  else
    assert_eq "$1: the last line sent names this session's own handoff" "$(sent | tail -n 1)" "$want"
  fi
  assert_not_contains "$1: another session's path is never sent" "$(sent)" "$FOREIGN"
  assert_not_contains "$1: nor logged" "$(LOGF)" "$FOREIGN"
}

# A cycle starts for one reason and waits for the busy pane; meanwhile the
# session files its handoff and its compact-request, and only then goes idle.
# The other session writes the shared file after the cycle's TRIGGER line.
request_during_wait() { # $1 = command that files the session's handoff and request
  : > "$SB/busy"
  session_side
  watch & watcher=$!
  wait_until 20 test -f "$SB/was-read" || _fail "harness: the watcher never read the busy pane" "$(LOGF)"
  "$1"
  ( wait_until 20 in_log "TRIGGER (" && other_session ) & other=$!
  rm -f "$SB/busy"
  wait "$watcher"; wait "$other"
  : > "$SB/side-stop"; wait "$side" 2>/dev/null
}
# The real helper records the pointer. It then sees the watcher's lock and files
# no marker; from a sandboxed session (another PID namespace) it does not see
# it and files one, which is what happened on 2026-12-26.
files_handoff_and_request() {
  bash "$BIN/request-handoff.sh" "$SID" --compact-only --handoff "$OURS" >/dev/null 2>&1
  [ -f "$STATE/$SID.compact-request" ] || : > "$STATE/$SID.compact-request"
}

assert_one_compact_no_handoff() { # $1 = label, $2 = the reason the cycle began for
  assert_eq "$1: one /compact" "$(count_sent /compact)" 1
  assert_eq "$1: no /handoff" "$(count_sent /handoff)" 0
  assert_file "$1: the shared file was there to be read" "$H/.latest"
  assert_reload "$1" own
  assert_contains "$1: the cycle is logged as the request's" "$(LOGF)" "TRIGGER (compact-requested)"
  assert_contains "$1: with the reason it began for" "$(LOGF)" "($2) turns compact-only"
  assert_contains "$1: it completed" "$(LOGF)" "CYCLE COMPLETE (compact-requested, dry=0)"
  assert_no_file "$1: the request is consumed" "$STATE/$SID.compact-request"
}

echo "== the case of 2026-12-26: a request filed while a cold-cache cycle waits =="
setup 30
compacted_at '3 hours ago'
date -d '8 minutes ago' +%s > "$STATE/$SID.idle"
request_during_wait files_handoff_and_request
assert_one_compact_no_handoff "cold cache" cold-cache
sandbox_rm

echo "== the same for the other reasons of a full cycle =="
setup 40
request_during_wait files_handoff_and_request
assert_one_compact_no_handoff "threshold" threshold
sandbox_rm
setup 20
: > "$STATE/$SID.handoff-request"; touch -d '1 minute ago' "$STATE/$SID.handoff-request"
request_during_wait files_handoff_and_request
assert_one_compact_no_handoff "handoff-request" requested
# The handoff-request itself was not consumed; the compaction has satisfied it.
# shellcheck disable=SC1091
( . "$BIN/request-lib.sh"; request_valid "$STATE" "$H" "$SID" handoff-request ); rc=$?
assert_eq "handoff-request: spent after the compaction, so it starts no second cycle" "$rc" 1
sandbox_rm

echo "== a compact-request that is not valid does not stop /handoff =="
setup 40
compacted_at '1 hour ago'
files_stale_request() { own_pointer '2 hours ago'; : > "$STATE/$SID.compact-request"; }
request_during_wait files_stale_request
assert_eq "a request for a handoff already compacted: /handoff is sent" "$(count_sent /handoff)" 1
sandbox_rm
setup 40
files_link_request() { odd_pointer link; : > "$STATE/$SID.compact-request"; }
request_during_wait files_link_request
assert_eq "a request whose pointer is a link: /handoff is sent" "$(count_sent /handoff)" 1
assert_reload "a request whose pointer is a link" none
sandbox_rm

echo "== no request: /handoff is sent, and its turn writes nothing =="
setup 40
compacted_at '3 hours ago'
own_pointer '10 seconds ago'
cycle
assert_eq "own pointer older than /handoff: /handoff was sent" "$(count_sent /handoff)" 1
assert_reload "own pointer older than /handoff" own
assert_contains "own pointer older than /handoff: the hook names it too" "$(cat "$SB/hook.out")" "$OURS"
sandbox_rm
setup 40
own_pointer '2 hours ago'
cycle
assert_reload "a session that never compacted" own
sandbox_rm

echo "== no own pointer, a young shared file =="
setup 40
cycle
assert_eq "no own pointer: /handoff was sent" "$(count_sent /handoff)" 1
assert_reload "no own pointer" none
assert_no_file "no own pointer: none is made" "$PER"
assert_eq "no own pointer: one WARN line after the handoff turn" \
  "$(LOGF | grep -c 'WARN no handoff of its own')" 1
sandbox_rm

echo "== an own pointer from before the last compaction =="
setup 40
own_pointer '2 hours ago'
compacted_at '1 hour ago'
cycle
assert_reload "pointer older than the compaction" none
assert_no_file "pointer older than the compaction: dropped" "$PER"
assert_eq "pointer older than the compaction: one WARN line after the handoff turn" \
  "$(LOGF | grep -c 'WARN no handoff of its own')" 1
sandbox_rm

echo "== a normal cycle: /handoff writes a new own pointer =="
setup 40
own_pointer '2 hours ago'
compacted_at '1 hour ago'
writes_newer() {
  printf 'ours\n' > "$NEWER"
  bash "$BIN/request-handoff.sh" "$SID" --compact-only --handoff "$NEWER" >/dev/null 2>&1
}
cycle writes_newer
assert_reload "normal cycle" newer
assert_contains "normal cycle: completed" "$(LOGF)" "CYCLE COMPLETE (threshold, dry=0)"
sandbox_rm

echo "== a pointer in an odd form counts as none =="
for form in link two-lines relative missing; do
  # After the /handoff turn.
  setup 40
  cycle "odd_pointer $form"
  assert_reload "$form, written by the /handoff turn" none
  sandbox_rm
  # At the reload alone (prepare_reload_line): a compact-only cycle has no
  # /handoff turn after which the pointer is judged.
  setup 20
  own_pointer '10 seconds ago'; : > "$STATE/$SID.compact-request"
  cycle : "odd_pointer $form"
  assert_eq "$form, at the reload: the cycle was compact-only" "$(count_sent /handoff)" 0
  assert_reload "$form, at the reload" none
  sandbox_rm
  # While the pane stays busy after /handoff (handoff_written_since).
  setup 40
  export AUTODEV_WAIT_IDLE=3
  odd_then_busy() { odd_pointer "$form"; : > "$SB/busy"; }
  cycle odd_then_busy
  assert_contains "$form, pane still busy: the handoff turn is not taken as written" \
    "$(LOGF)" "ABORT handoff did not complete within 3s"
  sandbox_rm
done

echo "== pointer_handoff, the one reader =="
setup 40
# shellcheck disable=SC1091
. "$BIN/request-lib.sh"
own_pointer now
assert_eq "one absolute path: printed" "$(pointer_handoff "$PER")" "$OURS"
printf '%s' "$OURS" > "$PER"
assert_eq "no newline at the end: printed" "$(pointer_handoff "$PER")" "$OURS"
for form in link two-lines relative missing; do
  odd_pointer "$form"
  got=$(cd "$AUTODEV_HOME" && pointer_handoff "$PER"); rc=$?
  assert_eq "$form: nothing printed, status 1" "$got|$rc" "|1"
done
: > "$PER"
got=$(pointer_handoff "$PER"); assert_eq "empty: status 1" "$got|$?" "|1"
printf '%s\n' "$H" > "$PER"
got=$(pointer_handoff "$PER"); assert_eq "a folder: status 1" "$got|$?" "|1"
sandbox_rm

echo "== the handoff skill's block writes no shared file =="
setup 40
mkdir -p "$SB/home/.claude/skills/autodev"
cp -r "$BIN" "$SB/home/.claude/skills/autodev/bin"
# The block that names the handoff just written, with the path filled in.
awk '/^```bash$/ { inb=1; b=""; next }
     /^```$/ { if (inb && b ~ /<full handoff path>/) printf "%s", b; inb=0; next }
     inb { b = b $0 "\n" }' "$SKILL_DIR/../handoff/references/write-workflow.md" > "$SB/block.tmpl"
OURS_LINE="hf=\"$OURS\""
while IFS= read -r l; do
  case "$l" in 'hf="<full handoff path>"') l=$OURS_LINE ;; esac
  printf '%s\n' "$l"
done < "$SB/block.tmpl" > "$SB/block.sh"
assert_contains "the block was found and filled in" "$(cat "$SB/block.sh")" "$OURS_LINE"
( unset AUTODEV_HOME; export HOME="$SB/home" CLAUDE_CODE_SESSION_ID="$SID"
  mkdir -p "$HOME/agents/handoffs"; bash "$SB/block.sh" ) >/dev/null 2>&1
SH="$SB/home/agents"
assert_eq "the block records this session's own pointer" "$(cat "$SH/handoffs/.latest.$SID" 2>/dev/null)" "$OURS"
assert_file "the block files the compact-request" "$SH/state/$SID.compact-request"
assert_eq "the block leaves no other pointer file" \
  "$(find "$SH/handoffs" -mindepth 1 ! -name ".latest.$SID")" ""
sandbox_rm

finish
