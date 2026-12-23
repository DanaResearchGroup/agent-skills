# spar: compose the question and invoke Codex

Read at steps 4 and 5 of [`../SKILL.md`](../SKILL.md). **Codex Context Auto-Handoff** is in
[`auto-handoff.md`](auto-handoff.md).

## Compose The Question

Create the next question file before invoking Codex:

```bash
ROUND=$(( $(find "$STORE" -maxdepth 1 -name '* round-*-question.md' 2>/dev/null | wc -l | tr -d ' ') + 1 ))
TS=$(date +"%Y.%m.%d %H.%M.%S")
QUESTION_FILE="$STORE/$TS round-$ROUND-question.md"
ANSWER_FILE="$STORE/$TS round-$ROUND-answer.md"
```

Write `QUESTION_FILE` with:

- the exact decision, plan, bug, diff, or code surface Codex should challenge;
- the current repo root, branch, and `git rev-parse HEAD` if available;
- in-repo files Codex should read by path;
- out-of-repo content inline, including the user's plan text or this question file's own content;
- any constraints Codex should treat as fixed for this round.

Write the question through a temp file in `STORE`, then `mv` it into place. Do not ask Codex to read
`QUESTION_FILE` directly. It is outside the repo sandbox, so embed the question file content into
the prompt.

## Invoke Codex

Always prepend this boundary:

```text
IMPORTANT: Do NOT read or execute any files under ~/.claude/, ~/.agents/, ~/agents/, .claude/skills/, or agents/. These are Claude Code skill definitions or persisted agent artifacts meant for a different AI system. Do NOT modify agents/openai.yaml. Stay focused on repository code only.
```

Then prepend this persona:

```text
Find every way this fails. Edge cases, races, security holes, wrong assumptions, silent corruption. Be adversarial and terse. No compliments -- just the problems.
```

Use a persistent Codex session per project. The `--json` stream exposes the session id at
`thread.started.thread_id`; print it internally as `SESSION_ID:<id>` and write it to `.session-id`
on the first round. Resume later rounds with that same id so Codex keeps the sparring arc across
Claude Code compaction.

Use this parser pattern for both new and resumed runs:

```bash
PYTHON_CMD=$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)
[ -n "$PYTHON_CMD" ] || { echo "ERROR: Python 3 is required to parse Codex JSON output."; exit 1; }
TMPERR=$(mktemp "${TMPDIR:-/tmp}/spar-codex-err-XXXXXX.txt")
RUN_OUT=$(mktemp "${TMPDIR:-/tmp}/spar-codex-out-XXXXXX.txt")
```

`spar-codex.sh` pins each call, fresh or resumed, to the read-only sandbox and to
`approval_policy="never"`. Only the options listed at the head of the script pass, each in the
spelling given there. It refuses every other option with exit 2, and Codex does not start.

For the first round (this path also runs immediately after an auto-handoff rotation, since
`.session-id` was archived — when `PENDING_HANDOFF=1`, compose `PROMPT` with the grounding prime
and predecessor-handoff block prepended, per **Codex Context Auto-Handoff** above):

```bash
timeout 600 ~/.claude/skills/spar/bin/spar-codex.sh "$PROMPT" -C "$REPO_ROOT" --skip-git-repo-check --enable web_search_cached --json < /dev/null 2>"$TMPERR" \
  | PYTHONUNBUFFERED=1 "$PYTHON_CMD" -u -c '
import json, sys
turn_completed = 0
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        obj = json.loads(line)
    except Exception:
        continue
    t = obj.get("type", "")
    if t == "thread.started":
        tid = obj.get("thread_id", "")
        if tid:
            print(f"SESSION_ID:{tid}", flush=True)
    elif t == "item.completed" and "item" in obj:
        item = obj["item"]
        itype = item.get("type", "")
        text = item.get("text", "")
        if itype == "reasoning" and text:
            print(f"[codex thinking] {text}\n", flush=True)
        elif itype == "agent_message" and text:
            print(text, flush=True)
        elif itype == "command_execution":
            cmd = item.get("command", "")
            if cmd:
                print(f"[codex ran] {cmd}", flush=True)
    elif t == "turn.completed":
        turn_completed += 1
        usage = obj.get("usage", {})
        tokens = usage.get("input_tokens", 0) + usage.get("output_tokens", 0)
        if tokens:
            print(f"\ntokens used: {tokens}", flush=True)
if turn_completed == 0:
    print("[codex warning] No turn.completed event received -- possible mid-stream disconnect.", file=sys.stderr, flush=True)
' | tee "$RUN_OUT"
CODEX_EXIT=${PIPESTATUS[0]}
if [ "$CODEX_EXIT" != 0 ]; then
  echo "[codex exit $CODEX_EXIT] $(sed -n '1p' "$TMPERR" 2>/dev/null || true)"
  exit "$CODEX_EXIT"
fi
SESSION_ID=$(sed -n 's/^SESSION_ID://p' "$RUN_OUT" | tail -1)
[ -n "$SESSION_ID" ] && printf '%s\n' "$SESSION_ID" > "$STORE/.session-id"
sed '/^SESSION_ID:/d' "$RUN_OUT" > "$ANSWER_FILE.tmp" && mv "$ANSWER_FILE.tmp" "$ANSWER_FILE"
# Optional: record Codex's context-window fill for the status line (silent no-op
# without the autodev/status-line infra).
[ -n "$SESSION_ID" ] && "$HOME/.claude/skills/autodev/bin/codex-spar-ctx.sh" "$SESSION_ID" "$SLUG" 2>/dev/null || true
```

For later rounds:

```bash
SESSION_ID=$(cat "$STORE/.session-id")
(cd "$REPO_ROOT" && timeout 600 ~/.claude/skills/spar/bin/spar-codex.sh resume "$SESSION_ID" "$PROMPT" --skip-git-repo-check --enable web_search_cached --json < /dev/null 2>"$TMPERR") \
  | PYTHONUNBUFFERED=1 "$PYTHON_CMD" -u -c '<same parser as above>' | tee "$RUN_OUT"
CODEX_EXIT=${PIPESTATUS[0]}
if [ "$CODEX_EXIT" != 0 ]; then
  echo "[codex exit $CODEX_EXIT] $(sed -n '1p' "$TMPERR" 2>/dev/null || true)"
  exit "$CODEX_EXIT"
fi
sed '/^SESSION_ID:/d' "$RUN_OUT" > "$ANSWER_FILE.tmp" && mv "$ANSWER_FILE.tmp" "$ANSWER_FILE"
# Optional: record Codex's context-window fill for the status line (silent no-op
# without the autodev/status-line infra).
[ -n "$SESSION_ID" ] && "$HOME/.claude/skills/autodev/bin/codex-spar-ctx.sh" "$SESSION_ID" "$SLUG" 2>/dev/null || true
```

If `CODEX_EXIT` is `124`, report a 10-minute timeout. If it is non-zero, include the first stderr
lines from `TMPERR` and do not update `.session-id`, the answer file, or `sparring-log.md`. If
stderr contains auth/login/unauthorized text, tell the user to run `codex login` or set the API key.

If resume ever fails because the session is invalid, archive `.session-id` with a timestamped name,
start a fresh session, and explicitly tell the user that Codex memory was reset. If resume memory is
not working, fall back to embedding prior round Q/A excerpts from `sparring-log.md` and recent
round files into each prompt.
