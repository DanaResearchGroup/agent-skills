---
name: needs-me
description: List what only the owner can do now, stuck sessions from records, one line per item. Use on "/needs-me", "what is needed of me", "what do you need from me", "what's waiting on me".
---

The owner asks this to act, not to read. Answer with one list of what only he can do. He looks
nothing up to do it.

**Steps of another skill.** Where this text names one (`ask-me`, `guide-me`, `factory-machine`), do
only the step that is named, then come back here. Every reply ends with the two last lines of §5,
also after a refusal or an error of such a step.

## 1. Collect

### First: what is walled

Before you read anything else about another seat or session in scope (§3), split them into walled (a
confidential area) and not walled. Two sources say it: your own record, and the configuration of the
plane. Open nothing else of a plane for this test. A walled plane makes each of its sessions walled.
Only when a manager's plane is not walled, read its record: it says which of its workers are walled.
When neither source calls it walled, it is not. When you cannot read one of them, it is walled.

For a walled one, collect nothing: no saved question, no guide, no marker, no lane line. It is a
count (§3). All steps below are for those that are not walled.

### Saved questions

`/needs-me` counts as the owner asking for his saved questions. So collect your own, and those of
every other seat in scope that is not walled, each an item for §2. The `ask-me` section
[PM control plane and Persona seat](../ask-me/SKILL.md#pm-control-plane-and-persona-seat) says
where they are and how to list them: here you list only, and ask or remove nothing yet. A seat that
is neither reads its own questions file.

An entry whose menu its record calls still **open** in a pane is that tab's item: its line says to
answer it in that tab. Ask no second menu; do not remove the entry.

### Stuck sessions

**Records only.** Here you run no pane tool command, read no screen and open no connection to a
station, also not through another skill. Open a record only by its exact name, built from an ID that
your own record holds. Never list, glob or search the state folder, a lane folder or another seat's
folder. A record that is unreadable, a link, or not in the form that its table gives is `not read`:
make no guess. A marker that is missing is no stop on record: that session was looked at.

**Your own session** is no item and no act here: you are in a turn, and the watcher acts on a
request or reload marker when the turn ends.

**Which sessions:** those of §3 that are not walled. First skip each one that its record places on a
station: build no local name from its ID. For each one left, take the session ID, the tab's name and
the lane address from the record that lists it.

Then go through [the records](references/records.md): read that file first. It has the one read
command, says when a stop becomes a line, and names the stops that no record shows. The only act
that it may ask of you is one lane line, by `session-send`, to another session of your own.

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

Neither cut is for a stuck session that its records make a line for the owner: only his hands are
left. It stays, also when no record says what its stop blocks.

Check each item's state now, from its record: a done one leaves the list.

## 3. Scope by seat

Scope is ownership, never the folder. Do not open or name any other session.

- **A manager:** its own items, and the sessions that its own dispatch record holds, here or on a
  station.
- **A Persona:** its own items; its managers, which are those of the planes that its own record
  lists and whose configuration names it; and the workers of each such manager, from that plane's
  own record. Each group stands under its owner's name. Do not look up the workers of a walled
  manager: that manager counts as one.
- **Any other seat:** its own items.

A guide of another seat: open it only when all three hold, and leave its text as it is.

- A record of a seat in scope that is not walled names its path.
- `realpath -e -- '<path>'` prints that same path, and it is a regular file: so no part is a link.
- It lies in the owner's comm folder, which holds the seat folder that §4 names.

Else its item says `guide not read` in place of the path.

Walled work in your scope: write only `<N> walled items · owner <seat>`, with no walled path,
project, seat or tab name. N counts each walled seat, each walled session and each walled item of
your own. The owner is the seat whose record holds them, never the walled one. Only a seat that
hands the owner steps prints its own, in its own tab (§4). Every copy that leaves the tab (a file, a
lane line, another seat's reply) has the count only.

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
  line says `menu in this tab`; ask it after the list. The reply that follows his answer ends with
  the two last lines too.
- When your seat's job is to hand the owner steps, the form that its own `CLAUDE.md` gives for this
  question wins in your own tab, for your own items, walled ones too. The two last lines still end
  the reply.

## 5. Write each line

Fields, in order:

`<owner seat> · <what he does> · <where> · remote|PHYSICAL · blocks <what> · waiting since <time>`

- **Owner seat:** one seat per step.
- **Where:** the full path of the guide file, `guide not placed: ...`, `guide not read`, or `menu in
  this tab`. For a stuck session: as [the records](references/records.md) give it. Name no key and
  no option: nobody read the screen.
- **Waiting since:** the time from a record (the guide file, the marker, the event or message that
  raised the item). For an item first raised in this reply, with no record, the current time from
  `date`. Else `waiting since: no record`.
- **Blocks:** what stops, or the date missed; never "nothing". For a stuck session whose record does
  not say it: `the work of <tab name>`.

Prefix `TODAY` to an item with a deadline today, and `NEW` or `CHANGED` to one that differs from the
last list you gave.

Within each owner's group: `TODAY` items first; in each part, what unblocks the most first.

After the list, add one count line for each test in §2 that took items off:
`<N> items the seats decide · <seat>, <seat>`, then `<N> items wait without blocking`.

Every reply ends with these two lines:

1. `looked at by record: <n> sessions here; not read: <what, or none>`. Then, when there are any,
   `covered record stale: <tab name>` and `lane line queued: <tab name>`. Then, for each machine of
   `factory-machine get PEERS`: `<machine>: not read (no screen look)` where your own record names a
   session or a run, else `<machine>: not looked at (no record of ours there)`. When that call
   refuses: `machines: not known`.
2. `screens not read: <N> sessions not checked by screen`. It stands also with N = 0.

**The counts.** N counts every session in scope but your own: here, on a station, or walled. A
walled manager is one. A session that two records name counts once. `<n>` counts those here that you
looked at, which means that none of their markers is `not read`. `not read` names each other one
here by its tab, with the reason, and the walled ones only as `walled <number>`. So N is `<n>`,
those under `not read` and those on a station, added up.

## 6. Empty list

`Nothing is waiting on you from this seat.` is allowed only when N is 0 and nothing was `not read`.
Else the sentence is `No item found in the records that I may read.` Then one line on what you do
next, the count lines and the two last lines of §5.

## Example

Heron, a Persona, owns the managers Wren and Finch. Wren has three workers here and one on LMF.
Finch is walled.

```text
Heron (this seat)
1. TODAY NEW · Heron · pick which draft goes to the review board · menu in this tab · remote · blocks the board submission · waiting since 2026-12-22 09:10
Wren
2. NEW · Wren · free the session that did not compact (last stop: dialog guard refused (pre-send)) · tab "wren-2" · open the tab and answer what it shows · remote · blocks the archive index · waiting since 2026-12-22 07:40
3. NEW · Wren · find the session of wren-3 · the watcher could not reach its pane · remote · blocks the work of wren-3 · waiting since 2026-12-22 08:55
1 walled items · owner Heron
3 items the seats decide · Heron, Wren
looked at by record: 4 sessions here; not read: walled 1; lane line queued: wren-4; LMF: not read (no screen look); OL: not looked at (no record of ours there)
screens not read: 6 sessions not checked by screen
```

Item 2 has a request and an `idle` time, both two hours old, and the lane refused the line. For
wren-4 the same stop gave `QUEUED`, so it is no item. The six are Wren, wren-2, wren-3, wren-4, the
one on LMF and Finch.

Robin, a manager with two workers, has no item. The record of one worker holds no session ID:

```text
No item found in the records that I may read.
Next: I go on with the index build.
looked at by record: 1 sessions here; not read: robin-3 (no session ID); LMF: not looked at (no record of ours there); OL: not looked at (no record of ours there)
screens not read: 2 sessions not checked by screen
```

Done when the walled ones were split off before the first read; every other session here was asked
for by its exact name or is `not read`; every line has all its fields; the counts add up; and the
two last lines end the reply.
