# handoff: required sections and rules

Read before step 3 of [`../SKILL.md`](../SKILL.md), when you write the document.

## Required sections

The first line under the document title is `Context at handoff: <n>%` (the `$pct` from the Write
Workflow's first step, or `unknown`).

Every handoff MUST contain these sections, in this order. Do not drop any of them even for a "small"
handoff — scale each to the work, but cover all.

1. **Broad context** — orient a reader with ZERO prior context: what this work is, why it matters,
   where it sits in the larger effort, and the current state (repo, branch, tip commit, what's
   shipped, what's green, what's pushed). Give the through-line of the whole arc, not just the
   latest task. Reference artifacts by path/URL for detail rather than duplicating them.
2. **Standing items** — every open thread with its state made EXPLICIT (e.g. DONE /
   DEFERRED-with-named-closer / BLOCKED-on-X / AWAITING-USER). Include what's waiting on the user
   specifically (pushes, approvals, rebases, decisions) and each blocker's unblock condition.
3. **Next phases / steps** — the concrete sequence of work the next session should pick up, in
   order, with any ordering constraints or dependencies between steps spelled out ("do X before Y
   because …").
4. **Recommendation** — your explicit, opinionated recommendation for how to tackle the next steps:
   which item to start with and why, the approach you would take, the traps to avoid, and any
   sequencing/leverage judgment. Make the call you would make — this is your judgment, not a neutral
   menu of options.
5. **Insights from this session** — the non-obvious things learned that are NOT captured in code or
   commits: inverted premises, false-positives found, decisions and their *why*, antipatterns
   avoided, dead ends not worth re-treading, and any discipline/meta-lessons. These are the most
   perishable and often the most valuable part of the handoff — record them so the next session does
   not rediscover them the hard way. Write every one of them down here; the only question is whether
   a *copy* also belongs somewhere permanent. Handoffs are pruned after a month, so an insight that
   would still be true long after this work ends outlives its handoff: if the project has a durable
   home for it — a PM repo's `INSIGHTS.md`, an ADR, the repo's own docs — put it there too and cite
   that path here. Where no such home exists, this section is the home.
6. **Suggested skills** — skills the next agent should invoke (e.g. brainstorming, writing-plans,
   subagent-driven-development), each with a one-line reason.

## Rules

- Do not duplicate content already captured in other artifacts (PRDs, plans, ADRs, issues, commits,
  diffs). Reference them by path or URL instead — but DO synthesise the through-line and the
  cross-artifact state that no single document captures.
- Redact any sensitive information, such as API keys, passwords, or personally identifiable
  information.
- If the user passed arguments, treat them as a description of what the next session will focus on
  and tailor the doc's emphasis accordingly — but still include ALL required sections above; the
  arguments shape emphasis, not coverage.
