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

This skill has no transport. Nothing here copies, syncs or schedules.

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
  silently. It never prints a term: a path that holds a term or a secret value prints with that
  part as `[withheld]`.
- `--terms FILE`: one term per line, matched as a whole word in any case; a line `re:<regex>` is
  a regex. `#` starts a comment.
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

## The transfer stamp

Rule 2 needs the time of the last inbound transfer. The tree keeps it in `.last-transfer` at its
top: one ISO 8601 time with a zone, for example `2026-11-25T14:00:00Z`. The transport, when it
exists, writes it on the receiving side after each transfer and never carries it across. Until
then no file has arrived, so every file in the inbound folder is a rule 2 defect. `AGENTS.md` is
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
