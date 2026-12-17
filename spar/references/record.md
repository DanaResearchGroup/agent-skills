# spar: record the round and capture what it taught

Read at steps 6 and 7 of [`../SKILL.md`](../SKILL.md).

## Record The Round

Keep both files. The question/answer pair is the audit trail.

Append one line atomically to `sparring-log.md` while still holding the lock:

```markdown
- YYYY.MM.DD HH.MM.SS | round-N | <topic> | <one-line verdict> | Q: <question path> | A: <answer path>
```

Use Codex's answer to write the one-line verdict; do not invent a verdict before reading it.

If an auto-handoff fired this round (`PENDING_HANDOFF=1`), also append a line recording the
rotation, so the sparring log shows where Codex's memory was rolled over:

```markdown
- YYYY.MM.DD HH.MM.SS | round-N | AUTO-HANDOFF | Codex ctx <pct>% -> fresh session | predecessor summary: <path to archived codex-handoff.md>
```

Present the answer in the `CODEX SAYS` frame in [`../SKILL.md`](../SKILL.md), step 6.

## Capture what the round taught

A confirmed finding is the cheapest learning available: an outside model just showed you something
your own reading missed. Once you have verified it against the code — verified, not merely
received — log it.

```bash
~/.claude/skills/bin/skill-learnings-log '{"type":"pitfall","key":"<kebab-slug>","insight":"<the defect class, and what made it invisible>","confidence":8,"source":"cross-model"}'
```

Log what generalises past this diff, above all a finding that **inverted a premise you held** —
that class is the likeliest to repeat, because the belief that produced it is still yours. Skip
what Codex got wrong, and skip findings that only describe this change. One call per learning,
never a reason to delay the report. Rules: [`COMPOUNDING.md`](../../COMPOUNDING.md).

If Claude Code context is around or above 35%, proactively suggest `/handoff` at the next natural
checkpoint. Note that `$STORE/.session-id` persists on disk, so a compacted or fresh Claude Code
session can resume the same Codex sparring session.
