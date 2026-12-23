---
name: factory-machine
description: Ask which machine this is (HL, LMF or OL) and what it may do — open a browser, reach the vault, Slack or herdr — and where an artifact for the owner goes, from the owner's machine.env and planes files; and start a named Claude Code seat (its own config folder, account and herdr session) with `seat`. Use whenever a skill would otherwise test the host name, open a browser, write a file the owner must see, or map a path between a peer and HL, or when one machine must run several Claude Code accounts side by side.
---

Skills run on three machines. **HL** has a display and is the hub; **LMF** and **OL** are peers
with no display. A skill never guesses which one it is on, and never reads the host name. It asks
`factory-machine`, which reads two files the owner's install writes and answers from them alone.

```bash
FM=~/.claude/skills/factory-machine/bin/factory-machine
"$FM" may-open-browser && xdg-open "$page"
```

## Rules for a calling skill

- **Exit 2 means stop.** The helper prints one line naming the file and the fault (a missing
  file, a malformed line, an unknown `MACHINE`, a peer without `HL_EXCHANGE_ROOT`, an unknown key,
  a refused plane). Stop and show that line. Do not fall back to the host name or a default.
- **Exit 1 means no** for `may-open-browser` and `has`; exit 0 means yes.
- The helper reads only. It creates no folder, copies nothing, and touches no network.

## Subcommands

| Command                            | Answer                                                                |
| ---------------------------------- | --------------------------------------------------------------------- |
| `get KEY`                          | the value; a key outside the contract, or one not set here, is exit 2 |
| `show`                             | every value, `KEY=value`, one per line                                |
| `may-open-browser`                 | 0 only when `MACHINE=HL` and `HAS_DISPLAY=1`                          |
| `artifact-dir PLANE [KIND]`        | where an HTML page for the owner goes (below)                         |
| `artifact-dir PLANE comm SEAT`     | where a Markdown file for the owner goes (below)                      |
| `hl-path PATH`                     | peer only: a path under `EXCHANGE_ROOT`, as HL sees the same file     |
| `exchange-dir PEER`                | HL only: `$EXCHANGE_ROOT/PEER`; `PEER` must be in `PEERS`             |
| `has vault\|slack\|herdr\|display` | 0 when the flag is 1                                                  |
| `planes [--zone any\|hl-only]`     | plane slugs from the planes file                                      |
| `plane SLUG`                       | the slug's row; a slug not in the file is refused (deny by default)   |

`artifact-dir` refuses a plane the planes file does not list. On HL it prints the show-me folder,
`${SHOW_ME_DIR:-~/Dropbox/remote-work/show-me}`, whatever the kind. On a peer it prints
`$EXCHANGE_ROOT/to-hl/artifacts/PLANE/KIND` (`KIND` defaults to `show-me`), and refuses a plane
whose zone is `hl-only`, because that plane's files never leave HL.

### Markdown for the owner: the comm folder

Every Markdown file a seat writes for the owner (a guide, a decision sheet, a brief, a report) goes
to the comm folder; an HTML page stays in show-me. Ask for it with the kind `comm` and a `SEAT`:

```bash
dir=$("$FM" artifact-dir alpha comm alpha-pm) || exit
```

- **`SEAT`** is the writing seat's tab label or role name: a Persona's name (`Ada`) or a
  plane manager's plane name (`alpha-pm`). It is one path segment, by the same rule as a plane
  slug. A Persona names a plane it owns as `PLANE`.
- **On HL** the answer is `${COMM_DIR:-~/Dropbox/remote-work/comm}/SEAT`. `COMM_DIR`, when set,
  must be an absolute path. **On a peer** it is `$EXCHANGE_ROOT/to-hl/artifacts/PLANE/comm/SEAT`,
  and an `hl-only` plane is refused, as above.
- **The seat creates the folder** on first use (`mkdir -p "$dir"`). The helper only prints it.
- **The seat names the file**, by `Vault/CLAUDE.md` § A5:
  `YYYY.MM.DD <a|b|c> <Title Case Name>.md`. The letter counts documents per date and restarts
  at `a` each date.
- **The message names the full path** of the file in the comm folder, never a path inside a
  repository.
- **A peer's file reaches HL** by the pull, then by hand: `exchange-collect-comm ~/exchange/<peer>`
  copies each file the hub check lets in to the HL comm folder (exchange SKILL § Collect a peer's
  comm files).

## The files

`~/.config/factory/machine.env` (override: `FACTORY_MACHINE_ENV`). Shell `KEY=value` lines, one
per line; `#` comments, `export`, quotes, a leading `~` and `$HOME` are read as a shell would
read them. Anything else a shell would expand or run is refused. The owner writes it once per
machine; no skill writes it.

```text
MACHINE=HL|LMF|OL
HAS_DISPLAY=1|0
EXCHANGE_ROOT=<path>      # HL: ~/exchange (one folder per peer below it); peer: ~/exchange/hl
PEERS="<peers>"           # HL: "LMF OL"; a peer: HL
HL_EXCHANGE_ROOT=<path>   # peers only: the same tree on HL (~/exchange/<this peer>)
HAS_VAULT=1|0             # optional, like HAS_SLACK and HAS_HERDR; missing means 0
```

`~/.config/factory/planes` (override: `FACTORY_PLANES`). The plane registry: one row per plane,
columns `slug repo owning_persona zone`, with `zone` either `any` or `hl-only`. The owner's
install is its one writer.

## The lint

`bin/lint-host-name` at the repository root refuses any tracked file that reads the host name
(`hostname`, `uname -n`, `$HOSTNAME`, `socket.gethostname`, `platform.node`, `/etc/hostname`).
A use that only records the host, such as a message's sender, goes in
`bin/lint-host-name.allow` with a one-line reason. Known uses that branch on the host and are not
fixed yet are in `bin/lint-host-name.baseline`.

## Seats

A seat is one Claude Code config folder, signed in to one account, run in one herdr session of
the same name. `bin/seat` lets one machine run several seats side by side.

```bash
SEAT=~/.claude/skills/factory-machine/bin/seat
"$SEAT" demo-a          # first use creates the folder; then starts or attaches the session
"$SEAT" --init demo-a   # create the folder only
"$SEAT" --list          # name, account email domain, login, session state
```

- **The folder.** `$SEAT_ROOT/<name>`, default `~/.claude-seats/<name>`. It gets `settings.json`
  rendered from `seat/settings.template.json`, every hook and status-line path under the folder
  itself, and a `skills` link to the skills checkout (`SEAT_SKILLS`, default the checkout `seat`
  lives in). Nothing is copied from another config folder: no login, credentials or keys. An
  existing `settings.json` is kept. `seat` refuses a skills checkout that lacks a script the
  hooks call, and a broken `skills` link: remove the link, and the next run links again.
- **The session.** herdr gives each pane the environment of the herdr server, and a workspace's
  `--env` reaches only its first pane. So `seat` starts the server itself, with
  `CLAUDE_CONFIG_DIR` set to the folder and the caller's `CLAUDE*`, `ANTHROPIC*` and `HERDR*`
  variables removed. A session started by hand lacks that: stop it with
  `herdr session stop <name>` and run `seat` again. `seat` runs herdr, so run it outside any
  sandbox. A run whose first workspace could not be made leaves the session running; run `seat`
  again, and it makes the workspace.
- **The handoff timer reaches a seat.** A seat's session is a separate herdr server, with its own
  socket and its own pane ids (its first pane is `w1:p1`, like the default server's). The autodev
  status line records the pane's `HERDR_SOCKET_PATH` with its pane binding
  (`~/agents/state/<sid>.herdr-socket`), and the watchers and the sweep select that server.
- **Sign-in is the owner's act.** Attach, start `claude`, run `/login`. `--list` prints only the
  domain of the signed-in email, never the email, a key or a token.
- **The template has no `env` block**, so no `ANTHROPIC_BASE_URL`: a peer has no local proxy.
- **Shared state stays shared.** The autodev hooks resolve the config folder from
  `CLAUDE_CONFIG_DIR` (default `~/.claude`). Their state under `~/agents` is keyed by session id,
  so seats share it without collision.
