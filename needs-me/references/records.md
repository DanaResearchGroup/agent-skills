# Stuck sessions, from records

The rule on what you may open is in [the main file](../SKILL.md#stuck-sessions). It binds each step
here.

## Markers of the handoff watcher

The watcher writes one file per session ID and kind, in `${AUTODEV_HOME:-$HOME/agents}/state/`, for
sessions on this machine only. Use only a session ID that your own record holds and that has no
character outside `A-Za-z0-9._-`. Ask for each file by its full name, one call per file:

```bash
LC_ALL=C stat -c '%F, %s bytes, %Y' -- "${AUTODEV_HOME:-$HOME/agents}/state/<sid>.compact-request"
```

- First ask the same way for the `state` folder itself. When it does not answer, every session is
  `not read`.
- `No such file or directory` for a marker is the usual case: the watcher wrote no such stop. The
  session counts as looked at by record. It is never proof that the session is well.
- Any other error, or a type other than a regular file, is `not read`. Do not open a link.
- `%Y` of a request or a reload is the time that the stop began, in seconds: its age is `date +%s`
  less that number, and it is also the item's waiting since.

| The stop                                                         | Its record                                                                              | What you do first                                                                                        | A line for the owner when |
| ---------------------------------------------------------------- | --------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------- | ------------------------- |
| A compact or handoff that was asked for and did not land         | `<sid>.compact-request` or `<sid>.handoff-request`: an empty file older than 30 minutes | Your own session: file the request again by the `handoff` skill. Another session of yours: one lane line | Your own way failed       |
| A reload that is owed: the compact landed, the next step did not | `<sid>.reload-pending`: a file of one line, older than 30 minutes                       | Your own session: `handoff load`, then go on. Another session of yours: one lane line                    | Your own way failed       |
| A menu or a sign-in that kept the watcher from typing            | `<sid>.covered`: one line, `<since> <last> <kind>`, both times in seconds               | Nothing: send no line, and take no other row of this table for the session                               | See below                 |
| A menu that the lane withdrew after 30 minutes                   | Your saved questions (main file, §1)                                                    | Say that it is saved. It is that one item already: write no second one                                   | By §2, as saved question  |

**`covered`:** a line for the owner when the kind is `menu`, `login` or `other`, `<since>` is 10
minutes old or more, and `<last>` is at most 15 minutes old. An older `<last>` is no proof that it
still stands: take the other rows. The kinds `owner` and `nopane` mean that the pane is gone or not
that session's: your own record is stale, and it is no item. The record does not say which menu: a
question or a permission prompt. Waiting since is `<since>`. The watcher writes this record only
when it had something to type, so most menus leave none.

For a compact, handoff or reload that did not land, also ask for `<sid>.last-abort`. When it is a
regular file, read its first line only: `<seconds> <why>`, the last reason that the watcher stopped
short. Put the reason in the line for the owner. It names what the watcher saw then, not what the
screen shows now.

**Your own way failed** when the tool refused your step, or when the same marker, with its old time,
is still there a minute after your lane line, also when the lane said `QUEUED`. For your own
session: when the request was refused, or when you filed it again for this stop before. Then only
the owner's hands are left, which is one of the seven, so the mandate test keeps the item.

## Notes

- **Where** is the tab's name from your own record, never only a pane code. When your record has no
  name, say so beside the pane code.
- **A permission or trust prompt** is always the owner's, however harmless its command looks: his
  yes is access, one of the seven. Never send a line to get past one that you know of.
- **The count of items the seats decide** takes each menu that you answered. It does not take a
  session that you freed by a lane line or a restart.

## What no record shows

Never guess at these. The last line of the reply counts the sessions that can stand at one:

- a question menu, a permission or trust prompt, or a sign-in that ran out, unless `covered` holds
  it;
- a paused session that asks for a change of model;
- a session that takes no lane line, and what a manager's tracker file holds: this skill does not
  read those two records yet;
- a usage limit;
- a session that waits on the network;
- a session that was started outside the pane tool;
- every session on a station.
