---
name: needs-me
description: List what only the owner can do now, stuck sessions included, one line per item with its owner seat, place, what it blocks and how long it has waited. Use on "/needs-me", "what is needed of me", "what do you need from me", "what's waiting on me".
---

The owner asks this to act, not to read. Answer with one list. Each line is a thing only he can
do, and he looks nothing up to do it.

## 1. Collect

### Saved questions

`/needs-me` counts as the owner asking for his saved questions. Before you build the list,
collect the saved questions of every seat in scope (§3). The `ask-me` section
[PM control plane and Persona seat](../ask-me/SKILL.md#pm-control-plane-and-persona-seat) says
where they are and how to list them. Each one is an item and goes through the cut in §2. Do not
say that nothing is waiting before you have looked there.

### Stuck sessions

A session that stands at a question or a stop writes no record. So on every run, look at the screen
of each session in scope (§3). First read [the screens](references/screens.md): the commands, what
you do for each kind of screen, and when it is a line. When your plane has a session or a run on
another machine, or you cannot tell, also do [the station look](references/stations.md). This step
only adds items; §2 cuts.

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

Check each item's state now. An item you find done leaves the list in this reply.

## 3. Scope by seat

A manager session lists its own items and those of its workers: the tabs of its workspace whose
folder is its own or one of its worktrees. A Persona session lists its own items and the items of
the managers it owns and their workers, each group under its owner's name. A tab whose folder
belongs to another seat is out of scope: do not open its screen. Read another owner's guide; leave
its text as it is.

Walled work (a confidential area): open no screen, and write only the count and the owning seat, as
`<N> walled items · owner <seat>`. No walled path, project, tab name or screen text appears.

## 4. Hand off

- An item from a screen (§1) needs no guide and no menu here: its line names the tab and the key.
- Every other item that is not a decision gets a guide file, with commands or without. Reuse the
  guide file that exists for it. The line gives that file's path and copies none of its steps.
- A new guide goes in the folder that `factory-machine artifact-dir PLANE comm SEAT` prints. Name
  and deliver it as the `factory-machine` section
  [Markdown for the owner: the comm folder](../factory-machine/SKILL.md#markdown-for-the-owner-the-comm-folder)
  says. The `guide-me` skill writes it there. When `guide-me` is not installed, write it yourself,
  as numbered steps that each give the place, what to do, and what he should see.
- When the command refuses because `machine.env` is missing, use the folder that section names
  for the hub. On any other refusal (for example, a plane whose files never leave the hub), write
  no file anywhere else; the line's **Where** is `guide not placed: <the refusal line>`.
- Any other decision goes to [`ask-me`](../ask-me/SKILL.md). Its line says `menu in this tab`, and you ask
  the menu in this same reply, after the list, also for an item that you kept because you could not
  judge it.
- When your seat's job is to hand the owner steps, and its own `CLAUDE.md` says how it answers this
  question, use that form for its own items: the steps, printed. The rest of this skill holds.

## 5. Write each line

One line per item, these fields in this order:

`<owner seat> · <what he does> · <where> · remote|PHYSICAL · blocks <what> · waiting since <time>`

- **Owner seat:** one seat per step.
- **Where:** the full path of the guide file in the folder from §4, `guide not placed: ...`, or
  `menu in this tab`. For a screen: the tab's name (never only a pane code), the exact key or
  option, and, when known, what it does and your pick.
- **Waiting since:** the time from a record (the guide file, the event or message that raised the
  item) or from the screen. For an item first raised in this reply, but not found on a screen, the
  current time from `date`. Else `waiting since: no record`.

Prefix `TODAY` to an item with a deadline today, and `NEW` or `CHANGED` to an item that differs from
the last list you gave. With no earlier list, skip `NEW` and `CHANGED`.

Within each owner's group: `TODAY` items first, then the rest; in each part, the item that unblocks
the most goes first.

When the test in §2 took items off the list, add one line, also with an empty list (§6):
`<N> items the seats decide · <seat>, <seat>`.

The last line of every reply says what you looked at, a walled area as a count only:
`looked at: <n> sessions here, <machine>: <n or "no server">, ...; not read: <what, or none>`.

## 6. Empty list

One line, `Nothing is waiting on you from this seat.`, then one line on what you do next, then the
count line and the last line of §5. When something was `not read`, the first line is
`No item found in what I could read.`

## Example

```text
Heron (this seat)
1. TODAY NEW · Heron · pick which draft goes to the review board · menu in this tab · remote · blocks the board submission · waiting since 2026-12-22 09:10
2. Heron · sign in to the cloud console · ~/Dropbox/remote-work/comm/Heron/2026.12.22 a Console sign-in.md · remote · blocks the nightly backup · waiting since: no record
Wren
3. CHANGED · Wren · reseat the second disk in lab-2 · ~/Dropbox/remote-work/comm/Wren/2026.12.21 a Disk reseat.md · PHYSICAL · blocks the archive restore · waiting since 2026-12-21 16:40
4. NEW · Wren · let the paused session go on · tab "wren-2" · key 1 (Switch model; my pick) or 2 (stay) · remote · blocks the archive index · waiting since: no record
2 walled items · owner Finch
3 items the seats decide · Heron, Wren
looked at: 5 sessions here, LMF: 2, OL: no server; not read: 2 walled sessions
```

Done when every session in scope was looked at or is `not read`, every item names its owner, its
place and what it blocks, and no item is something you could have done yourself.
