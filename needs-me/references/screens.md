# Look at the sessions here

Three commands of the `herdr` skill, each as its own Bash call:

- `herdr pane list --workspace <id>`: the panes, each with its terminal ID;
- `herdr tab list --workspace <id>`: the tab names;
- `herdr pane read <pane> --source visible --lines 40`: one screen.

**Which `<id>`:** the part of your own pane ID (`$HERDR_PANE_ID`) before the colon. A Persona also
takes the workspace of each manager in its scope, in the same way, from the manager's pane ID in its
own records: one call of each list per workspace. Take no other workspace, also not to find a pane
that moved.

**Never read a list without `--workspace`**, and use no other herdr list: it prints the folder and
the tab name of every session on the machine into yours, also those of a confidential area.

These are `not read`: a manager with no pane ID on record, a workspace whose call fails, and,
outside herdr, every session in your scope.

## Whose pane it is

A pane can sit in your workspace, or in your plane's own folder, and belong to another seat. Your
own pane is yours: count it as looked at, with no read of its screen. A Persona's managers are the
ones whose plane names it. For every other pane, read its owner record from the session lane: one
file per pane, by its exact name, with `:` written as `%3A`. For pane `w4:p9`:

```bash
cat "${AUTODEV_HOME:-$HOME/agents}/lane/registry/owned.w4%3Ap9.json"
```

Read a record only for a pane that your own list showed, and never list that folder.

- **In scope, read its screen:** the record's `owner.pane` is your pane ID (for a Persona: also that
  of a manager in its scope), and its `terminal` is the terminal ID that the pane list shows for
  this pane now.
- **Not in scope:** there is no record ("No such file", for a path that starts with `/`), it names
  another owner, or its `terminal` differs. Open no screen and give no name or folder: the last line
  counts it, as `not read: <n> (other owner)`.
- **Not known:** the record cannot be read: any other error, no valid JSON, or an error for a path
  that does not start with `/`. The same, but `<n> (owner record not readable)`.

Do this check before every screen read, with a new pane list for a second look: a pane can move or
change hands. The `session-lane` skill, section "Answer a menu in a pane you own", says who writes
the record.

A walled session that is in your scope is a count: open no screen of it.

## The screens

Judge by the last rows, never by the status word: `idle` and `done` prove nothing. A session at work
is no item.

| On the screen                                                          | What you do first                                                                               | A line for the owner when                    |
| ---------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- | -------------------------------------------- |
| A question menu                                                        | Answer your own worker or manager by the owner answer, if you may                               | The question needs one of the seven things   |
| A permission or trust prompt                                           | Read what it asks for. Never answer it to get past a guard                                      | It asks for access, or you may not answer it |
| "Session paused" (a model safeguard stop with a choice of model)       | Nothing: a change of model is the owner's                                                       | Always                                       |
| "Waiting for API response", no change between two looks a minute apart | One lane line, or your own way to restart your own worker                                       | You cannot free it                           |
| Sign-in or expired login                                               | Nothing                                                                                         | Always                                       |
| Usage limit                                                            | Read the reset time from the screen. A reset within a day is a wait, not an item                | The limit needs money or another account     |
| A compact or handoff that was asked for and did not land               | Your own session: file the request again by the `handoff` skill. Another session: one lane line | Your own way failed                          |
| An empty prompt, but the session's work is open                        | One lane line with the next step, or restart your own worker                                    | Your own way failed                          |

- **Lane line, owner answer:** both are `session-send`, by the `session-lane` skill. Its section
  "Answer a menu in a pane you own" says who may answer. A menu that needs none of the seven and
  that you may not answer goes, as one lane line, to the seat that may. When there is no such seat,
  or the answer is refused, it is a line: a refused step is the owner's.
- **Your own way failed** when the screen is the same a minute after it, also when the lane said
  `QUEUED`: the lane holds a line for a pane that is busy or in a handoff cycle. Then only the
  owner's hands are left, which is one of the seven, so the mandate test keeps the item.
- **The count of items the seats decide** takes each menu that you answered. It does not take a
  session that you freed by a lane line or a restart.
- **Typed text that was not sent** is the owner's draft, whatever else is on the screen. Leave it,
  send that pane nothing, and write no line for it.
- **Any other screen that waits for a key** is a line: `screen not known`, and its last row as it
  stands. Do not guess what it wants, give no pick, and press nothing.

These you cannot see, here or on a station: an agent that was started outside herdr (only the
process look of a station counts those), a session on a machine that is off, text that scrolled
away, and the screen of a walled session.
