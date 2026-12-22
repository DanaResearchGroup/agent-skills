---
name: needs-me
description: List what only the owner can do now, one line per item with its owner seat, place, what it blocks and how long it has waited. Use on "/needs-me", "what is needed of me", "what do you need from me", "what's waiting on me".
---

The owner asks this to act, not to read. Answer with one list. Each line is a thing only he can
do, and he looks nothing up to do it.

## 1. Cut first

Before you list, do or check every item you can. An item stays only when it needs:

- his authority;
- `sudo`, a password or a sign-in;
- a secret;
- his hands at a machine;
- a command your sandbox cannot run.

Check each item's state now. An item you find done leaves the list in this reply.

## 2. Scope by seat

A manager session lists its own items. A Persona session lists its own items and the items of the
managers it owns, each group under its owner's name. Read another owner's guide; leave its text as
it is.

Walled work (a confidential area): write only the count and the owning seat, as
`<N> walled items · owner <seat>`. No walled path, project or name appears.

## 3. Hand off

- A step with commands goes to the `guide-me` skill, which writes the guide file. The line gives
  that file's path and copies none of its commands.
- A decision goes to [`ask-me`](../ask-me/SKILL.md). Its line says `menu in this tab`, and you ask
  the menu in this same reply, after the list.

## 4. Write each line

One line per item, these fields in this order:

`<owner seat> · <what he does> · <where> · remote|PHYSICAL · blocks <what> · waiting since <time>`

- **Owner seat:** one seat per step.
- **Where:** the full path of the guide file (`~/Dropbox/remote-work/comm/<Seat>/...`), or
  `menu in this tab`.
- **Waiting since:** the time from a record (the guide file, the event or message that raised the
  item); the current time from `date`. With no record, write `waiting since: no record`.

Prefix `TODAY` to an item with a deadline today, and `NEW` or `CHANGED` to an item that differs from
the last list you gave. With no earlier list, skip `NEW` and `CHANGED`.

Within each owner's group: `TODAY` items first, then the rest; in each part, the item that unblocks
the most goes first.

## 5. Empty list

One line, `Nothing is waiting on you from this seat.`, then what you do next.

## Example

```text
Heron (this seat)
1. TODAY NEW · Heron · pick which draft goes to the review board · menu in this tab · remote · blocks the board submission · waiting since 2026-12-22 09:10
2. Heron · sign in to the cloud console · ~/Dropbox/remote-work/comm/Heron/2026.12.22 a Console sign-in.md · remote · blocks the nightly backup · waiting since: no record
Wren
3. CHANGED · Wren · reseat the second disk in lab-2 · ~/Dropbox/remote-work/comm/Wren/2026.12.21 a Disk reseat.md · PHYSICAL · blocks the archive restore · waiting since 2026-12-21 16:40
2 walled items · owner Finch
```

Done when every item names its owner, its place and what it blocks, and no item is something you
could have done yourself.
