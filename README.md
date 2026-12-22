# agent-skills

[![CI](https://github.com/DanaResearchGroup/agent-skills/actions/workflows/ci.yml/badge.svg)](https://github.com/DanaResearchGroup/agent-skills/actions/workflows/ci.yml)
[![Claude Code](https://img.shields.io/badge/Claude%20Code-skills-8A2BE2)](https://docs.anthropic.com/en/docs/claude-code)
[![skills](https://img.shields.io/badge/skills-43-blue)](#whats-in-here)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Personal [Claude Code](https://docs.anthropic.com/en/docs/claude-code) skills for our
research group. A skill is a Markdown playbook (`<skill>/SKILL.md`) that Claude Code loads
on demand — debugging discipline, TDD, running ARC/T3 campaigns, Slack
notifications, and more.

You link each skill (and the shared `bin/`) into `~/.claude/skills`, so every skill here
becomes available in Claude Code everywhere: the terminal, the Desktop app and VS Code.

> **New group member?** Do the three steps below in order. Budget ~15 minutes.

## Prerequisites

- [Claude Code](https://docs.anthropic.com/en/docs/claude-code) installed and signed in: the
  CLI, the Desktop app or the VS Code extension. All three read `~/.claude/skills`.
- `git` and Python 3 (`python3` on macOS/Linux, `py` on Windows).

## Setup

### 1. Clone and link the skills

Link each skill into `~/.claude/skills` rather than replacing the folder: it may already hold
skills of your own or built-in ones, and replacing it would hide them. Also link `bin/`, which
several skills (`spar`, `fleet-review`, `merged`, `copilot-review`) call as
`~/.claude/skills/bin/...`.

**macOS, Linux, WSL:**

```bash
git clone https://github.com/DanaResearchGroup/agent-skills ~/Code/agent-skills
mkdir -p ~/.claude/skills
for d in ~/Code/agent-skills/*/; do d=$(basename "$d")
  [ -f ~/Code/agent-skills/$d/SKILL.md ] || [ "$d" = bin ] || continue
  [ -e ~/.claude/skills/$d ] && { echo "skip: $d (already there)"; continue; }
  ln -s ~/Code/agent-skills/$d ~/.claude/skills/$d
done
```

**Windows** (PowerShell; directory junctions need no admin rights):

```powershell
git clone https://github.com/DanaResearchGroup/agent-skills $HOME\Code\agent-skills
$src = "$HOME\Code\agent-skills"; $dst = "$HOME\.claude\skills"
New-Item -ItemType Directory -Force $dst | Out-Null
Get-ChildItem $src -Directory | Where-Object { (Test-Path "$($_.FullName)\SKILL.md") -or $_.Name -eq 'bin' } | ForEach-Object {
  $link = Join-Path $dst $_.Name
  if (Test-Path $link) { "skip: $($_.Name) (already there)" }
  else { New-Item -ItemType Junction -Path $link -Target $_.FullName | Out-Null }
}
```

On Windows, skills and hooks that run `.sh` scripts need Git Bash or WSL, and the lint
command is `py bin\lint-skills.py`. The Desktop app does not see a `~/.claude` that lives
inside WSL.

**Then open a new session**: skills are indexed when a session starts. Type `/` to see them
(in Desktop also **+ → Slash commands**). Twelve skills, `grill-me` among them, run only when
you type `/<name>`; the rest Claude also loads by itself when your request matches their
description. (The **Slack** skills need a little extra per-machine wiring; see
[SETUP.md](SETUP.md).)

**Updating:** `git -C "$HOME/Code/agent-skills" pull` (the same line works in Bash and
PowerShell). The links follow the repo, but a skill added upstream needs the loop above
re-run.

### 2. Find which skills you need to adapt

Several skills carry assumptions from the original author's machine and our group's
infrastructure — hardcoded home paths, a specific Slack channel, the `zeus` cluster, the
ARC/T3 workflow, an Obsidian vault. **[ADAPTATION.md](ADAPTATION.md) is the canonical list
of every such spot.**

Get your *personal* punch-list by letting Claude Code audit the repo against it:

```bash
cd ~/Code/agent-skills
claude "Read ADAPTATION.md, then review each adaptation point against my setup. Ask me
what I actually use (Slack? Obsidian? ARC/T3 on zeus? my home directory?), then give me
an exact, file-and-line checklist of what I must change — and mark the rest N/A."
```

Without the `claude` CLI on your PATH (a Desktop-only or VS Code-only install), open a new
session in the `agent-skills` folder and send the quoted prompt there instead.

Work through the list it produces. Re-run `python3 bin/lint-skills.py` after edits to make
sure you didn't break a skill.

### 3. Install the Superpowers plugin

[Superpowers](https://github.com/obra/superpowers) is a Claude Code **plugin** (not a skill in
this repo) that adds disciplines like brainstorming, systematic-debugging, and TDD. Install it
from the official marketplace inside a Claude Code session:

```text
/plugin install superpowers@claude-plugins-official
```

If that marketplace isn't registered yet, add it first, then install:

```text
/plugin marketplace add obra/superpowers-marketplace
/plugin install superpowers@superpowers-marketplace
```

Verify with `/plugin` — you should see `superpowers` enabled. Full docs:
<https://github.com/obra/superpowers>.

### Optional extras

- **[ui-ux-pro-max](https://github.com/nextlevelbuilder/ui-ux-pro-max-skill)** — a UI/UX
  design plugin (web & mobile). Only useful if you build UIs/dashboards; not needed for
  research work. Install with `git clone https://github.com/nextlevelbuilder/ui-ux-pro-max-skill.git ~/.claude/skills/ui-ux-pro-max-skill`.

## What's in here

| Group | Skills |
| --- | --- |
| **Notifications** | `slack-ask`, `slack-notify` — reach you over Slack during unattended runs |
| **Matt Pocock** ([`mattpocock/skills`](https://github.com/mattpocock/skills), MIT — see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)) | `tdd`, `to-spec`, `triage`, `implement`, `code-review`, `domain-modeling`, `grilling`, `grill-me`, `grill-with-docs`, `setup-matt-pocock-skills`, `writing-for-agents`, `handoff`, `codebase-design`, `pr`, `obsidian-vault` |
| **Review** | `fleet-review` — pre-landing review of a PR or diff, sizing the agent fleet to the change's breadth and routing each pass to a model that fits its job; `copilot-review` — fold a PR's Copilot/security bot review back into history; `drop-review` — drop the review you just ran as a markdown artifact in the OS temp directory, written for the session that wrote the code; `crap` — score Python functions by complexity × coverage and fail on any above a threshold, scoped to the functions a diff touches; `mutation-test` — mutate only the lines a diff touched and fail on any mutant the tests let survive; `arch-map` — map a package's imports as a drill-down graph, report module depth, and fail on forbidden edges or new import cycles |
| **Workflow** | `writing-git-commits`; `contract` — settle what a change must do, and how you'll know it did it, before writing it; `merged` — after a PR lands, sync `main` and rebase the open PRs onto it; `sync-matt-pocock-skills` — pull a newer `mattpocock/skills` release into our vendored copies, keeping local edits; `writing-great-skills` — this repo's skill-authoring conventions, a thin wrapper over `writing-for-agents`; `framing-decisions` — put one decision at a time to the user: solve it as the field's expert first, audit that the option set can even hold that answer (parent settled, mechanisms composed, premise named), then send it through `AskUserQuestion` explained, with the next question re-derived from the last answer; `ask-me` — sweep a conversation for every decision left buried in prose, softened, deferred, or silently settled, cut what changes nothing, order the rest by fan-out, and gate each one through `framing-decisions`; `needs-me` — answer "what is needed of me?" with one short list of what only the owner can do, each line naming its owner seat, its place, what it blocks and how long it has waited; `factory-machine` — ask which machine this is (HL, LMF or OL), what it may do, and where an artifact for the owner goes, instead of reading the host name; `exchange` — write and check the fixed folder tree that moves files between the hub and a peer machine, with a lint for its nine rules |
| **Epistemics** | `probe` — check a load-bearing premise empirically before you propose or build on it, and report what you could not reach; `meta-analysis` — post-mortem how a long conversation or campaign actually moved: inflection ledger, input-yield scoreboard, failure modes with tripwires, and forward predictions that get scored rather than deleted; `deep-research-prompt` — write one Deep Research prompt to send unchanged to several research tools, with a fixed answer table; `deep-research-consolidate` — merge those answers into one audited table: citations checked against their sources, scores recomputed, agreement and contradictions surfaced |
| **Third party** | `show-me` ([`humanlayer/skills`](https://github.com/humanlayer/skills), MIT — see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)) — explain the current topic visually with pseudocode, trees, Mermaid, diffs, or a focused HTML page; user-invoked only |
| **Research writing** | `paper-outline` — plan a scientific paper with you by filling out the group's Outline document, one decision at a time |
| **Autonomous development** | `autodev` — drive a large feature build end-to-end in one autonomous session, with adversarial Codex review at every milestone and automatic context handoff/compact/resume past 35%; `spar` — run an adversarial "try to break this" Codex sparring round against your current code, plan, or decision, persisted per-project; `herdr` — inspect and control Herdr (a terminal multiplexer for coding agents) panes, tabs, workspaces, and cross-agent communication |

Plus the **Superpowers** plugin (step 3).

## Recommended workflow

The Matt Pocock engineering skills chain into one *idea → shipped* flow. For a
non-trivial feature, drive them in order:

1. **`/grill-with-docs`** — interview the idea into a sharp, documented design
   (ADRs + glossary).
2. **`/to-spec`** — synthesize the conversation into a spec on your issue tracker.
3. **`/implement`** — build against the spec; drives **`/tdd`** as its red-green engine.
4. **`/code-review`** — review the diff against your repo's standards and the spec.

Run **`/setup-matt-pocock-skills`** once per repo first, so the skills know where
your issue tracker, triage labels, and domain docs live.

## Other agents (Codex, Copilot CLI, Gemini)

The skills here are **agent-agnostic in format**: a `<skill>/SKILL.md` with `name`/`description`
frontmatter is loaded natively by Claude Code, OpenAI Codex, Copilot CLI, and Gemini CLI alike.
What changes per agent is **where you symlink the repo**:

| Agent | Skills directory (symlink target for step 1) |
| --- | --- |
| Claude Code | `~/.claude/skills` |
| Codex | `~/.codex/skills` (or the shared `~/.agents/skills`) |
| Copilot CLI / Gemini CLI | `~/.agents/skills` (shared cross-runtime path) |

So on Codex, do step 1 as `ln -s ~/Code/agent-skills ~/.codex/skills` instead. Caveats:

- The **Slack** and **babysit** skills hard-code `~/.claude/...` paths — adapt them to your
  agent's home (e.g. `~/.codex`) per [ADAPTATION.md](ADAPTATION.md).
- The **autodev auto-handoff harness** supports both runtimes. Install Claude Code hooks with
  `autodev/bin/install.sh`; install Codex hooks with `autodev/bin/install.sh --codex`, then review
  them with `/hooks` in a new Codex session.
- **Superpowers** (step 3) ships its own Codex/Copilot/Gemini install — see
  [its docs](https://github.com/obra/superpowers).
- Skills that dispatch sub-agents need Codex's multi-agent tools enabled in `~/.codex/config.toml`.

## Maintaining this repo

- **Lint locally before pushing:** `python3 bin/lint-skills.py` (also runs in CI on every PR).
- **No skill reads the host name.** `python3 bin/lint-host-name` refuses it (also in CI); a skill
  asks `factory-machine` which machine it is on. A use that only records the host goes in
  `bin/lint-host-name.allow` with a reason.
- **Adding a new top-level skill or root file?** `.gitignore` is deny-by-default — everything at
  the repo root is ignored unless explicitly re-included with a `!/name/` (or `!/name.md`) line.
  A brand-new skill directory or a new root file like `CONTRIBUTING.md` is otherwise silently
  invisible to `git add`: no error, just nothing staged. `lint-skills.py` catches this locally
  (it can't run in CI — an ignored, never-staged file never reaches CI) and tells you the exact
  `.gitignore` line to add.
- CI also runs a [gitleaks](https://github.com/gitleaks/gitleaks) secret scan — never commit
  tokens. The Slack bot token lives outside the repo (see [SETUP.md](SETUP.md)). Scan scope,
  history policy, and how to report a finding: [SECURITY.md](SECURITY.md).
- Pull vendored skill updates from upstream (Matt Pocock) with the `sync-matt-pocock-skills` skill —
  it reconciles our copies with a new [`mattpocock/skills`](https://github.com/mattpocock/skills)
  release while preserving local edits.

## License

[MIT](LICENSE) © 2026 Alon Grinberg Dana.

Bundled third-party skills retain their own copyright and license — see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
