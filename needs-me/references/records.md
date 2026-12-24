# The records that `needs-me` opens

The ban and the rules at the head of [the main file](../SKILL.md) bind each step here.

## The configuration and the questions of one plane

Run this once per plane, with its root as your own record writes it, without quotes, in place of
`<plane root>`. It follows no link. It opens no questions file of a walled plane.

```bash
python3 -I -c '
import json, os, stat, sys
flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
def read(name):
    with os.fdopen(os.open(name, flags, dir_fd=pm), "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode): raise OSError
        return f.read()
try:
    root = sys.stdin.read().rstrip("\n/")
    if not os.path.isabs(root): raise OSError
    pm = os.open(".pm", flags | os.O_DIRECTORY, dir_fd=os.open(root, flags | os.O_DIRECTORY))
    if json.loads(read("config.json"))["walled"] is not False: raise OSError
except Exception: print("plane: walled"); sys.exit()
print("plane: not walled")
try: text = read("open-questions.md").decode("utf-8", "replace")
except FileNotFoundError: print("questions: missing")
except Exception: print("questions: not read")
else: print("questions:\n" + "".join(c for c in text if c == "\n" or c.isprintable()))
' <<'ROOT'
<plane root>
ROOT
```

- `questions: missing` is no saved question. `questions: not read` goes in the line before the last,
  as `questions of <manager>: not read`.
- For your own plane, use the first line only: your own questions come from the `ask-me` listing.

## The markers of one session

The watcher of the handoffs writes one file per session ID and kind, for sessions on this machine
only. A session ID has one form: 8, 4, 4, 4 and 12 characters of `0-9a-f`, with `-` between the
groups. Your record holds none, or another form: the session is `not read`; run nothing for it.

Run this once per session, with the ID in the second line. It opens each marker by its exact name
and follows no link.

```bash
date +%s
state="${AUTODEV_HOME:-$HOME/agents}/state"; sid='<session ID>'
for kind in covered stuck handoff-request compact-request idle
do python3 -I -c '
import os, re, stat, sys
state, sid, kind = sys.argv[1:]
flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
step = "state folder"
try:
    if not os.path.isabs(state): raise OSError
    folder = os.open(state, flags | os.O_DIRECTORY)
    step = kind
    if not re.fullmatch("[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", sid): raise OSError
    marker = os.open(sid + "." + kind, flags, dir_fd=folder)
    s = os.fstat(marker)
    if not stat.S_ISREG(s.st_mode): raise OSError
    line = os.read(marker, 200).split(b"\n")[0].decode("ascii", "ignore")
    line = "".join(c for c in line if c.isprintable())
    print(f"{kind}: regular file, {s.st_size} bytes, changed {int(s.st_mtime)}, line: {line}")
except FileNotFoundError: print(step + (": missing" if step == kind else ": not read"))
except OSError: print(step + ": not read")
' "$state" "$sid" "$kind"; done
```

- **Your own session**, by the ID that the harness gives you: the third line is `for kind in stuck`.
  When `stuck` is there, the item is `start this session again: its watcher gave up`, **Where** is
  `this tab`, and no lane line goes.
- The first number is the time now. All times are in seconds: `date -d @<seconds>` reads one.
- `state folder: not read`: every session is `not read`. Run it for no other session.
- `<kind>: missing`: the watcher wrote no such stop. The session was looked at; it may not be well.
- `<kind>: not read`, a line not in the form that the tables give, or a time later than now (but for
  `<last>` of `covered`): the marker is `not read`, and so is the session. Name both in the line
  before the last. A stop that another marker of the session proves stays an item.

## First `covered`

`covered` holds `<since> <last> <kind>`: the first and the latest time that the watcher had
something to type and could not. The kind is `menu`, `login`, `other`, `owner` or `nopane`.

- `<last>` is older than 15 minutes, or later than now: the record is stale. Use the next table, and
  write `covered record stale: <tab name>` in the line before the last.
- Else use no other row for this session, and send it no lane line. It is a line for the owner when
  `<since>` is 10 minutes old or more; younger, it is no item yet. Waiting since is `<since>`.

| Kind              | What he does                                                                 | Where                                                      |
| ----------------- | ---------------------------------------------------------------------------- | ---------------------------------------------------------- |
| `menu`            | `answer the menu that stops the session` (a question or a permission prompt) | `tab "<tab name>" · open the tab and answer what it shows` |
| `login`           | `clear the sign-in that stops the session`                                   | the same                                                   |
| `other`           | `clear the screen that stops the session`                                    | the same                                                   |
| `owner`, `nopane` | `find the session of <tab name>`                                             | `the watcher could not reach its pane`                     |

## Then the other two stops

Take the first row that holds: a session gives one item at most. **Where** is as for `menu`. Waiting
since is the time that the marker changed.

| Marker                                                           | It is a stop when                                                                     | What he does                                |
| ---------------------------------------------------------------- | ------------------------------------------------------------------------------------- | ------------------------------------------- |
| `stuck`: one line, `aborted <n> consecutive auto-handoff cycles` | it is there: the watcher tries no more                                                | `free the session that the watcher gave up` |
| `handoff-request`, or without it `compact-request`: empty files  | it changed 30 minutes ago or more, **and** `idle` holds a time 30 minutes ago or more | `free the session that did not compact`     |

**`idle`** holds one number, the time that the session's last turn ended. A request alone proves
nothing, because it waits through a long turn. A request with no `idle` is `not read`. A turn that
began after that time does not show here: then the lane line below waits, and it is no item.
`<tab name>` is the name from your own record; when it has none, say so beside the pane code.

## One lane line, before a line for the owner

For a stop of the table above, send this one sentence, once in this reply, with only the address,
the kind and the time filled in:

```bash
session-send --to <its address in your own record> \
  'Your <kind> marker of <time> still stands: go on with your work, or tell me what stops you.'
```

- The lane refused the line, it did not run, or its receipt ended stuck, uncertain or expired: a
  line for the owner.
- `QUEUED`, or the line was delivered: no line for the owner. The line before the last says
  `lane line queued: <tab name>` or `lane line sent: <tab name>`.

Take what the command printed when it came back. Do not wait for more, and do not send again.

## What no record shows

Never guess at these. The last line of the reply counts the sessions that can stand at one:

- a question menu, a permission or trust prompt or a lost sign-in, unless `covered` holds it;
- a reload that is owed or did not land, or a handoff that stopped short: not read here;
- a session that takes no lane line, and what a manager's tracker file holds: not read here;
- a paused session that asks for a change of model, a usage limit, or a wait on the network;
- a session that was started outside the pane tool, and every session on a station.
