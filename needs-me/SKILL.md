---
name: needs-me
description: List what only the owner can do now, stuck sessions from records, one line per item. Use on "/needs-me", "what is needed of me", "what do you need from me", "what's waiting on me".
---

The owner asks this to act, not to read. Answer with one list of what only he can do. He looks
nothing up to do it.

## 1. Collect

### Saved questions

`/needs-me` counts as the owner asking for his saved questions. So first collect those of every
seat in scope (§3), each an item for §2. The `ask-me` section
[PM control plane and Persona seat](../ask-me/SKILL.md#pm-control-plane-and-persona-seat) says
where they are and how to list them. A seat that is neither reads its own questions file.

An entry whose menu its record calls still **open** in a pane is that tab's item: its line says to
answer it in that tab. Ask no second menu; do not remove the entry.

### Stuck sessions

**Records only.** Here you run no pane tool command, read no screen and open no connection to a
station. Open a record only by its exact name, built from an ID that your own record holds. Never
list, glob or search the state folder, a lane folder or another seat's folder. A record that is
missing, unreadable, a link, or not in the form that its table gives is `not read`: make no guess.
One exception: a marker that is missing is no stop on record, so that session was looked at.

**Which sessions:** those of §3. Take from your own record the pane ID of each and, when it is
there, the session ID. Your own session ID is the one that the harness gives you.

For each, go through [the records](references/records.md): read that file first. It says what you
do yourself before a stop becomes a line, and which stops no record shows.

## 2. Cut

First run [the mandate test](../framing-decisions/SKILL.md#the-mandate-test) on each item, for the
seat that owns it. An item stays when it needs one of the seven things that only the owner has: a
password, a sign-in, a secret and a command your sandbox cannot run are all "access and guards". It
also stays when no seat owns it and the choice is the user's, and when you cannot judge it, even if
it can be undone: a wrong cut hides a real request.

An item that needs none of the seven leaves the list, and §5 counts it. Do or decide your own, log
it, then remove its saved question. A question filed in a plane's record goes to the Persona that
owns the plane; with none, it stays on the list. Leave another seat's item and its saved
question to that seat.

Then ask of each item left: what stops, or which date is missed, without the owner? When nothing
does, it gets no line, guide or menu, and its saved question stays saved: §5 counts it.

Check each item's state now, from its record: a done one leaves the list.

## 3. Scope by seat

Scope is ownership, never the folder. A manager lists its own items and those of its workers: the
sessions that its own dispatch record holds, here or on a station. A Persona lists its own items,
those of the managers whose plane names it, and those of their workers, each group under its
owner's name. Any other seat lists its own. Do not open or name any other session. Read another
owner's guide, but leave its text.

Walled work (a confidential area) in your scope: write only `<N> walled items · owner <seat>`: no
walled path, project or tab name. For a session that your own record calls walled, read no marker,
ask the lane nothing, and count it only. Only a seat that hands the owner steps prints its own, in
its own tab (§4). Every copy that leaves the tab (a file, a lane line, another seat's reply) has the
count only.

## 4. Hand off

- An item from a session's record (§1, stuck sessions) needs no guide or menu here.
- Every other item that is not a decision gets a guide file, also without commands. Reuse one that
  exists. The line gives only its path.
- A new guide goes in the folder that `factory-machine artifact-dir PLANE comm SEAT` prints. Name
  and deliver it by
  [Markdown for the owner: the comm folder](../factory-machine/SKILL.md#markdown-for-the-owner-the-comm-folder).
  The `guide-me` skill writes it; without it, numbered steps, each with the place, what to do and
  what he should see.
- When the call refuses, or your seat is no plane and no Persona: only where
  `factory-machine get MACHINE` prints `HL`, use the folder that section names for HL. Elsewhere
  write no file: **Where** is `guide not placed: <the refusal, or no delivery route>`.
- Any other decision goes to [`ask-me`](../ask-me/SKILL.md), also one that you could not judge. Its
  line says `menu in this tab`; ask it after the list.
- When your seat's job is to hand the owner steps, the form that its own `CLAUDE.md` gives for this
  question wins in your own tab, for your own items, walled ones too.

## 5. Write each line

Fields, in order:

`<owner seat> · <what he does> · <where> · remote|PHYSICAL · blocks <what> · waiting since <time>`

- **Owner seat:** one seat per step.
- **Where:** the full path of the guide file, `guide not placed: ...`, or `menu in this tab`. For a
  session's record: the tab's name from your own record, then `open the tab and answer what it
  shows`. Name no key and no option: nobody read the screen.
- **Waiting since:** the time from a record (the guide file, the marker, the event or message that
  raised the item). For an item first raised in this reply, with no record, the current time from
  `date`. Else `waiting since: no record`.
- **Blocks:** what stops, or the date missed; never "nothing".

Prefix `TODAY` to an item with a deadline today, and `NEW` or `CHANGED` to one that differs from the
last list you gave.

Within each owner's group: `TODAY` items first; in each part, what unblocks the most first.

After the list, add one count line for each test in §2 that took items off:
`<N> items the seats decide · <seat>, <seat>`, then `<N> items wait without blocking`.

Every reply ends with these two lines:

1. `looked at by record: <n> sessions here; not read: <what, or none>`. Then, for each machine of
   `factory-machine get PEERS`: `<machine>: not read (no screen look)` where your own record names a
   session or a run, else `<machine>: not looked at (no record of ours there)`.
2. `screens not read: <N> sessions not checked by screen`. N counts every session in scope but your
   own, walled ones and those on a station included. It stands also with N = 0.

## 6. Empty list

`Nothing is waiting on you from this seat.`, or, when something was `not read`,
`No item found in what I could read.` Then one line on what you do next, the count lines and the
two last lines of §5.

## Example

Heron, a Persona, owns the managers Wren and Finch. Wren has two workers. Finch's work is walled.

```text
Heron (this seat)
1. TODAY NEW · Heron · pick which draft goes to the review board · menu in this tab · remote · blocks the board submission · waiting since 2026-12-22 09:10
Wren
2. NEW · Wren · free the session that did not compact (last stop: dialog guard refused) · tab "wren-2" · open the tab and answer what it shows · remote · blocks the archive index · waiting since 2026-12-22 07:40
3. NEW · Wren · clear the sign-in that stops the session · tab "wren-3" · open the tab and answer what it shows · remote · blocks the figure set · waiting since 2026-12-22 08:55
2 walled items · owner Finch
3 items the seats decide · Heron, Wren
looked at by record: 4 sessions here; not read: walled 1; LMF: not read (no screen look); OL: not looked at (no record of ours there)
screens not read: 4 sessions not checked by screen
```

Done when every session in scope was looked at by record or is `not read`, every line has all its
fields, both last lines stand, and no item is something you could have done yourself.
