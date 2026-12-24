# Look at the sessions here

Three commands of the `herdr` skill, each as its own Bash call: `herdr pane list` (the folder of
each pane), `herdr tab list` (the tab names), `herdr pane read <pane> --source visible --lines 40`
(one screen). Outside herdr, or when a call fails, those sessions are `not read`.

Count a walled session from the pane list and do not open it. The wall list is the `session-lane`
skill's.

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
  owner's hands are left, which is one of the seven, so §2 keeps the item.
- **The count of items the seats decide** takes each menu that you answered. It does not take a
  session that you freed by a lane line or a restart.
- **Typed text that was not sent** is the owner's draft, whatever else is on the screen. Leave it,
  send that pane nothing, and write no line for it.
- **Any other screen that waits for a key** is a line: `screen not known`, and its last row as it
  stands. Do not guess what it wants, give no pick, and press nothing.

These you cannot see, here or on a station: an agent that was started outside herdr (only the
process look of a station counts those), a session on a machine that is off, text that scrolled
away, and a session of a walled area.
