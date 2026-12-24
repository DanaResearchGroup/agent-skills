# Setup

Personal Claude Code skills. Most skills are self-contained — clone, symlink into
`~/.claude/skills`, done. The **Slack skills** (`slack-ask`, `slack-notify`) need
a little extra per-machine wiring (a bot token + an allowlist) so they can notify
you and run unattended.

## New member — Claude Code only (start here)

The minimal path to mirror the environment. Skips Codex, Slack, and MCP for now
(see [DRGScripts/onboarding/ONBOARDING.md](https://github.com/DanaResearchGroup/DRGScripts/blob/main/onboarding/ONBOARDING.md)
for the full guided runbook your Claude Code can execute).

```bash
# 1. Clone (not fork) into ~/Code
git clone https://github.com/DanaResearchGroup/agent-skills ~/Code/agent-skills

# 2. Link the skills and bin/ into ~/.claude/skills: the loop in README.md, "Setup" step 1
#    (macOS/Linux/WSL and Windows versions there)

# 3. Wire the context-% status line in ~/.claude/settings.json:
#      "statusLine": { "type": "command",
#        "command": "<absolute path to>/agent-skills/bin/cc-statusline.sh" }
chmod +x ~/Code/agent-skills/bin/cc-statusline.sh
```

Updates later: see [UPDATING.md](./UPDATING.md) (or tell Claude Code "update my
agent-skills"). That is all the non-Slack skills need.

## Quick start (any machine)

```bash
# 1. Clone this repo
git clone https://github.com/DanaResearchGroup/agent-skills ~/Code/agent-skills

# 2. Link the skills and bin/ (README.md, "Setup" step 1) + link the Slack sender
mkdir -p ~/.claude/bin
ln -s ~/Code/agent-skills/bin/cc-slack-post.py ~/.claude/bin/cc-slack-post.py
chmod +x ~/Code/agent-skills/bin/cc-slack-post.py
```

That's all that's needed for the non-Slack skills. For Slack, continue below.

## Slack skills — extra wiring

The Slack skills talk to a private channel **#cc-comm** and use a **hybrid**
design: they **send** as a Slack bot (so you actually get a notification) and
**read** your replies through the claude.ai Slack connector. Two things travel
with the repo (the wrapper script + the skills); two things are per-machine and
**never** committed (the bot token + the allowlist).

### 1. Slack connector (read side) — automatic
Sign into the **same claude.ai account** in Claude Code. The Slack connector
follows your account, so `claude mcp list` should show
`claude.ai Slack … ✓ Connected`. No per-machine config.

### 2. Bot token (send side) — the only secret
Create once (workspace-global; reuse the same token on every machine):
1. https://api.slack.com/apps → **Create New App → From scratch** → pick the
   workspace.
2. **OAuth & Permissions** → Bot Token Scopes → add **`chat:write`** →
   **Install to Workspace** → copy the **Bot User OAuth Token** (`xoxb-…`).
3. In Slack, invite the bot to the channel: `/invite @<your app>` in **#cc-comm**.
4. Note the channel's id for the next step: channel name → **About** →
   **Copy channel ID** (ids look like `C0123456789`).

Place the token on each machine (keep it out of git **and** out of shell
history — `read -s` takes the value from the terminal without echoing it or
passing it as a command-line argument). Capture into a mode-600 temp file
first and `mv` it into place only once the capture succeeds, so an
interrupted `read`, a failed paste, or a killed shell can never leave you
with a truncated or empty token file — any existing token stays untouched
until the new one is fully written:
```bash
(
  umask 077
  tmp="$(mktemp ~/.claude/.slack-bot-token.XXXXXX)"
  trap 'unset token; rm -f "$tmp"' EXIT
  read -r -s -p 'Slack bot token: ' token
  printf '%s' "$token" > "$tmp"
  mv "$tmp" ~/.claude/.slack-bot-token
)
```
If you ever entered the token as a literal command-line argument, or ran the
old two-step form of this recipe (`install -m 600 /dev/null
~/.claude/.slack-bot-token` followed by a separate `read` — that form zeroed
the file *before* capturing the replacement, so an interrupted `read` or a
failed `printf` left it empty or truncated), treat the token as exposed —
either it's recorded in your shell history, or the file may be silently
empty/partial — and rotate it: reinstall the app at api.slack.com to mint a
fresh token, then redo this step. Don't try to recover or print whatever is
currently in the file; just rotate.

### 3. Channel id + allowlist — per machine
Merge into `~/.claude/settings.json` (not in this repo), with your own channel
id from step 2. There is no default channel. The helper reads
`env.CC_SLACK_CHANNEL` from this file itself, so systemd units and plain shells
that never see Claude Code's env need nothing exported:
```json
{
  "env": {
    "CC_SLACK_CHANNEL": "C0123456789"
  },
  "permissions": {
    "allow": [
      "Bash(/home/USER/.claude/bin/cc-slack-post.py:*)",
      "Bash(sleep:*)",
      "mcp__claude_ai_Slack__slack_read_thread",
      "mcp__claude_ai_Slack__slack_search_channels"
    ]
  }
}
```
Replace `/home/USER` with your actual absolute home path (for example,
`/Users/alice` on macOS).

### 4. Verify
Open a Claude Code session and say *"use slack-notify to send a test ping"*.
You should get a Slack notification in **#cc-comm** with no permission prompt.

## Configuration reference

The sender (`bin/cc-slack-post.py`) reads:

| Env var | Default | Meaning |
|---|---|---|
| `CC_SLACK_CHANNEL` | `env.CC_SLACK_CHANNEL` in the settings file | Target channel id, e.g. `C0123456789`; set to a member id to DM. The environment wins over the file |
| `CLAUDE_CONFIG_DIR` | `~/.claude` | Where the settings file (`settings.json`) is. The helper opens it read-only and takes only `env.CC_SLACK_CHANNEL` |
| `CC_SLACK_TOKEN_FILE` | `~/.claude/.slack-bot-token` | Path to the `xoxb-` token |
| `CC_SLACK_CALLER` | the parent process's name | The calling program, as written to the unposted log |
| `AUTODEV_HOME` | `~/agents` | Its `state/` holds the unposted log, the held log and the notice markers |

Exit codes: `0` posted; `1` post failed (token, network, Slack error); `2` usage
error; `78` no channel — nothing sent, no request made, one `ERR` line that says
where to set it. A missing, empty, unreadable or malformed settings file, or a
non-string value, counts as no channel.

Every line not posted (exit `1` or `78`) appends one JSON line to
`${AUTODEV_HOME:-$HOME/agents}/state/slack-unposted.jsonl`: time, calling
program, reason (`no-channel`, `token-unreadable`, `request-failed`,
`slack-error`), message length. The message text is never written. Read-only
helpers:

```bash
cc-slack-post.py --which-channel                    # the channel and where it came from; 78 if none
cc-slack-post.py --unposted [--since 2026-11-01] [--json]   # count not posted, by reason, first seen
cc-slack-post.py --no-channel-notice <caller>       # "slack: no channel", at most once a day per caller
cc-slack-post.py --guard-status                     # the text check: none, set, or broken (exit 1)
```

A caller that gets exit `78` keeps going (the line is already logged) and runs
`--no-channel-notice <caller>`, which prints `slack: no channel` on the first
call of the day through a marker `state/slack-no-channel.<caller>.<date>`.

The `slack-ask` skill additionally reads `CC_SLACK_USER` — your own Slack member id, e.g.
`U0123456789` (Profile → ⋮ → Copy member ID). It is how the skill tells your reply from the bot's
or anyone else's, so a thread answer is only recognised when that id is set.

### Text check (optional)

A machine can have words that must never go online. Name a program of your own
that knows them, and the helper asks it before every send. Put one line in
`~/.config/cc-slack/guard.conf`:

```
# comments and blank lines are allowed
check /home/USER/.config/cc-slack/check-text
```

The program gets the full text on standard input and answers with its exit code:
`0` clear, `1` hit. An example, with one word per line in `words.txt` (such as
`quokka` and `wombat`):

```python
#!/usr/bin/python3 -I
import os, sys
try:
    with open(os.path.expanduser("~/.config/cc-slack/words.txt"), encoding="utf-8") as f:
        words = [line.strip().casefold() for line in f if line.strip()]
    text = sys.stdin.buffer.read().decode("utf-8").casefold()
except (OSError, ValueError):
    sys.exit(2)   # no list or no text: cannot judge
if not words:
    sys.exit(2)
sys.exit(1 if any(word in text for word in words) else 0)
```

Make it executable (`chmod +x`), then run `cc-slack-post.py --guard-status`; it
must print `guard: set`.

- A text that is not cleared does not go out. A fixed neutral line goes out in
  its place, to the same channel and thread, and tells the reader to look at the
  seat or job that waits. The helper still prints `OK` and exits `0`; one line on
  standard error says that the text was held back.
- Any other exit code, a program that does not start, no answer in 10 seconds, no
  place for the program's temp folder or a broken `guard.conf` also holds the
  text back.
- Each text held back appends one JSON line to `state/slack-held.jsonl`, beside
  the unposted log: time, calling program, reason (`hit`, `cannot-judge`) and
  message length, never the text.
- The file is found through the user database, not `$HOME`, and the program runs
  in `/` with only `HOME`, `LANG`, `PATH` and `TMPDIR` set, so a caller cannot
  switch the check off. Use absolute paths or `~` in the program.
- `TMPDIR` is a folder of the program's own for the call, removed after it; the
  program should keep its temp files there.
- That folder is made in the caller's own `TMPDIR`, else in the system's temp
  folder. A caller that points `TMPDIR` at a bad place gets the neutral line: the
  check is against mistakes, not against a caller who works to hide a word.
- With no `guard.conf`, no check runs. The check does not see a word that your
  program does not know, a program that talks to Slack without this helper, or a
  `guard.conf` that somebody removed (`--guard-status` then prints `guard: none`).

## Portability note

The `slack-ask` / `slack-notify` skills call
`$HOME/.claude/bin/cc-slack-post.py`; the shell expands `$HOME`, so those repo
files usually need no per-user path edits.

The allow-rule in `~/.claude/settings.json` is different: use the literal
absolute helper path, such as
`Bash(/home/alice/.claude/bin/cc-slack-post.py:*)` or
`Bash(/Users/alice/.claude/bin/cc-slack-post.py:*)`. Permission allow-rules do
not expand `$HOME`.

## What is NOT in this repo (by design)

- `~/.claude/.slack-bot-token` — the Slack bot secret
- `~/.claude/settings.json` — local permissions/config
- anything else under `~/.claude` (credentials, transcripts) — `~/.claude` is not
  a git repo
