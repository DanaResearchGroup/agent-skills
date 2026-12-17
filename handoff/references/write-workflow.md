# handoff: the Write Workflow in full

Read before step 4 of [`../SKILL.md`](../SKILL.md): once the compact-request is filed, the handoff
gate can deny reading this file. It holds the reasons behind each command, the migration loop,
and each verify outcome.

## Where handoffs live

`AUTODEV_HOME` defaults to `~/agents`; every `agents` path below honors it.

Save handoffs into `${AUTODEV_HOME:-$HOME/agents}/handoffs/` - not the current workspace and not the
OS temp directory. Create the directory if it does not already exist. Name new files: `$(date
+"%Y.%m.%d %H.%M.%S") handoff-<short-kebab-topic>.md`.

Files in `${AUTODEV_HOME:-$HOME/agents}/handoffs/` older than one month are auto-pruned by an
external monthly cron job. If the cron still targets `$HOME/handoffs/`, update it outside this
skill.

## Write Workflow

First, before anything else, print the context % to the user. This is the first visible output of
the handoff turn, and it runs for manual and watcher-triggered handoffs alike. Resolve the session
id as elsewhere in this file and read the reading the statusline (Claude Code) or Stop hook (Codex)
wrote; never estimate it:

The commands are in [`../SKILL.md`](../SKILL.md), step 1.

Show that line to the user as text, then continue. Keep `$pct` (or "unknown") for the document
header.

Before writing, migrate old handoffs once if needed. Preserve the `~/agents/` timestamp naming
convention by prefixing each migrated file with its original modification time:

```bash
mkdir -p "${AUTODEV_HOME:-$HOME/agents}/handoffs"
for f in "$HOME"/handoffs/*.md; do
  [ -e "$f" ] || continue
  epoch=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f")
  ts=$(date -d "@$epoch" +"%Y.%m.%d %H.%M.%S" 2>/dev/null || date -r "$epoch" +"%Y.%m.%d %H.%M.%S")
  base=$(basename "$f")
  mv "$f" "${AUTODEV_HOME:-$HOME/agents}/handoffs/$ts $base"
done
```

When composing **Standing items**, cross-reference by path:

- latest sparring artifacts under `~/agents/adversarial/{slug}/`, including `.session-id`,
  `sparring-log.md`, and the latest round Q/A if present;

After writing the handoff, update the deterministic reload pointer, then file a
compact-request so the auto-handoff watcher (if installed) finishes the cycle:

```bash
hf="<full handoff path>"

# .latest is a SHARED, machine-wide, last-writer-wins pointer. It is for humans
# ("what handed off most recently on this box"), and it is NOT what your session
# reloads from — with several sessions running concurrently, whoever writes last
# wins and everyone else would resume the wrong mission.
tmp="${AUTODEV_HOME:-$HOME/agents}/handoffs/.latest.tmp"
printf '%s\n' "$hf" > "$tmp" && mv "$tmp" "${AUTODEV_HOME:-$HOME/agents}/handoffs/.latest"

# This is the one that matters. --handoff records the PER-SESSION reload pointer
# (.latest.<sid>) naming the file you just wrote, which is the only thing the
# watcher and the SessionStart hook will read back after compaction. Pass it
# ALWAYS: without it the helper refuses (no marker) unless .latest.<sid> already
# names an existing handoff. It never copies the shared .latest.
#
# It also files the compact-request that makes the watcher run /compact + reload
# even below the 35% threshold. No-op when autodev is not installed; defers on
# its own when the watcher is already mid-cycle.
rh=""
for root in "$HOME/.agents/skills" "$HOME/.claude/skills" "$HOME/.codex/skills"; do
  [ -x "$root/autodev/bin/request-handoff.sh" ] && { rh="$root/autodev/bin/request-handoff.sh"; break; }
done
[ -x "$rh" ] && bash "$rh" --compact-only --handoff "$hf" 2>/dev/null || true
```

**ALWAYS print the handoff's absolute path to the user — every time, no exceptions.** The full
expanded path exactly as `$hf` holds it: not `${AUTODEV_HOME:-$HOME/agents}/handoffs/…`, not a bare
filename, not "the handoff file". The user has to open, move, or hand that file to another session,
and a path they must reconstruct is a path they cannot click. This holds when the write was routine,
when a tool call already showed the filename, and when nothing else in the turn is worth saying.
Print the context % alongside it using the same `$pct` reading from the first step, never a fresh
estimate.

**Then VERIFY the trigger exists — do not assume the script filed one.** `request-handoff.sh`
legitimately declines to file when the watcher is already mid-cycle, and it is a silent no-op
when autodev is not installed. Running it is therefore not proof that anything will happen:

The commands are in [`../SKILL.md`](../SKILL.md), step 6.

Resolve as follows:

- **A marker file exists** → the cycle will run. Emit the block below and end the turn.
- **No marker, but the script said it was already mid-cycle** → fine, the in-flight cycle will
  compact. This is the *normal* outcome when the watcher itself invoked the handoff skill you are
  answering: its cycle lock is live for the whole turn. Say so explicitly in your message so the
  user can see why nothing was filed, and check `.latest.$sid` below — the pointer is recorded even
  on this path, so if it is missing something else is wrong.
- **No marker and no mid-cycle** → retry the script; if it still files nothing, tell the user
  plainly that automation is not attached and ask them to run `/compact`. Never end the turn
  silently here.
- **`.latest.$sid` is missing** → the reload after compaction will deliberately fail closed
  (you will be told to re-orient from your own transcript rather than handed a handoff). Re-run
  the `--handoff` command above so the pointer exists.

The pct threshold does not fire on its own from an idle session: the Stop-hook watcher evaluates
once per turn end, and an idle session's pct never rises. `auto-handoff-sweep.sh` (systemd timer,
every few minutes) is the safety net that re-evaluates parked sessions — but it is a backstop, not
a substitute for filing and verifying the marker. Do both.

Then emit this explicit instruction block:

The block is in [`../SKILL.md`](../SKILL.md), step 7, which keeps it so that it stays readable
once the request is filed.

The agent cannot self-trigger the interactive `/compact` command — only the user or the
state-verified watcher can. On Codex, the watcher confirms the command only when the pane visibly
contains an explicit compact/summarize confirmation prompt.
