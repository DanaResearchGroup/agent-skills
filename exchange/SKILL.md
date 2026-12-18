---
name: exchange
description: Write and check the exchange tree that moves files between HL (the hub) and a peer machine — a fixed folder tree with nine rules, a generator (`exchange-init`) and a checker (`exchange-lint`). Use when setting up an exchange folder for a peer, when an agent must put a file into or read a file from an exchange folder, or when an exchange tree needs a check before or after a transfer.
disable-model-invocation: true
---

# Exchange

Files move between HL, the hub, and each peer machine through one exchange folder per peer. On
HL it is `~/exchange/<peer>/`; on the peer it is `~/exchange/hl/`. The tree is the same on both
ends. Its `AGENTS.md`, written from [`templates/AGENTS.md.tmpl`](templates/AGENTS.md.tmpl), states
the tree and the nine rules for an agent that lands there. Read that template for the rules.

This skill carries no transport of its own. On HL, `exchange-pull` (§ The timed pull) runs the
owner's pull command on a user timer, then the hub check, and points a reader at what passed.
Whatever else pulls a peer's files to HL runs the hub check after each pull (below).

## Write a tree

```bash
~/.claude/skills/exchange/bin/exchange-init ~/exchange/lmf --side hl --peer lmf
~/.claude/skills/exchange/bin/exchange-init ~/exchange/hl --side peer --peer lmf   # on LMF
```

It writes the folders for every plane whose zone is `any` in the planes file
(`~/.config/factory/planes`, rows `slug repo owning_persona zone`; `--planes FILE` overrides),
and a read-only `AGENTS.md` for this side. It is safe to re-run: a new plane gets its folders.
Exit 0 written, 2 could not run.

## Check a tree

```bash
~/.claude/skills/exchange/bin/exchange-lint ~/exchange/lmf --side hl --peer lmf --terms FILE
~/.claude/skills/exchange/bin/exchange-lint ~/exchange/lmf --side hl --peer lmf \
    --terms-via-push-guard ~/.claude/skills/push-guard/bin/pre-push
```

| Exit | Meaning |
|---|---|
| 0 | clean |
| 1 | defects, one line each: `rule N: <path in the tree>: <what is wrong>` |
| 2 | could not run: bad arguments, a missing or bad planes file or term source, a bad stamp |

- Rule 7 needs exactly one term source: `--terms FILE` or `--terms-via-push-guard PRE_PUSH`
  (next section). With neither or both, the lint refuses to run, so the term check never passes
  silently. The one exception is a peer, which leaves the term check of rule 7 to the hub with
  `--terms-on-hub` (§ Rule 7 on a peer). It never prints a term: a path that holds a term or a
  secret value prints with that part as `[withheld]`.
- `--terms FILE`: one term per line, matched as a whole word in any case; a line `re:<regex>` is
  a regex. `#` starts a comment.
- The terms file and each `MANIFEST.sha256` split into lines on `\n` only, and a `\r` before it
  is dropped, so a CRLF file reads the same. Any other line break (U+2028, for example) stays
  part of its line: of the term, or of the name a manifest line lists.
- A manifest line takes the escapes `sha256sum` writes and no other: `\\`, `\n` and `\r`, after
  a leading `\` on the line.
- A printed path escapes each character Python's `str.splitlines` ends a line at, so it stays on
  one line for any reader. Every escape not in this table is refused when read back.

  | Character | Prints as |
  |---|---|
  | `\` | `\\` |
  | newline (U+000A) | `\n` |
  | carriage return (U+000D) | `\r` |
  | U+000B, U+000C, U+001C, U+001D, U+001E, U+0085, U+2028, U+2029 | `\u000b`, `\u000c`, `\u001c`, `\u001d`, `\u001e`, `\u0085`, `\u2028`, `\u2029` (always four lowercase hex digits) |
- `--max-item-bytes N` sets the rule 6 limit (default 1 GB, 10^9 bytes). A data item counts as
  the sum of its files.
- `--side` picks which direction is inbound: `to-hl/` on HL, `to-<peer>/` on the peer.

## Rule 7 through the push guard

By ruling, no second copy of the term list may exist, and a peer holds none. So
`--terms-via-push-guard PRE_PUSH` asks the push guard instead, through its match mode
(`pre-push --match-lines always -`; contract: the `push-guard` skill, § match mode). The lint
holds no term. Give the guard's path by this flag; the lint never guesses it. A leading `~` is
expanded and a relative path is from the working folder; a bare name is not looked up on `PATH`.

- Every name and every line that rule 7 reads goes to the guard on stdin, in batches of 2000
  lines or 1 MiB of UTF-8, each distinct line once. Nothing goes as an argument.
- In this mode rule 7 reads every regular file. A text file goes whole. A binary file (a NUL
  byte in its first 8 KB) is mostly noise: compressed bytes (PNG, PDF streams, archives, HDF5)
  hold a short term by chance. So only its runs of 16 or more printable characters go, found in
  UTF-8 (printable ASCII, tab, and valid multi-byte characters), UTF-16LE and UTF-16BE (each
  code unit a printable Latin-1 character or tab).
- Content goes as pieces: split at each newline and NUL byte, and a longer run cut into pieces of
  at most 4096 bytes. Bytes that are not UTF-8 go as U+FFFD. Each cut piece repeats at least the
  last 256 bytes of the one before. Once a file hits, the lint stops reading it. Secret shapes
  are still sought in text files only.
- The guard reads a piece's ends as word boundaries, so each cut falls just after a separator
  (an ASCII character that is not a letter, a digit or `_`), found by searching back up to 256
  bytes. A term inside a longer word then never hits because a cut made it look whole. Where
  those 256 bytes hold no separator (a long run of word characters), the cut falls at the fixed
  place inside the word, and such a term can hit there.
- What this mode misses: a term longer than 256 bytes across a cut; and in a binary file, a term
  in a run shorter than 16 characters, in another encoding (UTF-16 outside Latin-1, UTF-32, any
  legacy code page), or compressed.
- It fails closed: exit 2 when the guard is missing or not executable, exits other than 0 or 1,
  gives a garbled or missing verdict, a verdict count other than the line count, an exit that
  disagrees with its verdicts, or runs over `--push-guard-timeout` seconds per call (default
  300). One call with no line runs first, so a guard that cannot read its terms fails at once.
- The lint discards the guard's stderr, so its term file path and sha line never print.
- The guard says only whether a line hits, not where. To mask a hit, the lint asks again on ever
  smaller pieces: path parts, then words, then runs of letters and digits. A hit inside one
  word prints as in `--terms` mode (`to-[withheld]/`); a term across pieces withholds the whole
  piece.
- The real guard spends about 1 ms per line per term, so a tree with much text takes minutes.

## Rule 7 on a peer

A peer holds no term list, and no copy of it may exist there. So on a peer, the term check of
rule 7 runs on HL, and a tool on the peer that lints before it writes uses `--terms-on-hub`:

```bash
~/.claude/skills/exchange/bin/exchange-lint ~/exchange/hl --side peer --peer lmf --terms-on-hub
```

- Rule 7 has two halves, and they run in different places:

  | Half of rule 7 | Needs a term list | Runs |
  |---|---|---|
  | term check: a listed term in a name or text | yes | on HL, in the hub check after the pull |
  | secret checks: a secret value in a name or a text file, a key file by its name | no | on the peer, as with `--terms` |

  A secret hit on the peer is a `rule 7:` defect line and exits 1, as on HL. Every other rule
  runs as before, and the exit codes are the same.
- Every run that gets to check the tree prints
  `rule 7: term check deferred to the hub (--terms-on-hub); secret checks ran` to stdout as its
  first line, also on a clean tree, which still exits 0. The line has no second `: `, so it
  does not parse as a defect line.
- Refused, exit 2 with one line, in three cases: with `--side hl`; with a term source
  (`--terms` or `--terms-via-push-guard`); and when this machine is not known to be a peer. The
  lint asks `factory-machine get MACHINE`, found beside this skill in the skills checkout
  (`~/.claude/skills/factory-machine/bin/factory-machine`). An answer of `HL`, an exit other
  than 0, a missing tool, or an empty answer is a refusal, whatever `--side` says.
- Masking: with no term list, a term in a printed path prints as it is. Secret values are still
  masked.

## The hub check after a pull

What a peer wrote has had no term check. So on HL, after each pull into `~/exchange/<peer>/`,
and before any file from the pulled `to-hl/` is taken in (opened, copied out, moved or shown),
run:

```bash
~/.claude/skills/exchange/bin/exchange-pull-check ~/exchange/lmf
```

It runs `exchange-lint --side hl` over the whole tree, so rule 7 reads every file in `to-hl/`.
The peer is the folder name unless `--peer` names it. The term source is
`--terms-via-push-guard` with the push guard beside this skill
(`~/.claude/skills/push-guard/bin/pre-push`), unless `--terms FILE` or
`--terms-via-push-guard PRE_PUSH` names another. `--planes` and `--push-guard-timeout` pass to
the lint. It prints the lint's lines unchanged, then one `take in: <path>` line for each file
under `to-hl/` that may be taken in, with the lint's escapes (§ Check a tree). Decode each path
before using it; a path whose escape does not decode names nothing. Take in only the files those
lines name, whatever the exit:

| Exit | What the hub does |
|---|---|
| 0 | the scan is clean; a `take in:` line names every file in `to-hl/` |
| 1 | take in only the files a `take in:` line names; each defect line is printed, a term as `[withheld]` |
| 2 | take in nothing from this pull; no `take in:` line is printed |

Only a scan that finished cleanly lets anything in: exit 0 with no output, or exit 1 with one
or more defect lines, each line parsed, and nothing on stderr. Any other exit, a signal, a line
that is not a defect line, output that does not end in a newline, text on stderr, or a tree
that changed while the lint ran refuses the whole pull with exit 2. So a lint that crashes after
printing some lines lets nothing in. The lint's output is read as UTF-8 and split into lines on
`\n` only, so a raw line break of another kind (U+2028, for example) in a path stays in its
line, though the lint escapes them.

A defect line rejects the path it names and everything below it, at any depth, compared without
case or trailing slashes. So a term in a data item's folder name holds back every file in the
item, though the lint names the folder only. `[withheld]` in a line stands for any text, so a
masked path rejects every path it can stand for. A line that names no path in the tree (a file
missing from its manifest) rejects the folder that surely holds it: the nearest one that exists,
by exact name, among the folders before the first `[withheld]`. A masked path outside rule 7
rejects that folder too, since it may name nothing; rule 7's lines always name what exists.
When no folder surely holds the path, the whole pull is refused with exit 2. A link is never
taken in. `exchange-pull` (next section) runs this check after each pull, and delivers nothing
unless it exits 0.

## The timed pull: exchange-pull

`bin/exchange-pull` is one pull from one peer, run by a user timer. It does four steps in this
order, under an exclusive lock (`exchange-pull.lock` in the state folder). A run that finds the
lock held exits 0 at once and writes one line to stderr, nothing else.

1. **Pull.** It runs the pull command: one executable file, with no shell, no argument and a
   timeout. The owner sets it up; it is the restricted rsync from the peer. It must not carry or
   delete `.last-transfer` or `AGENTS.md`. A nonzero exit, a signal or the timeout fails the
   run. At the timeout the command's process group gets SIGTERM, and SIGKILL 10 s later.
   Whatever the result, once the command exits, whatever is left in its process group gets
   SIGTERM, and SIGKILL 10 s later; so does any process that left the group or its session.
   `exchange-pull` makes itself a child subreaper (Linux), so such a process comes back to it as
   an orphan and is seen. Any process left behind fails the step (`exit 0; 1 process left
   running`), since it could write into the tree after the stamp and the check. Where no
   subreaper can be set, only the group is swept, and the log says so.
2. **Stamp.** It writes `.last-transfer` atomically: the UTC time just after the pull exited 0,
   to the microsecond. A failed pull writes no stamp.
3. **Check.** It runs `exchange-pull-check <tree> --peer <peer> --terms-via-push-guard
   <pre-push>`. Any exit but 0 fails the run. This is stricter than the table above: on exit 1
   a defect stops all delivery for that run, also of the files a `take in:` line names.
4. **Deliver.** For each `take in:` path, decoded, unless this exact path with this exact
   sha256 already got a pointer, it copies the file into `taken/` in the state folder and
   writes one pointer file into the inbox that names the copy. Every file is hashed first, and
   every copy made, before the first pointer; a file that changed since the check (inode, size
   or times) fails the run before any pointer.

The stamp comes before the check because of rule 2: the lint marks every inbound file newer
than the stamp, and every one when there is no stamp. A stamp written after the check would
mark every file the pull just brought as a defect.

**Checked copy.** A pointer never names the pulled file itself: the next pull can rewrite that
path, and if that pull's check then fails or is still running, a reader would read bytes no
check passed. So each file gets a copy at `<state>/taken/<sha12>-<file name>` (the name cut
from the front to fit), mode 0444, in a `taken/` folder of mode 0700. The copy is hashed while
it is written to a temporary name in `taken/`, and kept only when that hash equals the sha256
recorded for the file and the source still matches the check's snapshot (inode, size, times)
both before and after the copy. Otherwise the run alarms with step `deliver` and writes no
pointer. The copy is then linked to its name, never over a copy already there: one with the
same name and sha256 holds the same bytes and is used, and one that holds other bytes fails the
step. The state folder (and the inbox) may not lie inside the tree. Nothing removes old copies.

**Pointer.** `YYYY-MM-DD-HHMM-from-exchange-pull-<peer>-<sha12>.md` (local time, the run's
start; `-2`, `-3` and so on when the name is taken). It holds the copy's absolute path, its
sha256 and size, the file's path in the tree for provenance only (both paths with the escapes
of § Check a tree), the run time (UTC), and the line "Read the copy at that path; it is the
checked content. The tree path may since have changed." It holds nothing from the file. It is
written under a temporary dot name in the inbox and linked to its name, so it never replaces a
file. The delivered record (`delivered.json`: path, sha256, copy, pointer name) is updated after
each pointer is in place. A write error partway through fails the run; the pointers already
written stay recorded, so they are not sent again.

**Alarm.** A failed run writes `YYYY-MM-DD-HHMM-from-exchange-pull-<peer>-alarm.md` into the
same inbox. It names the step (`config`, `lock`, `log`, `pull`, `stamp`, `check`, `deliver`,
`alert-page` or `page`), the result (`exit N`, `signal SIGNAME`, or an error name), the run
time, when the failure began, any other step that also failed, and the log path
(`exchange-pull.log` in the state folder, rolled to `.1` past 1 MiB). For the check it gives the
defect-line count. It copies no tool output, since a defect
line can name a held file. Budget, kept in `alarm-episode.json`:

- the first failure of an episode alarms;
- a changed step or result alarms again;
- the same failure alarms again only every 6 h while it lasts;
- the first clean run after an episode writes `...-alarm-cleared.md`.

**Heartbeat.** With `EXCHANGE_PULL_HEARTBEAT` set, the peer writes a heartbeat file at that
path in the tree, under `to-hl/`: a JSON object of exactly the keys `source`, `at` and `host`,
each a string, `at` an ISO 8601 time with a zone, the file at most 4 KiB. The file must pass
the hub check like any other, rule 4 included, so give it a dated name that never changes
(for example `to-hl/gates/<plane>/2026.12.01 a Peer Health.json`). An undated name is a rule 4
defect, so every check would fail and nothing would be delivered.

- **Read.** Only on a run whose check exits 0, and only when a `take in:` line names it: a held
  file is never read, by this check either. Good sets `last_at` in `heartbeat.json` in the state
  folder. Absent is recorded as missing. Anything else is malformed: another or a missing key,
  a value that is not a string, bad JSON, an `at` with no zone or more than 5 min ahead, a
  link, not a regular file, more than 4 KiB, or not the file the check passed. The open file
  must match the check's snapshot (inode, size, times) both before and after the read, so bytes
  rewritten in place during the read are malformed and never judged. It is read once, and the
  bytes judged are the bytes hashed: `last_sha256` in `heartbeat.json`. The
  heartbeat file gets no pointer and no copy: the tool reads it, no seat does.
- **Judge.** On every run that reached the pull, whatever its result. The heartbeat is stale
  when the last good one is more than 30 min old (`STALE_AFTER`), when the last read gave
  missing or malformed, or when there is no good one on record yet (cause missing).
- **Page.** While it is stale, it writes `YYYY-MM-DD-HHMM-from-exchange-pull-<peer>-heartbeat.md`
  into the inbox and runs `EXCHANGE_PULL_PAGE_CMD` with no shell, a 60 s timeout, and one
  argument: a one-line message naming the peer, the cause (stale, missing or malformed) and the
  age of the last good heartbeat. Once per stale episode, again when the cause changes, and a
  reminder every 6 h. The first fresh heartbeat after an episode sends a cleared line to the
  page command and writes `...-heartbeat-cleared.md`.
- **Page failure.** A failed file write, or a page command that fails or times out, is a run
  alarm with step `page`, and the run exits 1. The notice stays owed, so the next run sends
  both the file and the page again. When another step also failed, that step's alarm carries an
  `also failed: page` line.

**Alert files.** With `EXCHANGE_PULL_ALERT_GLOB` set (one or more `fnmatch` patterns, `:` between
them, matched case-sensitively against the file name only), a file taken in whose name matches is an
alert file. On a run whose check exits 0 it gets its pointer as usual, and one page through
`EXCHANGE_PULL_PAGE_CMD`: `exchange alert from <peer>: <file name> (<copy path>)`, both with the
escapes of § Check a tree; the copy is the one its pointer names. The page holds nothing from the
file's content: the check passed the name, and the copy is only bytes moved. Once per (path,
sha256), kept as `alert_paged` in `delivered.json`. A page that fails is a run alarm with step
`alert-page`, and the run exits 1; the pointer stays, and the next clean run pages again while the
file is the same. A held alert file never pages: on a check exit 1 nothing is delivered, and the
run's own alarm names the check step.

**Run status.** At the end of every run that took the lock, it writes `last-run.json` in the
state folder atomically: `{"at", "ok", "step", "exit"}`. `at` is the end time (UTC, with a
zone), `ok` is true only when every step passed, `step` names the failing step or is null, and
`exit` is the exit code. A run that finds the lock held, or is refused before it, writes none.
The relay watch (next section) reads it.

**Exit.** 0 clean or lock held; 1 a failed run, so systemd shows the unit failed; 2 refused to
start; 3 an alarm or cleared notice could not be written (one line on stderr, and the notice
stays owed to the next run).

**Settings**, from the environment only (the unit's EnvironmentFile). Read by: `both` units
check the key, `pull` only exchange-pull; the relay watch never reads a `pull` key as its own
setting.

| Name | Read by | What |
|---|---|---|
| `EXCHANGE_PULL_TREE` | both | the hub's tree for this peer (a folder) |
| `EXCHANGE_PULL_CMD` | pull | the pull command (a regular executable file) |
| `EXCHANGE_PULL_PRE_PUSH` | pull | the push guard, the check's term source (a regular executable file) |
| `EXCHANGE_PULL_INBOX` | both | the folder that gets pointers and alarms |
| `EXCHANGE_PULL_STATE` | both | lock, log, delivered record, alarm episode, `taken/` copies (a folder outside the tree) |
| `EXCHANGE_PULL_PEER` | both | the peer's slug |
| `EXCHANGE_PULL_TIMEOUT` | pull | optional, seconds for the pull, default 600 |
| `EXCHANGE_PULL_HEARTBEAT` | pull | optional, the heartbeat file's path in the tree, under `to-hl/` |
| `EXCHANGE_PULL_PAGE_CMD` | both | the page command (a regular executable file); needed by the relay watch, and with a heartbeat or alert patterns |
| `EXCHANGE_PULL_ALERT_GLOB` | pull | optional, alert file name patterns, `:` between them |

It refuses to start, exit 2, when a required setting is unset or empty, is relative, starts with
`~`, holds `..`, names nothing or the wrong kind of thing, or resolves through a symbolic link
(`~/.claude/skills` is one: name the real checkout); also on a peer that is not a slug or a timeout
that is not a positive number, and when `EXCHANGE_PULL_STATE` or `EXCHANGE_PULL_INBOX` lies inside
`EXCHANGE_PULL_TREE`. `EXCHANGE_PULL_HEARTBEAT` is the one path given in the tree: it is refused
when empty, absolute, starting with `~`, holding an empty part, `.` or `..`, or not under `to-hl/`.
`EXCHANGE_PULL_ALERT_GLOB` is refused when empty, holding an empty pattern, or a pattern with `/`. A
heartbeat or alert patterns without `EXCHANGE_PULL_PAGE_CMD` are refused. When the inbox is usable
it also alarms, step `config`, within the budget when the state folder is usable. Without a usable
state folder it alarms unless an alarm for this peer from the last 6 h is still in the inbox.

**Units.** `units/exchange-pull@.service` (oneshot; the settings file is
`%h/.config/exchange/pull-%i.env`, the instance being the peer) and `units/exchange-pull@.timer`
(5 min after boot, then 10 min after each run starts, not persistent);
`units/pull-settings.example` lists the settings by role. Nothing installs them: the owner
copies both units into `~/.config/systemd/user/` and enables `exchange-pull@<peer>.timer`.

## The relay watch: exchange-relay-watch

A relay that stops must not look like a quiet peer. `bin/exchange-relay-watch` checks, from its
own timer, that the pull still runs and works. It writes nothing in the tree.

**Its settings.** It reads the same settings file, but reads and checks only the `both` keys of
§ Settings: the tree, the state folder, the inbox, the peer and `EXCHANGE_PULL_PAGE_CMD`, with
the pull's refusals for those keys. It also refuses to start without `EXCHANGE_PULL_PAGE_CMD`.
A `pull` key with a bad value never stops it: a watch that shared the pull's checks would refuse
to start, and page nothing, exactly when a missing pull command or push guard stops the pull.

**Dead relay.** Any of these, with 30 min as `RELAY_STALE_AFTER`:

- `last-run.json` is missing, malformed, or its `at` is older than 30 min: the pull unit
  failed before a run finished, was disabled, or hangs;
- `last-run.json` has `ok` false: the runs keep failing;
- `.last-transfer` is missing, malformed, or older than 30 min: no pull has worked since;
- the pull would refuse its own settings (a pull command or push guard missing or not
  executable, or any other setting the pull refuses): such a pull is dead now, before its stamp
  goes stale. The cause gives the refusal, which names the setting and never its value. When the
  relay is also stale or failed, the one page names both causes.

Malformed covers bad JSON, other keys or types, a time with no zone or more than 5 min ahead,
a link, a file that is not regular, and a file that changed during the read (its inode, size or
times differ after the read from before it).

**Page.** A dead relay runs the page command with one line naming the peer, the cause and the
age, and writes `YYYY-MM-DD-HHMM-from-exchange-relay-watch-<peer>.md` into the inbox. Once per
episode, again when the cause changes, a reminder every 6 h, and a cleared line
(`...-<peer>-cleared.md`) once the relay is alive again. The episode lives in
`relay-watch.json` in the state folder, apart from the pull's files, under its own lock. A page
or file that fails exits 1 and stays owed to the next run.

**A watch that cannot start.** Exit 2 and one line on stderr, as before. When the inbox is
usable it also writes `...-relay-watch-<peer>-refused.md` there, naming the reason, within the
same budget: the refusal is the episode's cause, so a changed reason writes again, the same one
only every 6 h, and the first run that starts writes the cleared line when the relay is alive.
Without a usable state folder it writes one unless an earlier one from the last 6 h is in the
inbox. `--test-page` writes no refusal notice: whoever runs it reads stderr.

**`--test-page`.** Sends one test line through the page command and writes one
`...-relay-watch-<peer>-test.md`, then exits 0, or 1 when either fails. It reads and changes no
episode state. Use it at install to prove the page path.

**Its own unit.** `units/exchange-relay-watch@.service` (oneshot, the same settings file) and
`units/exchange-relay-watch@.timer` (7 min after boot, then every 5 min). It is not part of the
pull unit and does not depend on it, so a pull unit that failed, was disabled or hangs leaves
the watch running: a watch inside the pull timer would stop with the very thing it watches.
Nothing installs them; the owner enables `exchange-relay-watch@<peer>.timer` beside the pull's.

## The transfer stamp

Rule 2 needs the time of the last inbound transfer. The tree keeps it in `.last-transfer` at its
top: one ISO 8601 time with a zone, for example `2026-11-25T14:00:00Z`. The pull tool
(`exchange-pull` on HL) writes it on the receiving side after each transfer, and the transfer
never carries it across. Before the first transfer no file has arrived, so every file in the
inbound folder is a rule 2 defect. `AGENTS.md` is
local to each side too: it names the side, so the lint compares it with this side's text.

## What the lint does not check

- Inside `archive/` it checks only rules 1 (month folders), 7 and links; a tool moves things there.
- Files inside a data item have free names; the item folder and its manifest carry the rules.
- Rule 2 compares file times only; a new empty folder is not a defect.
- With `--terms`, rule 7 reads text files only (no NUL byte in the first 8 KB), so UTF-16 text
  and a term after a NUL near the start are not scanned. The push guard mode reads every file,
  a binary one by its printable runs (see above).
- Rule 8's shape test reads the first 8 KB: front matter with a `description:`, an opening like
  "You are a/the …" or "Your task", or the phrase "paste below this line".
