---
name: ask-me
description: Sweep the conversation for decisions never put to the user; ask each via `framing-decisions`. Use on "ask me", "use AskUserQuestion", "my gates", "what's still open", a request for choices not prose, or before leaving a decision in text.
---

A decision written into prose is not a decision put to the user. It sits inside a summary they may skim, with no handle to grab but retyping it. This skill finds those and turns each into a gate.

Division of labour: [`framing-decisions`](../framing-decisions/SKILL.md) builds one question — solve it as the field's own expert, audit that the option set can hold that answer, send it explained. **This skill decides what to ask and in what order.** Invoke it for every question; nothing about composing a single one is restated here.

**Seat questions first.** Invoked by name in a PM manager seat or a Persona seat, run
[PM control plane and Persona seat](#pm-control-plane-and-persona-seat) before §1: its open
questions are listed, cut and asked before anything else.

## 1. Harvest

Sweep everything since the user's last decision-bearing turn — your messages *and* the artifacts you wrote in them (plan, handoff, PR body, spec, commit message). Four classes, in ascending order of how easily they are missed:

- **Asked in prose.** A question mark inside a paragraph. "Should I…", "do you want…", "one open question is…".
- **Softened.** "Let me know if you'd rather…", "happy to change this", "I went with X for now". A decision handed over with nothing to click.
- **Deferred.** "We can decide that later", a TODO, an *open* row in a plan, a `?` in a table.
- **Silently settled.** A fork you took without narrating it, where the other branch was defensible on the evidence you had. The user never saw these, so they cannot ask for them — which makes them the highest-value catch here, and the reason this skill is not just a re-read of your last message. Reconstruct them by asking, of each non-trivial thing you built: what else could this have been, and did I have a stated reason to rule that out?

Being invoked by name means the last message buried something. Sweep the whole message, not just the sentence with the question mark in it.

## 2. Cut

Drop anything that fails one of these — asking it spends the user's attention on nothing:

- **It changes nothing.** Both answers lead to the same next action. State the assumption in a line and move on.
- **You can settle it yourself.** Reachable by reading the code, checking the file, or running the cheap check — go settle it (see [`probe`](../probe/SKILL.md)) and ask only what survives.
- **They already answered it.** Search back before asking; a re-ask reads as not listening.
- **It is the seat's own.** Only in a seat (a PM manager or a Persona): run [the mandate
  test](../framing-decisions/SKILL.md#the-mandate-test) on every item. An item that needs nothing
  only the owner has, and is not filed in the plane's record, is yours: decide it, log it, and name
  it in the report (§4). An item from a `needs-me` list is asked, unless a new fact takes it off, as
  the test says. In any other session, the user's choices are asked as before.

## 3. Order

By fan-out, not by the order you happened to write them down. First the decision whose answer would re-derive the others — ontological, premise-fragile, or a parent whose contents the rest allocate. Ask it, wait, then re-derive the remaining list against the answer; some of it will have dissolved.

## PM control plane and Persona seat

Run this section ONLY when the user explicitly invoked `/ask-me` or explicitly asked to be asked the PM's questions. Never run it when the model invoked ask-me automatically (e.g. before ending a message).

**Open questions file, first.** The session lane writes a question menu (`AskUserQuestion`) that
has no answer to the seat's open-questions file, and withdraws it from the screen after 30 minutes:
`<pm-root>/.pm/open-questions.md` in a PM plane, `<seat root>/messages/open-questions.md` in
a Persona seat (cwd under `~/Persona/<name>/`). Before anything else, list it:
`~/.claude/skills/session-lane/bin/open-questions --list` (it finds the seat's file from the
cwd; `--file <path>` names it). The entry's status row says which of two kinds it is, and so does
`state` in `--list --json`:

- **Open** (the row starts with `Open in pane` and the pane id; `"state": "open"`): the menu still
  stands on a screen. Ask no second menu for it and do not remove it: the lane does that after the
  answer. Tell the owner to answer it in that tab, by the tab's name.
- **Withdrawn** (`"state": "withdrawn"`, and any entry that is not open): the rest of this passage.

Run the mandate test (§2), with its rule for a listed item, on each withdrawn entry. An entry that is
the seat's own: decide it afresh, log the decision, then remove the entry. Ask every other withdrawn
entry through `framing-decisions`, with the options it records. A recommendation in it is the seat's
own: it may be the recommended option, it is never an answer, so never log it as the owner's yes.
Remove each asked entry as soon as it is asked, whatever the answer:
`open-questions --remove <id>`. Without the tool, read the file and delete the asked entry's
block, from `<!-- open-question <id> -->` through `<!-- /open-question <id> -->`.

Then, if the cwd is inside a PM control plane (`$PM_ROOT`, else the nearest ancestor holding `.pm/config.json`), also clear its deferred user questions, whatever the block state: run `bin/user-questions --list` from that PM root (`cd <pm-root> && bin/user-questions --list`, never from a subdirectory), then run the mandate test (§2) on each. These are filed, so never decide one yourself, however obvious: one that needs none of the seven goes to the Persona that owns the plane, and its confirmed answer settles it. Ask the owner the rest, sign-offs included, and every one when no Persona owns the plane, by the procedure in the `review-gates` skill (it batches at most 4 per `AskUserQuestion`). Do not restate that procedure here.

## 4. Run, then report

One `AskUserQuestion` call per decision, composed under `framing-decisions`, each awaiting its answer before the next is drafted.

Being invoked by name means decisions were already going unasked here, so these answers are unusually likely to correct a default you did not know you held. Log every answer that **overrode** your recommendation, per `framing-decisions`' capture rule and [`COMPOUNDING.md`](../COMPOUNDING.md) — one call per override, never a reason to pause the work.

When the gates are closed, spend two lines on what you surfaced that they had not seen — the silently-settled calls — and act. Don't summarize their own answers back to them. In a seat, add one line for each item the seat decided: what, and why, so that the owner can overrule it.

**Done when** nothing is left that would change what you do next without guessing, and every assumption still in play has been said out loud rather than buried.
