---
name: spar
description: Use when you want adversarial "try to break this" feedback from Codex on the current code, plan, or decision, want a persistent per-project sparring record, or are mid-decision and want a second opinion before committing to an approach.
argument-hint: "What should Codex challenge? (or a round number to review)"
---

Run an adversarial Codex sparring round and persist the exchange under
`~/agents/adversarial/{slug}/`. Use this skill as an inline Codex wrapper, not as a manual
two-terminal file drop: Claude Code composes the question, invokes `codex exec`, writes the
answer, updates the log, and presents Codex's findings verbatim.

## Subcommands

- `/spar <topic>`: start a new round (steps 1-7 below).
- `/spar review [round-N]`: re-read the latest answer, or the requested round answer.
- `/spar log`: show `sparring-log.md`.
- `/spar reset`: archive `.session-id` so the next round starts a fresh Codex session (a hard
  reset — no handoff summary).

## Steps

The commands live in `references/`. At each step, read the named file and run its blocks as
written; the files also hold the reasons and the edge cases.

1. **Setup** — `references/setup.md`. Clear the ambient git environment, compute `SLUG`,
   `REPO_ROOT` and `STORE`, then source the Codex auth probe and call `_skill_codex_auth_probe`.
   If it prints `AUTH_FAILED` or exits non-zero, stop and tell the user:
   `No Codex authentication found. Run codex login or set $CODEX_API_KEY / $OPENAI_API_KEY, then re-run /spar.`
2. **Lock, then bind** — same file. Take the per-project `.lock` before you compute round
   numbers or touch `.project`, `.session-id`, round files or `sparring-log.md`. Bind inside the
   lock with `spar-binding.sh`, keeping its exit code. Bind to the repository, never to the
   worktree. Exit 1 (Refused): use a different slug; never answer it with `/spar reset`, which
   discards the arc's memory. A `NOTICE` (Adopted): if the arc is not this repository's, stop
   before the round runs. Exit 3: the checkout cannot be resolved; stop. Done when the binding
   printed `repo_id=`.
3. **Context check** — `references/auto-handoff.md`, right after the lock, for a substantive
   round only. At 35% Codex context or more, the outgoing session writes a handoff and the store
   rotates to a fresh session (`PENDING_HANDOFF=1`). If it cannot measure, or the summary fails,
   keep the current session. The same file covers model choice (`SPAR_TIER=hard`).
4. **Compose** — `references/invoke.md`, Compose The Question. Write the next
   `round-N-question.md` through a temp file and `mv`. Embed its content in the prompt: Codex
   cannot read the store.
5. **Invoke** — same file, Invoke Codex. Always prepend the boundary text, then the persona text.
   When `PENDING_HANDOFF=1`, the first-round prompt MUST be prefixed with the grounding prime and
   the predecessor handoff. No `.session-id`: run the first-round command; else the resume
   command. On a non-zero exit (124 is the 10-minute timeout), report it with the first stderr
   lines, and do not update `.session-id`, the answer file, or `sparring-log.md`. If a resume
   fails because the session is invalid, follow that file's recovery and tell the user that
   Codex memory was reset.
6. **Record** — `references/record.md`. Still holding the lock, append one line to
   `sparring-log.md`, plus an `AUTO-HANDOFF` line if step 3 rotated. Write the verdict from
   Codex's answer, not before reading it. Then present:

   ```text
   CODEX SAYS (/spar round-N):
   ------------------------------------------------------------
   <answer file content verbatim>
   ------------------------------------------------------------
   Recommendation: <one sentence engaging one specific Codex finding>
   ```
7. **Capture** — same file. Log each finding you verified against the code that generalises past
   this diff with `skill-learnings-log`. Skip what Codex got wrong.

At or above 35% Claude Code context, suggest `/handoff` at the next natural checkpoint:
`$STORE/.session-id` persists, so a fresh session resumes the same Codex arc.
