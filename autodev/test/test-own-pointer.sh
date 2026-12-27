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
# names a relative or missing path counts as none, and so does a hard link or a
# path that is itself a link. The same holds at the second door to a session, the
# SessionStart hook, which also gives no pointer that a compaction has used up;
# the age of the pointer decides, never that of the handoff file; a pointer that
# lands while a spent one is being removed stays, and so does a folder in its
# place; and an odd session id makes the hook write nothing.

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
# form itself can make it count as none; "missing" names no file. Each link leads
# to the other session's handoff: "link" and "hard-link" through the shared file,
# "handoff-link" as the path that the pointer names. "blank-line" is the form of
# two lines that a plain $(cat) takes for one.
odd_pointer() { # $1 = link | hard-link | handoff-link | two-lines | blank-line | relative | missing
  rm -f "$PER"
  case "$1" in
    link) other_session; ln -s "$H/.latest" "$PER" ;;
    hard-link) other_session; ln "$H/.latest" "$PER" ;;
    handoff-link)
      other_session; ln -sf "$FOREIGN" "$H/2026.01.02 00.00.05 handoff-linked.md"
      printf '%s\n' "$H/2026.01.02 00.00.05 handoff-linked.md" > "$PER" ;;
    two-lines) printf '%s\n%s\n' "$OURS" "$OURS" > "$PER" ;;
    blank-line) printf '%s\n\n' "$OURS" > "$PER" ;;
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

# What the SessionStart hook gave the session, the second door besides the reload.
assert_hook() { # $1 = label, $2 = own | newer | none
  local ctx
  ctx=$(jq -r .hookSpecificOutput.additionalContext "$SB/hook.out" 2>&1)
  case "$2" in
    own) assert_eq "$1: the hook names this session's own handoff" "${ctx##*leaves off: }" "$OURS" ;;
    newer) assert_eq "$1: the hook names this session's own handoff" "${ctx##*leaves off: }" "$NEWER" ;;
    none) assert_contains "$1: the hook says there is no handoff" "$ctx" "no handoff is registered for THIS session"
          assert_not_contains "$1: and the hook names no file" "$ctx" "leaves off: " ;;
  esac
  assert_not_contains "$1: another session's path is never given by the hook" "$ctx" "$FOREIGN"
}

assert_reload() { # $1 = label, $2 = own | newer | none; both doors
  local want
  assert_hook "$1" "$2"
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

# The compaction used the pointer up. An edit of the handoff file it names must
# not bring the spent request back to life, or the session gets no /handoff.
setup 20
own_pointer '2 hours ago'; compacted_at '1 hour ago'
: > "$STATE/$SID.compact-request"
printf 'edited after the compaction\n' >> "$OURS"
: > "$STATE/$SID.handoff-request"; touch -d '1 minute ago' "$STATE/$SID.handoff-request"
writes_newer() {
  printf 'ours\n' > "$NEWER"
  bash "$BIN/request-handoff.sh" "$SID" --compact-only --handoff "$NEWER" >/dev/null 2>&1
}
cycle writes_newer
assert_eq "an old handoff file edited after the compaction: /handoff is sent" "$(count_sent /handoff)" 1
assert_reload "an old handoff file edited after the compaction" newer
sandbox_rm

echo "== no request: /handoff is sent, and its turn writes nothing =="
setup 40
compacted_at '3 hours ago'
own_pointer '10 seconds ago'
cycle
assert_eq "own pointer older than /handoff: /handoff was sent" "$(count_sent /handoff)" 1
assert_reload "own pointer older than /handoff" own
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
no_claim_left() { assert_eq "$1: no claimed pointer is left" "$(find "$H" -name '.latest.*.stale.*')" ""; }
no_claim_left "pointer older than the compaction"
sandbox_rm

echo "== a good pointer that lands while a spent one is removed =="
# Stand-ins for mv and rm: the first time the own pointer is about to be removed
# or renamed away, the session's new pointer lands just before.
landing_tools() {
  local t
  printf 'ours\n' > "$NEWER"
  mkdir -p "$SB/tools"
  for t in mv rm; do
    { printf '#!/usr/bin/env bash\nreal=%q mv=%q per=%q newer=%q landed=%q\n' \
        "$(command -v "$t")" "$(command -v mv)" "$PER" "$NEWER" "$SB/landed"
      cat <<'TOOL'
n=$#; [ "${0##*/}" = mv ] && n=$(( $# - 1 ))   # the last word of mv is where it goes
for a in "${@:1:$n}"; do
  if [ "$a" = "$per" ] && [ ! -e "$landed" ]; then
    : > "$landed"
    printf '%s\n' "$newer" > "$per.tmp.0" && "$mv" -f "$per.tmp.0" "$per"
  fi
done
exec "$real" "$@"
TOOL
    } > "$SB/tools/$t"
    chmod +x "$SB/tools/$t"
  done
}
setup 40
own_pointer '2 hours ago'
compacted_at '1 hour ago'
landing_tools
PATH="$SB/tools:$PATH" cycle
assert_file "lands during the removal: the new pointer did land then" "$SB/landed"
assert_eq "lands during the removal: the new pointer stays" "$(cat "$PER" 2>/dev/null)" "$NEWER"
assert_reload "lands during the removal" newer
assert_not_contains "lands during the removal: no WARN that there is no handoff" "$(LOGF)" "WARN no handoff of its own"
no_claim_left "lands during the removal"
sandbox_rm
# Two land: a good one just before the claim, a newer one before it is put back.
setup 40
own_pointer '2 hours ago'
compacted_at '1 hour ago'
# shellcheck disable=SC1091,SC2317,SC2329  # mv is called by the sourced lib
( . "$BIN/request-lib.sh"
  mv() {
    case "$1" in -f) printf '%s\n' "$OURS" > "$PER" ;; -n) printf 'ours\n' > "$NEWER"; printf '%s\n' "$NEWER" > "$PER" ;; esac
    command mv "$@"
  }
  drop_spent_pointer "$STATE" "$H" "$SID" ); rc=$?
assert_eq "a newer one lands before the claimed one is put back: the newer one stays" "$(cat "$PER")|$rc" "$NEWER|1"
no_claim_left "a newer one lands before the claimed one is put back"
sandbox_rm

echo "== something in the pointer's place that is no file =="
setup 40
mkdir "$PER"; printf 'kept\n' > "$PER/inside"
cycle
assert_reload "a folder in the pointer's place" none
assert_eq "a folder in the pointer's place: it stays where it is" "$(cat "$PER/inside" 2>/dev/null)" kept
no_claim_left "a folder in the pointer's place"
assert_eq "a folder in the pointer's place: one line in the log, and it says so" \
  "$(LOGF | grep 'no handoff of its own' | sed 's/^.*\] //')" \
  "WARN no handoff of its own: .latest.$SID is not a plain file — left where it is"
sandbox_rm
# shellcheck disable=SC1091
for kind in fifo link-to-folder; do
  setup 40
  case "$kind" in fifo) mkfifo "$PER" ;; link-to-folder) mkdir "$SB/dir"; ln -s "$SB/dir" "$PER" ;; esac
  ( . "$BIN/request-lib.sh"; drop_spent_pointer "$STATE" "$H" "$SID" ); rc=$?
  left=$(find "$H" -name ".latest.$SID" | wc -l)
  case "$kind" in
    fifo) assert_eq "a fifo: left where it is, status 2" "$left|$rc" "1|2" ;;
    link-to-folder) assert_eq "a link to a folder: the link is dropped, status 0" "$left|$rc" "0|0"
                    assert_eq "a link to a folder: the folder stays" "$(find "$SB/dir" -type d)" "$SB/dir" ;;
  esac
  no_claim_left "$kind"
  sandbox_rm
done

echo "== a normal cycle: /handoff writes a new own pointer =="
setup 40
own_pointer '2 hours ago'
compacted_at '1 hour ago'
cycle writes_newer
assert_reload "normal cycle" newer
assert_contains "normal cycle: completed" "$(LOGF)" "CYCLE COMPLETE (threshold, dry=0)"
sandbox_rm

echo "== a pointer in an odd form counts as none =="
for form in link hard-link handoff-link two-lines relative missing; do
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

echo "== the SessionStart hook by itself =="
run_hook() { # $1 = what the harness writes to the hook; sets rc
  ( cd "$AUTODEV_HOME" && printf '%s' "$1" | bash "$BIN/sessionstart-compact.sh" > "$SB/hook.out" 2>/dev/null ); rc=$?
}
setup 40
own_pointer now
run_hook "{\"session_id\":\"$SID\"}"
assert_hook "a good pointer, at the hook" own
rm -f "$BIN/request-lib.sh"
run_hook "{\"session_id\":\"$SID\"}"
assert_eq "no request-lib.sh, at the hook: exit 0" "$rc" 0
assert_hook "no request-lib.sh, at the hook" none
sandbox_rm
# A compaction has used the pointer up when it is newer than the pointer. The hook
# judges that before it writes its own stamp, and leaves the pointer in place.
record() { cat "$STATE/$SID.compact-handoff" 2>&1; }
hook_after() { # $1 = when the pointer was written, $2 = when the last compaction was
  touch -d "$1" "$PER"; compacted_at "$2"
  run_hook "{\"session_id\":\"$SID\"}"
}
assert_hook_closed() { # $1 = label
  assert_hook "$1, at the hook" none
  assert_not_contains "$1, at the hook: no path of a handoff in the text" \
    "$(jq -r .hookSpecificOutput.additionalContext "$SB/hook.out")" "$H/"
  assert_eq "$1, at the hook: the record is one empty line" "$(record; wc -l < "$STATE/$SID.compact-handoff")" $'\n1'
  assert_file "$1, at the hook: the hook does not remove the pointer" "$PER"
}
setup 40
own_pointer now
hook_after '2 hours ago' '1 hour ago'
assert_hook_closed "used up, own handoff"
sandbox_rm
setup 40
other_session; printf '%s\n' "$FOREIGN" > "$PER"
hook_after '2 hours ago' '1 hour ago'
assert_hook_closed "used up, another session's handoff"
sandbox_rm
setup 40
own_pointer '2 hours ago'
printf 'edited after the compaction\n' >> "$OURS"
hook_after '2 hours ago' '1 hour ago'
assert_hook_closed "used up, the handoff edited later"
sandbox_rm
setup 40
own_pointer now
hook_after '10 seconds ago' '1 hour ago'
assert_hook "newer than the last compaction, at the hook" own
assert_eq "newer than the last compaction, at the hook: recorded" "$(record)" "$OURS"
# The second run for one compaction finds the stamp of the first.
run_hook "{\"session_id\":\"$SID\"}"
assert_hook_closed "a second run for the same compaction"
sandbox_rm
setup 40
own_pointer now
hook_after '2026-01-03 00:00:00' '2026-01-03 00:00:00'
assert_hook "as old as the last compaction, at the hook" own
sandbox_rm

# An odd id could name a state file outside the state folder, or one of another
# session. Each has a pointer that would stand, where the id can form its name.
files_now() { find "$SB" \( -type f -o -type l \) ! -name hook.out | sort; }
for id in '' '../x' 'a/b' 'a..b' '..' '.'; do
  setup 40
  mkdir -p "$STATE/a" "$(dirname "$H/.latest.$id")"
  printf '%s\n' "$OURS" > "$H/.latest.$id"
  before=$(files_now)
  run_hook "{\"session_id\":\"$id\"}"
  assert_eq "id [$id], at the hook: exit 0" "$rc" 0
  assert_hook "id [$id], at the hook" none
  assert_eq "id [$id], at the hook: no file is written" "$(files_now)" "$before"
  sandbox_rm
done
setup 40
printf '%s\n' "$OURS" > "$H/.latest.."
before=$(files_now)
run_hook '{"transcript_path":"/somewhere/..jsonl"}'
assert_hook "an odd id from the transcript path, at the hook" none
assert_eq "an odd id from the transcript path, at the hook: no file is written" "$(files_now)" "$before"
sandbox_rm

for form in link hard-link handoff-link two-lines blank-line relative missing; do
  setup 40
  odd_pointer "$form"
  run_hook "{\"session_id\":\"$SID\"}"
  assert_eq "$form, at the hook: exit 0" "$rc" 0
  assert_hook "$form, at the hook" none
  assert_eq "$form, at the hook: the record says that no handoff was given" \
    "$(cat "$STATE/$SID.compact-handoff")" ""
  sandbox_rm
done
setup 40
for input in '' 'no json' '[]' '{"session_id":7}' '{"session_id":"../x"}'; do
  run_hook "$input"
  assert_eq "input [$input], at the hook: exit 0" "$rc" 0
  assert_hook "input [$input], at the hook" none
done
sandbox_rm

echo "== pointer_handoff, the one reader =="
setup 40
# shellcheck disable=SC1091
. "$BIN/request-lib.sh"
own_pointer now
assert_eq "one absolute path: printed" "$(pointer_handoff "$PER")" "$OURS"
printf '%s' "$OURS" > "$PER"
assert_eq "no newline at the end: printed" "$(pointer_handoff "$PER")" "$OURS"
for form in link hard-link handoff-link two-lines blank-line relative missing; do
  odd_pointer "$form"
  got=$(cd "$AUTODEV_HOME" && pointer_handoff "$PER"); rc=$?
  assert_eq "$form: nothing printed, status 1" "$got|$rc" "|1"
done
# Only the last part of the handoff's path counts.
rm -f "$PER"; ln -s "$H" "$SB/linked-folder"
printf '%s\n' "$SB/linked-folder/${OURS##*/}" > "$PER"
assert_eq "a link higher up in the path: printed" "$(pointer_handoff "$PER")" "$SB/linked-folder/${OURS##*/}"
# stat counts the links in two forms, -c (Linux) and -f (macOS).
own_pointer now
# shellcheck disable=SC2317,SC2329  # stat is called by the sourced lib
stat_as() { # $1 = links that the macOS form reports, or none when neither form answers
  # Not named links: the reader has a local of that name, which stat() would see.
  local reported=$1
  ( stat() { [ "$1 $2" = "-f %l" ] && [ "$reported" != none ] && printf '%s\n' "$reported"; }
    pointer_handoff "$PER" )
}
assert_eq "one link by the macOS form of stat: printed" "$(stat_as 1)" "$OURS"
got=$(stat_as 2); assert_eq "two links by the macOS form of stat: status 1" "$got|$?" "|1"
got=$(stat_as none); assert_eq "no form of stat answers: status 1" "$got|$?" "|1"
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
