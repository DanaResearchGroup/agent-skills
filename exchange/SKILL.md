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

A tree made before `comm/<seat>/` was allowed has an `AGENTS.md` that does not name it. Re-run
`exchange-init` on that tree: it re-writes `AGENTS.md`, so it names the new rule.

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
| 2 | could not run: bad arguments, a missing or bad planes file or term source, a bad stamp, a file the content screen cannot read whole |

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
- Under `artifacts/<plane>/`, besides file items and `show-me/`, the lint accepts one more
  shape: `comm/<seat>/<YYYY.MM.DD x Title Case Name>.md`, where a seat's Markdown for the owner
  goes (`factory-machine artifact-dir PLANE comm SEAT`). `<seat>` is one path segment by
  factory-machine's own seat rule, loaded from `factory-machine/bin/factory-machine` beside this
  skill (missing, the lint cannot run on a tree with `comm/`: exit 2). Inside `<seat>/` only
  regular files with an A5 name ending in exactly `.md` pass, each checked as a file item (size,
  and on `to-hl/` rule 8). A file directly in `comm/`, a bad seat name or a folder in `<seat>/`
  is rule 1; another name or extension is rule 4; a link, pipe or device is rule 1 as anywhere.

## Rule 7 through the push guard

By ruling, no second copy of the term list may exist, and a peer holds none. So
`--terms-via-push-guard PRE_PUSH` uses the push guard's own term list. The lint holds no term.
Give the guard's path by this flag; the lint never guesses it. A leading `~` is expanded and a
relative path is from the working folder; a bare name is not looked up on `PATH`.

- **Names** go to the guard's match mode (`pre-push --match-lines always -`; contract: the
  `push-guard` skill, § match mode), on stdin, in batches of 2000 lines or 1 MiB of UTF-8, each
  distinct line once. Nothing goes as an argument. Names are few and short, so the guard's
  speed (about 1 ms per line per term) does not matter here.
- **Content** goes to the content screen, `exchange-screen` beside the lint (next section), in
  one call over every regular file in the tree, text or not: one pass per file. A file the
  screen says hits is `rule 7: <path>: a listed term in the content`. The screen reads the same
  patterns file the guard reads (`PUSH_GUARD_PATTERNS`, else
  `~/.config/push-guard/patterns.conf`), so the lint and the guard judge with one list.
- Secret shapes are still sought in text files only (no NUL byte in the first 8 KB), line by
  line.
- It fails closed: exit 2 when the guard is missing or not executable, exits other than 0 or 1,
  gives a garbled or missing verdict, a verdict count other than the line count, an exit that
  disagrees with its verdicts, or runs over `--push-guard-timeout` seconds per call (default
  300). So it does when the screen exits 2 (a file it cannot screen whole, a bad patterns file),
  gives a row it cannot parse, an exit that disagrees with its rows, or runs over
  `--screen-timeout` seconds (default 3600). One guard call with no line runs first, so a guard
  that cannot read its terms fails at once.
- The lint discards the guard's and the screen's stderr, so a term file path, a sha line, or a
  path a refusal names never prints.
- The guard says only whether a line hits, not where. To mask a hit, the lint asks again on ever
  smaller pieces: path parts, then words, then runs of letters and digits. A hit inside one
  word prints as in `--terms` mode (`to-[withheld]/`); a term across pieces withholds the whole
  piece.

## The content screen: exchange-screen

```bash
~/.claude/skills/exchange/bin/exchange-screen <file or folder>...
```

It checks every byte that would cross against the push guard's `[always]` terms, raw and
decompressed, at grep speed: a 926 MB tar of 23,573 members took about 50 s on HL. A folder
stands for its regular files, walked in sorted order.

| Exit | Meaning |
|---|---|
| 0 | clean |
| 1 | a term hits; one stdout line per hit line: `<path>: term <index>: layer <dotted numbers>: line <n>` |
| 2 | refused: a file or a layer it cannot screen whole, or a bad patterns file; never a pass |

- **Terms.** The `[always]` section of the guard's patterns file, parsed as `pre-push` parses
  it: sections, `#` comments, values trimmed by the same `sed` in the caller's locale, a term
  that matches the empty line or that grep cannot read refused (checked in each locale below).
  The file is hashed before and after the read, and a change refuses, as `--match-index` does;
  stderr gets `exchange-screen: terms sha256 <hex>`. The terms reach grep only through a pipe
  (`-f /dev/fd/N`): never an argument, a file or a log. It parses the file itself rather than
  asking `pre-push`, which has no interface that hands its parsed list over without printing it.
- **Matching.** As `pre-push --match-lines always` judges a line: NUL bytes removed, each line
  matched by GNU grep as a case-insensitive ERE, and a hit only where a term matches non-empty
  text. One `grep -E -a -i -n -f` per locale reads each stream. Case folding differs by locale
  (`.` matches a byte that is not UTF-8 only in C; `ſ` folds to `s` only in UTF-8), so it runs in
  the caller's locale, in C and in C.UTF-8, and a line hits if it hits in any of them. For each
  hit line it then asks grep, term by term, which term is first to match non-empty text there:
  the index `--match-index` prints. A hit line over 1 MiB, or past 64 MiB of hit lines per grep,
  prints index 0: a hit whose term was not resolved.
- **Layers.** Found by magic bytes, never by name, and followed to `--max-depth` (default 8):

  | Layer | What it screens | Numbered |
  |---|---|---|
  | any file | its raw bytes | `0` |
  | gzip, bzip2, xz, zstd stream | the stream decompressed (each concatenated stream) | `<layer>.1` |
  | tar (`ustar` magic) | each member's name, link name, owner, group and pax headers, one per line; each member's contents | `<layer>.0`, `<layer>.<member>` |
  | zip | the archive comment, each member's name, comment and extra field; each member's contents | `<layer>.0`, `<layer>.<member>` |
  | SQLite file | its dump text, from Python's `Connection.iterdump()` on a read-only, immutable open (`mode=ro&immutable=1`); every value of every table, one per line, as sqlite3 reads it (a number in decimal), since the dump writes a BLOB as hex, ends a TEXT value at its first NUL (`quote()`) and skips generated columns and internal tables such as `sqlite_stat4`; a value that is itself a layer is opened too; `sqlite_master` (each entry's type, name, table name and SQL, TEXT or BLOB, since a BLOB SQL parses only up to its first NUL) and every table's column names, one per line, a field that is itself a layer opened too | `<layer>.1`, `<layer>.2`, `<layer>.2.<value>`, `<layer>.3`, `<layer>.3.<field>` |

  A file `x.tar.gz` thus has `0` (its raw bytes), `0.1` (the tar), `0.1.0` (the member names)
  and `0.1.<k>` (member k). Members count from 1 in archive order. A SQLite file's dump catches
  a term that overflow pages split across pages the raw bytes keep apart. The dump comes from
  `iterdump()`, not the `sqlite3` shell: it needs no binary that HL has only in a conda
  environment, it reads the same open file, and it keeps a TEXT value's newlines as they are
  (`quote()`), so its lines are the value's lines, as pre-push would see them.
- **Sidecars.** A file that is itself a SQLite file has its `-wal`, `-shm` and `-journal`
  files, where they exist beside it, screened raw as files of their own, even when only the DB
  was given. One that cannot be screened (a link, unreadable, refused) refuses the DB too:
  `<db path>: a sidecar file (-wal, -shm, -journal) cannot be screened`.
- **Members.** Each tar or zip member must be text (valid UTF-8 with no NUL byte; empty counts)
  or a SQLite file (by magic), judged by what it decompresses to through gzip, bzip2, xz and
  zstd. Any other member (an image, a binary, an archive) still gets screened, but the file
  refuses (exit 2), with one stderr line per such member: `exchange-screen: refused: <path>:
  layer <layer>: a member that is neither text nor SQLite (member <k>, <size> bytes, name
  <name>)`. The size is the member's size in the archive. The name prints only when its own
  lines in the listing (`<layer>.0`) hit no term; otherwise it prints as `[withheld]`.
- **Members that hold data they should not.** A zip folder entry (a name ending in `/`) and a
  tar member of a type Python's `tarfile` does not know (it skips such a member's data) are
  read too, and when they hold any byte, the bytes are screened and the file refuses, named as
  above: `a folder entry that holds data` or `a member of a type it does not know, that holds
  data` in place of `a member that is neither text nor SQLite`. An empty folder entry passes,
  stored or deflated. A tar link, folder or device that holds data refuses as a bad header:
  `tarfile` reads its data blocks as the next header.
- **Fail closed.** It refuses (exit 2) a truncated or corrupt layer (a tar cut inside a member, at a
  member boundary with no end-of-archive block, or inside a header; a stream that ends early or has
  bytes after it other than NUL padding; a SQLite file that fails `PRAGMA quick_check`), a SQLite
  file, or one inside a layer, with free pages (`PRAGMA freelist_count` above 0: sqlite3 never reads
  them, and a deleted record's overflow chain there can split a term across pages that are not
  adjacent; `VACUUM` it before sending), a tar with any byte but zero after its end-of-archive block
  (`tar -i` would read on), a zip with a byte that no member (local header, data, data descriptor),
  central directory or end record holds (a streaming reader would find a member the directory does
  not list), a zip member whose stream holds more or fewer bytes than its header states (it is read
  to the stream's end, past the stated size), an encrypted zip member, a format it cannot open (7z,
  RAR, LZ4, lzip, `.Z`, lzop, cabinet, gzip with a method other than deflate), a layer that expands
  past `--max-ratio` (default 1000, once past 1 MiB) or a file whose layers expand past
  `--max-expand` bytes (default 32 GiB), a nested zip or SQLite file over `--max-spool` bytes
  (default 512 MiB; it is read into memory), nesting past `--max-depth` (every limit refuses; none
  skips), a link or other non-regular file, a read error, and a file that changed while it was read
  (same device, inode, size and times before the first read and after the last).
- **Output.** A hit names the caller's own path, the term's index and numbers only. It never
  prints a term or matched text. The one name from inside an archive it prints is a refused
  member's, and only one that hits no term (§ Members); any other refusal names the path and
  the layer by number. A file prints its first 100 hit lines, then `<path>: <n> more hits`.
  `--machine` prints `hit<TAB><file ordinal><TAB><index><TAB><layer><TAB><line>` (and
  `more<TAB><ordinal><TAB><n>`) instead; `--files0-from FILE` (`-` for stdin) reads a
  NUL-separated path list. The lint uses both.
- **Limits.** Compression that does not start a layer is screened only as raw bytes: deflate streams
  inside a PDF, HDF5 chunks, git packs, a `.deb`'s members, LZMA-alone files, and a tar with no
  `ustar` magic (old v7). A SQLite file's WAL file is screened raw, not as pages. A locale other
  than the caller's, C and C.UTF-8 (Turkish dotless i, for example) is not modelled. Every byte is
  screened, so in compressed or random bytes a short term can hit by chance; that is a hit, never a
  skip.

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

### Collect a peer's comm files: exchange-collect-comm

A peer's Markdown for the owner arrives in `to-hl/artifacts/<plane>/comm/<seat>/`. To copy it to
where the owner reads it on HL, run by hand (no timer runs it):

```bash
~/.claude/skills/exchange/bin/exchange-collect-comm ~/exchange/lmf
```

- It runs `exchange-pull-check` on the tree itself (`--peer`, `--planes`, `--terms`,
  `--terms-via-push-guard` and `--push-guard-timeout` pass through) and reads it by the rules
  above, more strictly: an exit other than 0 or 1, a line that is neither a defect line nor a
  `take in:` line that decodes, a defect line after a `take in:` line, stderr text other than
  the exit-1 summary alone, or a tree that changed while the check ran copies nothing.
- It copies only files a `take in:` line names that lie at
  `to-hl/artifacts/<plane>/comm/<seat>/` in the lint's comm shape (§ Check a tree), to
  `${COMM_DIR:-~/Dropbox/remote-work/comm}/<seat>/<same name>`, the folder
  `factory-machine artifact-dir PLANE comm SEAT` names on HL (its own `comm_root`; `COMM_DIR`
  must be absolute). Other `take in:` files are left alone.
- Each file's kind, size, inode and times are recorded before the check runs. The source is
  opened part by part with `O_NOFOLLOW`, and `fstat` on the open file must show a regular file
  with that size, inode and times, before and after the copy, which reads from that descriptor.
- The target is made with `O_CREAT | O_EXCL`, mode 0600. It may make the `<seat>` folder (mode
  0777 less the umask); a link at the seat folder or at the comm folder is never followed. A
  link *above* the comm folder is allowed on purpose (`COMM_DIR` may sit under a linked folder);
  the comm folder itself being a link is refused. A target name already there is never
  overwritten: it reports `exists:` when it holds the same bytes, and skips with exit 1
  otherwise. A copy that fails partway is removed. No source is ever deleted, moved or edited.
- The comm folder is opened once and every copy is written through that open folder, and each
  seat folder through its own open folder. Before each copy, the real path of the comm folder
  held open (`/proc/self/fd`) must equal the path's resolved form and name the same folder, and
  the wall check is judged on that real path, so the folder checked is the folder written to.
  Each copy re-checks the seat folder, before and after it: the comm folder's real path must be
  unchanged, and the seat folder held open must still be the entry `<seat>` in it (device and
  inode, the name not followed). Otherwise nothing more is copied (exit 2; files copied before
  stay), so a seat folder renamed or replaced between two files of one seat gets no more files.
- A seat walled on the hub is refused. The wall list is session-lane's,
  `${SESSION_LANE_WALLS:-~/.config/session-lane/walled-paths}` (`~` expanded, `#` comments,
  `workspace:` entries ignored). A seat is walled when its name equals the last part of a listed
  path in any of its forms (as written, `~` expanded, normalised, links resolved; any case; a
  glob in any of those last parts matches too), so a listed link to `<dir>/Ada` walls the seat
  `Ada`. It is also walled when its target folder lies at or under a listed path, normalised or
  with links resolved, or a glob in one of those forms matches the folder or a parent (case as
  the file system has it). Names and paths are compared in Unicode NFC, so a wall written in NFD
  walls the same folder. A listed path is resolved strictly, one part at a time: a part that is
  not there resolves to itself, as does all below it. A listed path whose links cannot be
  resolved (a link loop, also one met after a missing part and a `..`; a folder on the way that
  cannot be searched; a part on the way that is a file) walls every seat. A missing or
  unreadable list, or a relative entry, refuses every seat.
- It prints `copied: <source> -> <target>`, `exists: <source> -> <target>` or
  `skipped: <source>: <why>` per comm file, paths escaped as the lint escapes them. `<target>`
  is on the comm folder's real path, so it names where the file is, also when `COMM_DIR` sits
  under a linked folder.

| Exit | Meaning |
|---|---|
| 0 | every comm file the check let in is in the comm folder (copied, or already there with the same bytes), and none was held back |
| 1 | at least one comm file is not copied (walled seat, changed or linked source, other bytes at the target name, a linked seat folder, an I/O error), or the check held one back; the rest were copied |
| 2 | nothing copied: bad arguments, the check refused or its output did not read cleanly, the tree changed or is a link, the wall list is missing or bad, `COMM_DIR` not absolute, or the comm folder missing, a link, unreadable, or no longer the folder held open (found before or after a later copy, or a seat folder no longer the one held open: nothing more copied) |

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
line can name a held file. When the check's only defect line is rule 8 on the tree's own
`AGENTS.md` (the lint's line, matched whole; a withheld term in it does not match), the alarm adds
`- re-init owed:` with the `exchange-init <tree> --side hl --peer <peer>` run on HL that restores
the file. When a path in that command holds a backslash or a line end, the line gives no command
and points to the tree in `EXCHANGE_PULL_TREE` instead. The run still fails, and the pull
never runs `exchange-init` itself. Budget, kept in `alarm-episode.json`:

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

## Merge notes

- [ ] A change to `templates/AGENTS.md.tmpl` is followed by `exchange-init` on each live tree:
      on HL, `~/exchange/<peer>` with `--side hl`, and on each peer, its tree with `--side peer`.
      Until then rule 8 fails there, and the timed pull delivers nothing.

## Terms

- **Comm folder**: the folder on HL where the owner reads a peer's Markdown,
  `${COMM_DIR:-~/Dropbox/remote-work/comm}`, one `<seat>/` folder in it per seat
  (`factory-machine artifact-dir PLANE comm SEAT`). `exchange-collect-comm` copies into it. In a
  tree, `artifacts/<plane>/comm/<seat>/` is where those files wait.
- **Wall list**: session-lane's machine file of walled paths and workspaces,
  `${SESSION_LANE_WALLS:-~/.config/session-lane/walled-paths}`. `exchange-collect-comm` refuses a
  seat it walls (§ Collect a peer's comm files).

## What the lint does not check

- Inside `archive/` it checks only rules 1 (month folders), 7 and links; a tool moves things there.
- Files inside a data item have free names; the item folder and its manifest carry the rules.
- Rule 2 compares file times only; a new empty folder is not a defect.
- With `--terms`, rule 7 reads text files only (no NUL byte in the first 8 KB), so UTF-16 text
  and a term after a NUL near the start are not scanned. The push guard mode screens every byte
  of every file, raw and decompressed (§ The content screen).
- Rule 8's shape test reads the first 8 KB: front matter with a `description:`, an opening like
  "You are a/the …" or "Your task", or the phrase "paste below this line".
