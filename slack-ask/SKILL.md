---
name: slack-ask
description: Ask the user a question over Slack and block until they reply. Use during automated/unattended procedures when you need human input or a decision and the user is away from the terminal.
---

# slack-ask — bidirectional human-in-the-loop over Slack

Use this when a procedure needs input from the user but they may not be watching
the terminal. You post a question to Slack **as a bot**, the user replies **in
the thread**, and you read that reply back via the connector and continue.
Because you only watch the thread you created, the reply is routed to *this* CC
instance even if other instances on other machines are also asking. (Posting as
the bot rather than via the claude.ai connector is why Slack actually notifies —
see `slack-notify` for the full rationale.)

## Config

- **Channel**: the helper finds it itself: `CC_SLACK_CHANNEL` in its env, else
  `env.CC_SLACK_CHANNEL` in `~/.claude/settings.json` (e.g. `C0123456789`; find
  yours in Slack via channel name → About → **Copy channel ID**). Nothing needs
  exporting — wiring in [SETUP.md](../SETUP.md). To read the thread you need the
  id itself: `$HOME/.claude/bin/cc-slack-post.py --which-channel` prints it.
- **Send helper**: `$HOME/.claude/bin/cc-slack-post.py "<message>" [thread_ts]`
  — posts as the bot (reads the bot token from `~/.claude/.slack-bot-token`),
  prints `OK` then the message `ts`. It's allowlisted in settings.json, so it
  runs without a permission prompt (unattended-safe). The command may use
  `$HOME`, but the `~/.claude/settings.json` allow-rule must use the literal
  absolute helper path. Thread replies are always broadcast to the channel
  (`reply_broadcast`, i.e. "Also send to channel") — the helper sets this
  automatically. Plain thread replies trigger no Slack alert, so without the
  broadcast the user never learns a message is pending. Never post a thread
  reply through any other mechanism (e.g. an MCP send tool) without the
  equivalent broadcast flag.
- **Human user id**: the id in `$CC_SLACK_USER` (e.g. `U0123456789`; find yours
  in Slack under Profile → ⋮ → Copy member ID). Only a reply from that user (not
  the bot, not yourself) counts as the answer. If `$CC_SLACK_USER` is unset,
  stop and say so — the same way the send helper refuses an unset channel.
  Accepting whoever replies first is not the fallback.

## Procedure

1. **Identify context.** Run `hostname` and note the current working directory so
   the user knows *which machine / which task* is asking.

2. **Post the question as the bot** and capture the thread root `ts`. Run the
   helper via Bash (mind shell quoting; the message uses Slack mrkdwn —
   `*bold*`, `_italic_`, `` `code` ``, `\n` for newlines):
   ```bash
   $HOME/.claude/bin/cc-slack-post.py "❓ *<machine>* needs input — \`<task>\`
   <cwd>

   <your question, with concrete options if it's a choice>

   _Reply in this thread._"
   ```
   The first output line is `OK`; the **second line is the thread root `ts`** —
   keep it, it's your routing key.
   - **Exit 78 — no channel is set.** Nothing was sent; the helper logged the
     line as unposted. Do not retry and do not fail the turn: run
     `$HOME/.claude/bin/cc-slack-post.py --no-channel-notice slack-ask`, repeat
     any line it prints (`slack: no channel`, at most once a day), and ask the
     question in the session instead (`AskUserQuestion`). Skip steps 3–4.
   - **"the text check held this text back" on standard error.** The exit code is
     still 0, but a neutral line went out in place of your question: the person
     did not see it. Do not wait for a reply (skip steps 3–4). Ask it another way:
     in the session (`AskUserQuestion`). Never reword it to get past the check.
     The same line can come with exit 1.
   - **Exit 1 — `ERR …`.** The post failed (token file missing, bot not in the
     channel, network); it is logged as unposted. Report it and stop.

3. **Wait for a reply (polling loop with backoff).** Foreground `sleep` is
   blocked in this harness, so wait by running a **backgrounded** Bash command
   (`sleep <N>` with `run_in_background: true`). When it completes you are
   re-invoked; then check for the reply. Track elapsed time to pick the interval:

   | Elapsed since you posted | Sleep between polls |
   |---|---|
   | 0–5 min       | `sleep 30`  (every 30s)  |
   | 5–65 min      | `sleep 900` (every 15 min) |
   | 65 min onward | `sleep 1800` (every 30 min) |

   On each wake:
   - Call `slack_read_thread` with `channel_id` = the channel id (from
     `--which-channel`) and
     `message_ts = <ts>`.
   - Look for the **last** message whose `user` is `$CC_SLACK_USER` and whose `ts`
     is greater than the root `ts`.
   - If found → that text is the answer. Go to step 4.
   - If not found → start the next backgrounded `sleep` per the table and repeat.
   - Keep going at the 30-min cadence until answered, or stop after an overall
     budget (default ~4 h) and report a timeout to the user.

   Note: background-task completion events are NOT the user's reply — only a
   `slack_read_thread` message from `$CC_SLACK_USER` counts.

4. **Acknowledge and continue.** Post a short threaded confirmation by passing
   the root `ts` as the second arg, then use the answer to proceed:
   ```bash
   $HOME/.claude/bin/cc-slack-post.py "✅ Got it — continuing." "<ts>"
   ```

## Notes

- If the answer is ambiguous, ask a follow-up **in the same thread** (pass the
  root `ts` again) rather than starting a new message.
- Never treat your own/bot messages as the answer — filter strictly on
  `user == $CC_SLACK_USER`.
- For a one-way notification that needs no reply, use the `slack-notify` skill.
