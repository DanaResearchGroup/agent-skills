---
name: handoff
description: Compact the current conversation into a handoff document for another agent to pick up.
argument-hint: "What will the next session be used for?"
---

Write or load a handoff document so a fresh agent can continue the work after compaction.
`AUTODEV_HOME` defaults to `~/agents`; every `agents` path below honors it.

## Load

If the user asks `/handoff load` (Claude Code) or `$handoff load` (Codex), resolve this session's
identity exactly as the writer does: `${CLAUDE_CODE_SESSION_ID}` for Claude Code, or
`${CODEX_SESSION_ID:-${CODEX_THREAD_ID:-}}` for Codex. Read
`${AUTODEV_HOME:-$HOME/agents}/handoffs/.latest.<resolved-session-id>`, then read and present that
handoff document. Do not infer a Codex identity from a scratchpad path.

If that pointer is missing, never list `${AUTODEV_HOME:-$HOME/agents}/handoffs/`, and never fall
back to its `.latest` or its newest file: the folder is machine-wide and holds other sessions'
documents. Instead:

1. If this session manages a repository, look in that repository's own files for its newest handoff
   line. If one names a handoff, read and present that document.
2. Otherwise, ask the user for the path of the handoff, then read and present it.

## Write

1. **Context % first.** Before anything else, print the context % to the user; never estimate it:

   ```bash
   sid="${CLAUDE_CODE_SESSION_ID:-${CODEX_SESSION_ID:-${CODEX_THREAD_ID:-}}}"
   pct=$(sed -n 's/^pct=\([0-9.]*\).*/\1/p' "${AUTODEV_HOME:-$HOME/agents}/state/$sid.ctx" 2>/dev/null)
   [ -n "$sid" ] && [ -n "$pct" ] && echo "Context at ${pct}% — writing handoff." || echo "Context: unknown (no .ctx reading)"
   ```

   Keep `$pct` (or "unknown") for the document header.
2. **Read** `references/write-workflow.md` now, and run its one-time migration of old
   handoffs. Read it before step 4: once the request is filed, the handoff gate can deny it.
3. **Write the document** to `${AUTODEV_HOME:-$HOME/agents}/handoffs/` (create it; never the
   workspace or the OS temp dir), named `$(date +"%Y.%m.%d %H.%M.%S")
   handoff-<short-kebab-topic>.md`. The first line under the title is `Context at handoff: <n>%`.
   Every handoff MUST contain these sections, in this order: Broad context, Standing items, Next
   phases / steps, Recommendation, Insights from this session, Suggested skills. Read
   `references/sections.md` first: what each holds, and the rules on duplication, redaction and
   arguments.
4. **Pointer and request.** Run the block in `references/write-workflow.md` that calls
   `request-handoff.sh --compact-only --handoff "$hf"`: it records this session's own pointer and
   files the request. Pass `--handoff` always: without it the helper files no marker.
5. **ALWAYS print the handoff's absolute path to the user — every time, no exceptions** — the
   full expanded `$hf`, with the context % from step 1, never a fresh estimate.
6. **VERIFY the trigger exists — do not assume the script filed one:**

   ```bash
   sid="${CLAUDE_CODE_SESSION_ID:-${CODEX_SESSION_ID:-${CODEX_THREAD_ID:-}}}"
   ls -la "${AUTODEV_HOME:-$HOME/agents}/state/$sid".{compact-request,handoff-request} 2>/dev/null
   ls -la "${AUTODEV_HOME:-$HOME/agents}/handoffs/.latest.$sid" 2>/dev/null   # the reload pointer
   cat "${AUTODEV_HOME:-$HOME/agents}/state/$sid.ctx" 2>/dev/null             # authoritative pct — never guess it
   ```

   - A marker exists: the cycle will run. Go to step 7.
   - No marker, but the script said it was mid-cycle: say so; the in-flight cycle compacts.
   - No marker and no mid-cycle: retry the script. If it still files nothing, tell the user
     plainly that automation is not attached and ask them to run `/compact`. Never end the turn
     silently here.
   - `.latest.$sid` is missing: re-run the `--handoff` command so the pointer exists.
7. **Emit** this block, then end the turn. You cannot run `/compact` yourself; only the user or
   the state-verified watcher can.

   ```text
   Handoff written: <absolute path — the full expanded $hf, always, no exceptions>
   Context at handoff: <pct>% (or "unknown" when no .ctx reading exists)
   This session's reload pointer recorded, compact-request filed.

   • End the turn only when the marker and this session's registered pane were verified above. The
     watcher will run /compact and reload at the next idle Stop; the marker is what makes this fire
     below the 35% threshold. It cannot act while a background agent or turn is still running because
     input would be queued. "Do nothing" is correct only because the state was verified.
   • Claude Code also shows the 🔴 AUTO-HANDOFF badge when attached. Codex uses its native status
     line and has no custom badge, so its marker, `.ctx`, `.runtime`, and registered pane files are
     the authority. If the required state is absent, run /compact yourself now.

   Reload contract: after compaction, the next agent turn is handed THIS session's handoff to read,
   via the SessionStart hook reading ${AUTODEV_HOME:-$HOME/agents}/handoffs/.latest.<resolved-session-id> (using
   CLAUDE_CODE_SESSION_ID, or CODEX_SESSION_ID with CODEX_THREAD_ID as its fallback). If that pointer
   is missing the reload fails closed on purpose — it will never hand you the shared ${AUTODEV_HOME:-$HOME/agents}/handoffs/.latest,
   because that file is machine-wide and would resume another session's mission.
   ```
