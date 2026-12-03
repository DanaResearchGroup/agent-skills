#!/usr/bin/env bash
# Two seats on one machine (factory-machine/bin/seat): each runs Claude Code with
# its own CLAUDE_CONFIG_DIR. A handoff cycle, the Stop and SessionStart hooks and
# the status line in seat A must write nothing under seat B or the default
# config home. Shared state under AUTODEV_HOME stays shared, keyed by session id.
#
# A probe executable stands in every config home's skills/bin/skill-slug (the
# one program the status line runs out of a config home). It records which home
# it ran from by writing a marker INTO that home, so "ran from the wrong seat"
# shows up as "wrote under the wrong seat".
. "$(dirname "$0")/lib.sh"

SID=11111111-2222-3333-4444-555555555555
export AUTODEV_SETTLE=0 AUTODEV_POLL=0.01 AUTODEV_PRECHECK=0
export AUTODEV_WAIT_IDLE=1 AUTODEV_WAIT_COMPACT=1 AUTODEV_NO_WATCHERS=1

sandbox_new
stub_mux
export HOME="$SB/home"
SEAT_A="$SB/seats/seatA"
SEAT_B="$SB/seats/seatB"
for h in "$HOME/.claude" "$SEAT_A" "$SEAT_B"; do
  mkdir -p "$h/skills/bin" "$h/projects/p"
  printf '{}\n' > "$h/settings.json"
  # The probe prints no slug, so the status line falls back to the git name.
  printf '#!/usr/bin/env bash\n: > "%s/skill-slug-ran"\n' "$h" > "$h/skills/bin/skill-slug"
  chmod +x "$h/skills/bin/skill-slug"
done
export CLAUDE_CONFIG_DIR="$SEAT_A"
TPATH="$SEAT_A/projects/p/$SID.jsonl"
transcript_aged "$TPATH" 5
WORK="$SB/work"; mkdir -p "$WORK"

session_new "$SID" 50 w1:p1
export MUX_LIVE_PANES=w1:p1
arm

# Every file under the two homes that must stay untouched: path, size, mtime.
snapshot(){ find "$HOME/.claude" "$SEAT_B" -printf '%p %s %T@\n' 2>/dev/null | sort; }
before=$(snapshot)

bash "$BIN/request-handoff.sh" "$SID" --reason isolation >/dev/null 2>&1
assert_file "handoff request filed in the shared state" "$STATE/$SID.handoff-request"
hook_json(){ jq -nc --arg sid "$SID" --arg t "$TPATH" --arg d "$WORK" --arg ev "$1" \
  '{session_id:$sid,transcript_path:$t,cwd:$d,hook_event_name:$ev,stop_hook_active:false,
    model:{display_name:"Opus"},context_window:{used_percentage:50,total_input_tokens:1000},
    workspace:{current_dir:$d}}'; }
hook_json Stop | bash "$BIN/cc-stop-hook.sh" >/dev/null 2>&1
bash "$BIN/auto-handoff-watch.sh" "$SID" >/dev/null 2>&1
assert_contains "the watcher drove the handoff cycle" "$(cat "$SB/sent.log")" "/handoff"
hook_json SessionStart | bash "$BIN/cc-sessionstart-compact.sh" >/dev/null 2>&1
line=$(hook_json Status | bash "$BIN/cc-statusline.sh" 2>/dev/null)
assert_contains "status line rendered" "$line" "Opus"

assert_file "status line ran seat A's own skills checkout" "$SEAT_A/skill-slug-ran"
assert_no_file "status line did not run seat B's skills checkout" "$SEAT_B/skill-slug-ran"
assert_no_file "status line did not run the default home's skills checkout" "$HOME/.claude/skill-slug-ran"
after=$(snapshot)
assert_eq "nothing written under seat B or the default config home" "$after" "$before"
assert_file "the status line wrote the shared state, keyed by session id" "$STATE/$SID.ctx"

# The default stays the default: without CLAUDE_CONFIG_DIR the status line runs
# the default home's checkout, as it did before seats existed.
unset CLAUDE_CONFIG_DIR
hook_json Status | bash "$BIN/cc-statusline.sh" >/dev/null 2>&1
assert_file "no CLAUDE_CONFIG_DIR: the default home's checkout runs" "$HOME/.claude/skill-slug-ran"

sandbox_rm
finish
