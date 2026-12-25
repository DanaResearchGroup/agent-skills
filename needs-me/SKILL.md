---
name: needs-me
description: List what only the owner can do now, one line per item with its owner seat, place, what it blocks and how long it has waited. Use on "/needs-me", "what is needed of me", "what do you need from me", "what's waiting on me".
---

The owner asks this to act, not to read. Answer with one list. Each line is a thing only he can
do, and he looks nothing up to do it.

From the call to the last line, read no screen and run no pane tool command, also not through
another skill. The last line says so (§5).

## 1. Collect saved questions

`/needs-me` counts as the owner asking for his saved questions. Before you build the list, collect
them for every seat in scope (§3). Each one is an item and goes through the cut in §2. Do not say
that nothing is waiting before you have looked there.

- **Your own.** The `ask-me` section
  [PM control plane and Persona seat](../ask-me/SKILL.md#pm-control-plane-and-persona-seat) says
  where they are and how to list them.
- **A manager that you own.** When your own record calls its plane walled, open nothing of it (§3).
  Else run this command with `config.json`. Only when it prints `open`, run it again with
  `open-questions.md` as the last word. Read both files in no other way. The plane's root is the
  one that your own record names:

```bash
python3 -I -c 'import json, os, stat, sys
root, name = sys.argv[1].rstrip("/"), sys.argv[2]
flags, most = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, 1 << 20
def read():
    if os.path.realpath(root) != root: raise OSError
    if name not in ("config.json", "open-questions.md"): raise OSError
    d = os.open(root, flags | os.O_DIRECTORY)
    d = os.open(".pm", flags | os.O_DIRECTORY, dir_fd=d)
    q = os.open(name, flags, dir_fd=d)
    s = os.fstat(q)
    if not stat.S_ISREG(s.st_mode) or s.st_size > most: raise OSError
    text = os.fdopen(q, "rb").read(most + 1)
    if len(text) > most: raise OSError
    return text
if name == "config.json":
    try: is_open = json.loads(read())["walled"] is False
    except Exception: is_open = False
    sys.exit(print("open" if is_open else "walled"))
try: text = read().decode("utf-8", "replace")
except FileNotFoundError: sys.exit("missing")
except Exception: sys.exit("not read")
print("".join(c for c in text if c == "\n" or c.isprintable()))' '<plane root>' config.json
```

The first run prints one word, `open` or `walled`, and nothing else of that file. The second prints
the saved questions. `missing` means no saved question. `not read` (a link, another kind of file, no
right to read, over 1 MiB) goes into the reply as `questions of <manager>: not read` (§5): try no
second way. Run no helper for another seat.

## 2. Cut

Before you list, run [the mandate test](../framing-decisions/SKILL.md#the-mandate-test) on each
item, for the seat that owns it. An item stays when it needs one of the seven things that only the
owner has: a password, a sign-in, a secret and a command your sandbox cannot run are all "access and
guards". It also stays when no seat owns it and the choice is the user's, and when you cannot judge
it, even if it can be undone: a wrong cut hides a real request.

An item that needs none of the seven leaves the list, and §5 counts it. Do or decide your own, log
it, then remove its saved question. A question filed in a plane's record goes to the Persona that
owns the plane; with no such Persona, it stays on the list. Leave another seat's item and its saved
question to that seat.

Check the state of each item of your own now. An item you find done leaves the list in this reply.

## 3. Scope by seat

A manager session lists its own items. A Persona session lists its own items and the items of the
managers it owns, each group under its owner's name. Do not open another owner's guide: print its
path as the question gives it.

A plane is walled (a confidential area) unless the command of §1 prints `open` for it. Your own
record can also call it walled, and nothing takes that away. Of a walled plane that is not your own
open nothing more. Write only the count (§5): no walled path, project, seat or name appears.

## 4. Hand off

- Every item of your own that is not a decision gets a guide file, with commands or without. Reuse
  the guide file that exists for it. The line gives that file's path and copies none of its steps.
- A new guide goes in the folder that `factory-machine artifact-dir PLANE comm SEAT` prints. Name
  and deliver it as the `factory-machine` section
  [Markdown for the owner: the comm folder](../factory-machine/SKILL.md#markdown-for-the-owner-the-comm-folder)
  says. The `guide-me` skill writes it there. When `guide-me` is not installed, write it yourself,
  as numbered steps that each give the place, what to do, and what he should see.
- When the command refuses because `machine.env` is missing, use the folder that section names
  for the hub. On any other refusal (for example, a plane whose files never leave the hub), write
  no file anywhere else; the line's **Where** is `guide not placed: <the refusal line>`.
- A decision of your own goes to [`ask-me`](../ask-me/SKILL.md). Its line says `menu in this tab`,
  and you ask the menu in this same reply, after the list, also for an item that you kept because
  you could not judge it.

## 5. Write each line

One line per item, these fields in this order:

`<owner seat> · <what he does> · <where> · remote|PHYSICAL · blocks <what> · waiting since <time>`

- **Owner seat:** one seat per step.
- **Where:** the full path of the guide file in the folder from §4, `guide not placed: ...`,
  `menu in this tab`, or, for another seat's item, the path that its question names, else
  `ask <seat>`.
- **Waiting since:** the time from a record (the guide file, the event or message that raised the
  item). For an item first raised in this reply, the current time from `date`. With no record,
  write `waiting since: no record`.

Prefix `TODAY` to an item with a deadline today, and `NEW` or `CHANGED` to an item that differs from
the last list you gave. With no earlier list, skip `NEW` and `CHANGED`.

Within each owner's group: `TODAY` items first, then the rest; in each part, the item that unblocks
the most goes first.

After the list, also after an empty one (§6), these lines in this order:

1. when the test in §2 took items off: `<N> items the seats decide · <seat>, <seat>`;
2. for each manager whose questions file gave an error: `questions of <manager>: not read`;
3. when you own managers that are open: `questions filed in the records of <manager>, <manager>: not
   read, ask them there`;
4. when there are walled planes: `<N> walled planes: not read`;
5. always, last: `screens not read: <N> sessions on my record can wait on a menu not listed here`.

## 6. Empty list

One line, `Nothing found in the records of this seat.`, then one line on what you do next, then the
lines of §5.

## Example

```text
Heron (this seat)
1. TODAY NEW · Heron · pick which draft goes to the review board · menu in this tab · remote · blocks the board submission · waiting since 2026-12-22 09:10
2. Heron · sign in to the cloud console · ~/Dropbox/remote-work/comm/Heron/2026.12.22 a Console sign-in.md · remote · blocks the nightly backup · waiting since: no record
Wren
3. CHANGED · Wren · reseat the second disk in lab-2 · ~/Dropbox/remote-work/comm/Wren/2026.12.21 a Disk reseat.md · PHYSICAL · blocks the archive restore · waiting since 2026-12-21 16:40
3 items the seats decide · Heron, Wren
questions of Finch: not read
questions filed in the records of Wren, Finch: not read, ask them there
1 walled planes: not read
screens not read: 4 sessions on my record can wait on a menu not listed here
```

Done when every item names its owner, its place and what it blocks, no item is something you could
have done yourself, and the last line is there.
