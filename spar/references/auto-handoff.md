# spar: model selection and Codex context auto-handoff

Read at step 3 of [`../SKILL.md`](../SKILL.md). **Invoke Codex** is in [`invoke.md`](invoke.md).

## Model selection

All Codex calls below use `~/.claude/skills/spar/bin/spar-codex.sh`. When the optional
`~/.claude/skills/model-ladder/bin/ladder.py` resolver is installed, the helper uses the model
and reasoning effort from `resolve review`. Set `SPAR_TIER=hard` in the calling shell (for
example, `export SPAR_TIER=hard`) for a stronger adversarial review of work written by a
top-tier model. The setting applies to fresh rounds, resumed rounds, and handoff summaries.
If the resolver is absent, fails, or returns an unusable result, the helper leaves the model
at Codex's configured default and sets reasoning effort to `high`.

## Codex Context Auto-Handoff

Before composing a **substantive** round (`/spar <topic>` — NOT `reset`, `log`, or `review`),
keep the persistent Codex session from silently saturating. Because the session is resumed every
round, its context window fills monotonically; a saturated session degrades **without warning**
exactly when the late, highest-stakes reviews run. When the session crosses **35% fill**, have
the outgoing session write its own successor handoff, then rotate to a fresh session seeded with
it. This is automatic and self-contained — the user does not ask for it.

Run this right after taking the lock:

```bash
THRESHOLD=35                       # Codex context %; at/above this, rotate to a fresh session.
HANDOFF_FILE="$STORE/.handoff.md"
PENDING_HANDOFF=0
PYTHON_CMD=$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)

if [ -f "$STORE/.session-id" ] && [ -n "$PYTHON_CMD" ]; then
  OLD_SID=$(cat "$STORE/.session-id")
  # Fresh, per-session fill % straight from THIS session's rollout via the script's stdout
  # (not the shared global status-line file). Fail open: empty/non-numeric PCT -> skip.
  PCT=$("$HOME/.claude/skills/autodev/bin/codex-spar-ctx.sh" "$OLD_SID" "$SLUG" 2>/dev/null | sed -n 's/^pct=//p' | tail -1)
  if [ -n "$PCT" ] && awk "BEGIN{exit !($PCT+0 >= $THRESHOLD)}" 2>/dev/null; then
    echo "Codex context ${PCT}% >= ${THRESHOLD}% -- handing off to a fresh session."
    HANDOFF_PROMPT='You are about to be replaced by a successor Codex reviewer that will have ZERO memory of this conversation. Write a concise handoff, in your own words, that is the ONLY thing that carries over. Use these sections:

## Broad context
What this sparring arc is reviewing and the current state of the work (branch, what has been built).

## Standing items (open findings)
Every open or unresolved finding, each with its current state made explicit.

## Standing verdicts
Positions you have taken and the reason for each, so the successor does not relitigate them.

## Settled decisions
What is now treated as decided and must not be reopened.

## Must re-check
What the successor should independently re-verify against the real code.

## Insights
Non-obvious things learned: inverted premises, false positives, dead ends not worth re-treading.

Be specific and terse. Reference files by path; the successor can read the code itself.'
    HTMPERR=$(mktemp "${TMPDIR:-/tmp}/spar-handoff-err-XXXXXX.txt")
    HRUN=$(mktemp "${TMPDIR:-/tmp}/spar-handoff-out-XXXXXX.txt")
    # Uses the SAME JSON-stream parser as "Invoke Codex" below.
    (cd "$REPO_ROOT" && timeout 600 ~/.claude/skills/spar/bin/spar-codex.sh resume "$OLD_SID" "$HANDOFF_PROMPT" --skip-git-repo-check -c 'sandbox_mode="read-only"' --json < /dev/null 2>"$HTMPERR") \
      | PYTHONUNBUFFERED=1 "$PYTHON_CMD" -u -c '<same parser as Invoke Codex>' | tee "$HRUN"
    HEXIT=${PIPESTATUS[0]}
    sed '/^SESSION_ID:/d' "$HRUN" > "$HANDOFF_FILE.tmp"
    if [ "$HEXIT" = 0 ] && [ -s "$HANDOFF_FILE.tmp" ]; then
      mv "$HANDOFF_FILE.tmp" "$HANDOFF_FILE"
      cp "$HANDOFF_FILE" "$STORE/$(date +"%Y.%m.%d %H.%M.%S") codex-handoff.md" 2>/dev/null || true
      mv "$STORE/.session-id" "$STORE/.session-id.$(date +%Y%m%d-%H%M%S).archived"
      PENDING_HANDOFF=1
    else
      rm -f "$HANDOFF_FILE.tmp"
      echo "[auto-handoff] summary turn failed (exit $HEXIT) -- keeping the current session; retrying next round."
    fi
  fi
fi
```

Failure is safe by construction:

- **Can't measure** (`PCT` empty, no rollout, no Python): skip the rotation, spar the old session
  normally.
- **Summary turn fails or returns empty**: do NOT archive `.session-id` — keep the working session
  and retry next round. Losing a healthy session with no handoff is worse than one round over
  threshold.
- After a successful rotation `.session-id` is gone, so **Invoke Codex** naturally takes the
  first-round path and captures a new session id. A freshly reseeded session measures low, so there
  is no rotation loop.

Manual `/spar reset` remains a **hard** reset (no summary) for a deliberate clean slate; only this
automatic path writes a handoff.

**Reseed the fresh session.** When `PENDING_HANDOFF=1`, the first-round `PROMPT` you compose in
**Invoke Codex** MUST be prefixed, in order, with:

1. the grounding prime — *"Before answering, load and read the actual code in this repository, and
   review the feature branch: determine the current branch and its base, run
   `git diff <base>...HEAD`, and read the changed files. Base your critique on what the code
   actually does."*
2. a predecessor-handoff block — the line `Handoff from your predecessor (previous Codex session,
   now retired):` followed by the full contents of `$HANDOFF_FILE`.

The actual round question then follows as usual. This re-grounds the fresh session and carries
Codex's own open threads forward without relying on any file the sandbox cannot reach.
