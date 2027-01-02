# autodev — autonomous build loop + automation harness

The `autodev` skill drives a long, autonomous feature build (implement → adversarial Codex
review at every milestone → verify → checkpoint) and ships the **automation harness** that
keeps such a run alive across the two things that normally kill it:

- **auto-handoff watcher** — past a context threshold, at an idle turn boundary, drives
  handoff → `/compact` → "read the handoff and continue" (then, on tmux, `/rename` once that turn
  ends) by sending keys to the session's pane (herdr or tmux). A session can also
  **voluntarily** request this below the threshold via `request-handoff.sh` (see below) — e.g. to
  hand off *before* opening a heavy phase.
  Claude background sessions without a reachable, owned pane use an in-session Stop-hook
  fallback; see [handoff reachability](reference/handoff-reach.md) for ownership, recovery,
  and the one-shot human `/compact` notice after a request is filed.
- **Phoenix** (session-limit auto-resume) — on a usage/session-limit stop, waits until past
  the stated reset time, then sends `continue`. It never types `/usage-credits` (owner order,
  2026-11-17; `test/ci.sh` fails on any send of it from `bin/`).
- **PM-nudger** — in a multi-pane campaign, notices when the PM session has gone quiet *and* its
  whole worker fleet has finished, and nudges the PM to collect and close. Separate installer,
  separate kill switch — see [PM-nudger](#pm-nudger-nudge-a-pm-whose-fleet-has-finished).

It also ships the **cache-warmth badge**, which counts the prompt cache down to expiry in the
herdr *tab label* rather than the status line — see [Cache warmth](#cache-warmth-why-the-tab-label).

Everything is **bundled inside this skill** (`bin/`) and self-locating, so it is reusable on
any machine: copy the skill, run `bin/install.sh`, arm it.

## Layout

```
autodev/
  SKILL.md                     # the skill the model follows
  README.md                    # this file
  bin/
    install.sh                 # wire Claude Code or Codex hooks and the sweeper
    mux-lib.sh                 # multiplexer abstraction (herdr preferred, tmux fallback)
    cc-statusline.sh           # statusLine: writes context % + herdr/tmux pane/tab; renders the badge
    cc-handoff-gate.sh         # PreToolUse hook: no new work while a handoff request is pending (see SKILL.md)
    request-lib.sh             # when a request is stale (satisfied, never by age); shared by watch + sweep
    cc-stop-hook.sh            # Stop hook: marks idle, launches the watchers (via $HERE)
    codex-stop-hook.sh         # Stop hook: effective Codex context % + handoff watcher
    cache-warm-watch.sh        # prompt-cache TTL → countdown in the tab label (`--clear` strips it)
    cc-sessionstart-compact.sh # SessionStart(compact) hook: reload-after-compaction backup
    sessionstart-compact.sh    # shared Claude Code/Codex compact reload implementation
    auto-handoff-watch.sh      # engine: context-threshold (or handoff-request marker) → handoff/compact/reload
    auto-handoff-sweep.sh      # LEVEL trigger: timer-driven; re-arms the engine for parked sessions
    request-handoff.sh         # helper: raise/cancel a voluntary below-threshold handoff-request for this session
    session-resume-watch.sh    # Phoenix engine: usage/session-limit → wait → continue
    fleet-digest.sh            # cron'able: one JSON snapshot of sessions/panes/worktrees/PRs (evidence only)
    usage-table.py             # table of the Claude weeks for each config folder, from the status line's readings
    pm-nudge-sweep.sh          # LEVEL trigger: PM idle + fleet finished → nudge the PM
    pm-nudge-compose.py        # the nudge's WORDS only: one bare Haiku call, in its own venv
    pm-nudge-requirements.txt  # that venv's single pinned dependency
    pm-nudge-install.sh        # PM-nudger's own timer + venv installer (touches no hooks)
  test/                        # bash tests: sandboxed, never touch your real ~/agents
    ci.sh                      # the repo's CI entrypoint (fixed name); runs every suite below
    lib.sh                     # harness: throwaway AUTODEV_HOME, copied bin/, stubbed multiplexer
    test-mission-bleed.sh      # a session may only ever be pointed at its OWN handoff
    test-parked-session.sh     # the sweeper re-arms a session the Stop hook can no longer reach
    test-handoff-gate.sh       # PreToolUse gate: deny/allow-list, continue:false escalation, bypass, fail-open, unreachable stand-down + AskUserQuestion notice (tool call or Stop) and its Stop repeat; a Persona seat gets no menu order for any reason
    test-request-expiry.sh     # requests never expire by age; stale only when satisfied
    test-stuck-page.sh         # one page per request pending 30 min with only DEFERs
    test-compact-kept.sh       # busy before /compact turns the cycle compact-only; one idle reading sends it
    test-overshoot-alarm.sh    # one notice per episode: 100k (1M: 300k) past the line, or /compact owed 30 min
    test-covered-seat.sh       # a covered seat past its line: marker kept, nothing typed, one Slack + lane line per episode after 10 min; a Persona seat's lost pane; cleared screen, delivery after the watchers, parallel and time bounds, skipped seats first; no Slack channel: logged unposted, not retried, one notice a day
    test-abort-recovery.sh     # aborts are counted, retried, then surfaced as STUCK
    test-install-sweeper.sh    # the generated systemd unit (incl. the KillMode=process guard)
    test-herdr-panes-snapshot.sh # the sweep's validated, private herdr pane snapshot
    test-flag-facts.sh         # a failed herdr read sets and clears no flag; every clear logs; a dead session's ownership-refused flag clears, unless its archive move fails; a failed owner read sends nothing
    test-sweep-cost.sh         # a dead session starts no program in a sweep; every session that can still need something is served as before
    test-seat-server.sh        # a seat's named herdr server: its socket rides with the binding, so the timer reaches its own w1:p1
    test-cache-warmth.sh       # the cache badge: countdown in the tab, deadline in the status line
    test-fleet-digest.sh       # forced gh-missing / unreadable-root failures: section isolation, not just happy path
    test-usage-reading.sh      # the status line's weekly usage reading: which count, the file's name, never a lower figure
    test-usage-table.sh        # usage-table.py: rows, rates, signs, faults, a kill between two files, two ticks at once
    test-pm-nudge.sh           # PM-nudger: classification, firing gates, and the safety ladder
```

**Edge vs. level.** `cc-stop-hook.sh` launches the watcher at a *turn end* — an edge. The
condition the watcher guards ("this session is parked with a full context") is a *level*. A
parked session emits no more edges and its context % never rises, so every declined evaluation
(busy pane, cooldown, aborted cycle) used to be final and the session waited forever.
`auto-handoff-sweep.sh` runs from a systemd user timer (cron fallback) every few minutes and
re-invokes the watcher for any session that still looks like it needs a cycle. It decides
nothing itself — the watcher re-applies every gate. After `MAX_ABORTS` consecutive aborted
cycles it stops retrying and raises `<sid>.stuck`, which the status line shows as
**⚠ AUTO-HANDOFF STUCK**, so a wedged session cannot keep looking healthy.

**A dead session costs a sweep nothing (I-1415).** The sweep passes a session by, before it starts
any program for it, when nothing is pending or flagged for it, its `ctx`, `heartbeat` and `idle`
are absent or older than `AUTODEV_DEAD_SESSION_HOURS` (24), and its pane is not in this pass's pane
listing. A parked session is never passed by: its pane is still listed. When the listing fails, is
empty or holds a pane without an id, no session is passed by. A session on a named herdr server is
never passed by, because the sweep lists the default server only.

**The compaction is kept until it lands (I-1009).** A pane that goes busy between the handoff
turn and `/compact` (a message started a new turn) is not an abort: the handoff is written, so
the cycle turns compact-only. The watcher keeps or files `<sid>.compact-request` and exits with
no cooldown and no abort count; the next idle Stop or sweep, whichever comes first, retries
`/compact`. With no handoff pointer of the session's own, the full cycle retries instead. A
handoff turn that a `/goal`-style Stop check continues past `AUTODEV_WAIT_IDLE` is the same case
once the session's pointer is newer than the `/handoff` send. An open question in the pane still
defers as awaiting-human. Any refusal after the handoff landed and before `/compact` did (the
send guard at the keystroke, a turn that started in its quiet wait, an open question) keeps the
compaction the same way, whether or not a request file existed: a filed request takes the
consumed request's age. A compact-only cycle needs no idle window: it sends `/compact` at the
first `idle` or `done` reading (polling a busy pane up to `AUTODEV_PRECHECK`), guarded only by
the awaiting-human check and the composer guard at the keystroke. A full cycle still confirms
idle twice. After the compaction lands, the reload line goes at once: no idle wait and no
`/rename` stands between them. If the guard refuses it as a redraw (`why=changed`) within 120 s of
the compaction, the cycle retries once the pane settles (idle, two equal reads), up to 6 tries,
with no retry's keys later than 60 s after the refusal (the guard's 30 s quiet wait counts, and
the guard checks that deadline again just before the keys), before it leaves the reload to the
sweep; typed text still refuses (I-1090). A turn completed after `<sid>.compact-handoff` was
written retires a refused reload only when that record shows the SessionStart hook gave the turn
the same handoff. `<sid>.last-abort` holds the latest
reason a cycle stopped short of its compaction.

**Reload markers.** `<sid>.reload-pending` holds one line, the reload line: the compaction ended
and the line is not typed yet. The sweep wakes the watcher for it at once, past the cooldown and
the abort limit. `<sid>.reload-owed` (I-1201) says the reload is owed once a compaction ends: the
watcher sent `/compact`, but its wait (`AUTODEV_WAIT_COMPACT`, 900 s) ended first. It is a regular
file beside the other markers, written through a temp file and a rename, and its format is a
contract with another tool:

```
<epoch seconds when /compact was sent, the clock of <sid>.compacted>
<the reload line, exactly as reload-pending holds it>
```

It is valid for 3600 s from the smallest of line 1 (when it is a whole number of at most 12
digits), the file's mtime and its ctime. When that time lies in the future, the marker is not valid
and counts as expired. So no stamp in the future keeps it alive, and a marker past its limit does
not come back. The watcher judges it only under the cycle lock (`reload_owed_status` in
`request-lib.sh`); the sweep only reads it.

- `<sid>.compacted` holds a time after line 1 (after the smallest time, when line 1 is not a number
  or is later than the ctime), inside the window: the watcher writes
  `reload-pending` (with the owed marker's mtime), then removes `reload-owed`, so there is never a
  moment with neither, and serves the reload with every check the pending path has. If both are
  present, a watcher died between the two steps: the owed marker is dropped and the pending one
  served once.
- No compaction yet: the seat gets no `/handoff` and no `/compact`, from the watcher or the sweep.
- Past its limit with no compaction, or not valid: it is removed, logged and counted as an abort.
  That run sends nothing more; the requests go through the sweep's gates next time, the abort limit
  among them.
- Retired like `reload-pending`: by a newer handoff request or handoff, or a pane that another
  session now owns. The dead-session reaper archives it with the other markers.

The wait's timeout is not counted as an abort: the seat is slow, not wedged, and a count that
reached `MAX_ABORTS` would stop the sweep driving the seat that owes the reload. The expiry is
counted instead, once, since that compaction never ended. Only a marker that still owes the reload
(no compaction yet, or a compaction that ended inside the window) takes the seat past the cooldown
and the abort limit; an expired or superseded one takes it past neither. So a seat whose
compactions never end gets `MAX_ABORTS` of them and is then flagged stuck. A watcher that the
marker took past the cooldown and that has no reload to send (another watcher served the marker
first, or it was superseded) checks the cooldown again under the lock.

**Overshoot and compact-wait alarms.** A seat more than 100,000 tokens past its handoff line
(300,000 on a 1M-context seat), on a reading under an hour old with the watcher armed, gets one
notice per episode through the stuck-seat alert's route: one Slack line to the owner (cc-comm)
and one session-lane line to `persona:method`. So does a seat whose valid `<sid>.compact-request`
has waited more than 30 minutes. Both name the last abort reason and the tab to type `/compact`
in. A pending request of either kind that the handoff gate released (`<sid>.gate-released.<key>`,
I-1485) is due at the next sweep, whatever its age: its notice says that the tools pass again and
names the class and length of the last refusal. It is the same episode, so a request gets one
notice, for the claim or for its age. When the pane is covered, the stuck-seat alert and this
notice count for each other, route by route. The overshoot episode is keyed by `<sid>.compacted`,
so it ends when the seat compacts; the compact-wait episode by the request's mtime, which the
watcher's re-file keeps and the compaction consumes. `<sid>.overshoot-alert` and
`<sid>.compact-wait-alert` record what was sent, and a failed send is retried on the next sweep.
Notices the sweep's alert budget skipped go first on the next sweep (`$STATE/.episode-skipped`),
so a seat whose sends time out cannot starve the seats after it.

**The decline reason.** When the Stop hook tells a seat to type `/compact` or to run `/handoff`
itself ("Auto-handoff cannot drive this session"), the block reason says why (the pane is
unreachable and the flag's reason, its screen presence is unproved, or it was busy at three idle
checks in a row), and a `FALLBACK` line in `auto-handoff.log` records it.

At the start of each sweep, the sweeper resolves herdr from `MUX_HERDR`, then `PATH`, then
`$HOME/.local/bin/herdr`. When one resolves, it runs `pane list` once and atomically publishes
valid JSON to `$AUTODEV_HOME/state/herdr-panes.json` with mode `0600`. The snapshot preserves
herdr's `id` and `result` and adds a top-level `captured_at` UTC timestamp taken just after the
query returns. On a query, validation, timestamp, or write failure it logs once and leaves the
previous snapshot untouched, so its mtime continues to age. The
`$AUTODEV_HOME/state/.herdr-panes.failing` marker suppresses repeated failure lines until
a successful publication clears it and logs recovery. If none of the herdr locations resolve, it
skips snapshot publication. If herdr resolves but `timeout` is unavailable, it records a failure
and skips the query so a timer run never invokes herdr without a bound. If the failure marker
cannot be created and is still absent, it logs the failure anyway. The timeout escalates from
SIGTERM to SIGKILL after five seconds if herdr does not exit. The snapshot contains pane working
directories. It is a short-lived cache: consumers should refuse snapshots whose mtime is older
than about 10 minutes. `AUTODEV_HERDR_TIMEOUT` sets the positive-integer command timeout in
seconds; absent or invalid values use 10 seconds.

**Code vs. data.** The scripts live in the skill (version-controlled). Runtime *data* —
state, logs, handoffs, sparring records, autodev progress — lives under **`AUTODEV_HOME`**
(default `~/agents`), never in the repo. Override with the `AUTODEV_HOME` env var.

## Install

Use the runtime-specific mode. Both are idempotent and preserve unrelated hooks:

```bash
# Claude Code
bash ~/.claude/skills/autodev/bin/install.sh

# Codex
bash ~/.codex/skills/autodev/bin/install.sh --codex
# Optional custom paths
CLAUDE_SETTINGS=/path/settings.json bash .../bin/install.sh
CODEX_HOOKS=/path/hooks.json bash .../bin/install.sh --codex
```

Requires `jq`. Hooks take effect for **new** sessions. Codex users must open `/hooks` once to
review and trust the installed hooks; lifecycle hooks must be enabled (`features.hooks=true`, the
default on current stable builds). Run the agent **inside herdr or tmux** for send-keys automation
to work (herdr preferred).

Claude Code supplies `.context_window.used_percentage` through its configurable status-line
command; the status line records it as `pct=<n> tok=<n> win=<n> ts=<epoch>` in `<sid>.ctx`
(`tok` is the live context, the `current_usage` sum) and the session's folder in `<sid>.workdir`,
which a Persona seat's token line needs. Codex has no external status-line command, so its Stop hook reads the newest transcript
`token_count` event and records `last_token_usage.total_tokens / model_context_window`. This is the
effective active-context percentage shown by Codex, not cumulative thread usage and not a model's
larger theoretical maximum.

## Control switches (`$AUTODEV_HOME/state/`, default `~/agents/state/`)

| File                                  | Effect                                                                                                                                                                                                                                                |
| ------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `auto-handoff.armed`                  | **Arm** — real `send-keys`. Absent ⇒ **dry-run** (logs only). Default: dry-run.                                                                                                                                                                       |
| `disable-auto-compact`                | Global kill switch (beats armed). Badge ⇒ ⛔.                                                                                                                                                                                                         |
| `disable-auto-resume`                 | Phoenix only off.                                                                                                                                                                                                                                     |
| `auto-resume.log-only`                | Phoenix **log-only**: detect on the real pane, log `LOG-ONLY` lines and save each judged screen (mode 600) to `logs/auto-resume-screens/`; type nothing. Beats `disable-auto-resume` and `auto-handoff.armed`; `disable-auto-compact` still beats it. |
| `auto-resume.no-save`                 | Optional, local only: one path prefix per line. A log-only detection on a pane whose cwd starts with one is counted (`LOG-ONLY screen-withheld`), its screen not saved.                                                                               |
| `pm-nudge.armed` / `disable-pm-nudge` | PM-nudger arm / kill switch — see [PM-nudger](#pm-nudger-nudge-a-pm-whose-fleet-has-finished). Independent of the files above.                                                                                                                        |
| `disable-cache-badge`                 | Cache-warmth badge off. Honoured at the next poll (≤ `CC_CACHE_NAP_MAX`), and it strips any badge already on a tab on its way out.                                                                                                                    |

Claude Code status-line badge: 🟡 DRY-RUN · 🔴 ARMED · ⛔ OFF · ⏳ AUTO-RESUME @ `<time>`.
Codex keeps its native status line; inspect the state files or log instead. Phoenix remains a
Claude Code-only feature; Codex support in this harness covers handoff/compact/reload.
Logs: `$AUTODEV_HOME/logs/{auto-handoff,auto-resume}.log`.

A limit stop fires Claude Code's `StopFailure` hook, not `Stop` (the turn loop returns on the API
error before the Stop hooks), so `cc-stop-hook.sh` does not launch Phoenix on the limit stop
itself. `cc-stopfailure-hook.sh` logs `STOPFAILURE <sid> <error> <UTC>` to `auto-resume.log` for
`rate_limit` and `billing_error`, then launches `session-resume-watch.sh` for that session,
detached, as the Stop hook does, and logs `STOPFAILURE-LAUNCH <sid> <UTC>`. The switches keep the
watcher's precedence: `disable-auto-compact` means no line and no launch; `auto-resume.log-only`
launches a watcher that only detects and logs; otherwise `disable-auto-resume` means the
`STOPFAILURE` line and no launch. One watcher per session: the launched watcher inherits a flock
on `state/<sid>.resume-watch.lock` for its whole run, and a watcher the Stop hook started is found
by its command line; either way the hook logs `STOPFAILURE-NOLAUNCH <sid> watcher-running <UTC>`
and starts none. `bin/auto-resume-report.py` summarises log-only mode over the
days of proof (`--days`, else `AUTODEV_LOGONLY_DAYS`, default 7): detections, screens saved and
withheld, StopFailure events, the detections with no StopFailure within 5 minutes, true stops
detected (StopFailure events with a detection within 5 minutes, out of all of them), the first
day a watcher was launched from StopFailure (proof days count from then), and the first real
stop: the first StopFailure-launched detection whose screen hash matches no screen in
`test/fixtures/panes` (`--fixtures DIR`).

Each log-only detection (`LOG-ONLY would send`) and each `LOG-ONLY NO-DETECT` with a reason
carries, on its one line: `seat=<sid>`, `cwd=<pane cwd>` (`withheld` under a no-save prefix),
`screen_sha256=` of the exact screen judged (also when withheld or not saved),
`banner=<the banner row>` (shell-quoted, at most 200 characters; `withheld` when withheld),
`verdict=live` or `verdict=history:<reason>` (from `limit-banner.py --evidence`), and
`would_type=` (what `send()` would type, quoted; empty on a NO-DETECT). The report then prints a
per-seat table (true: a StopFailure for that session within 5 minutes; false: none; missed: a
StopFailure no detection saw) and one row per detection with those fields. A seat with any
withheld record shows its counts only.

## Tunables (top of the engine scripts)

- `threshold-lib.sh`: the handoff line for the watcher, the sweep and the Stop hook —
  `AUTODEV_PCT_LINE=35`, and `AUTODEV_PERSONA_TOKENS=200000` for a Persona seat (working folder
  under `~/Persona/<name>/`, or the session id in `~/agents/lane/registry/persona.<name>.json`;
  `compact_at_tokens` in its `PI/model.toml` overrides).
- `auto-handoff-watch.sh`: `COOLDOWN=900`, `WAIT_IDLE=420`, `WAIT_COMPACT=900` (a legacy cycle
  lock goes stale at their sum, 1320 s), `SETTLE`, `COMPACT_IDLE_WAIT=60` (idle wait before
  `/compact`), `COMPACT_POLL=0.2` (compaction stamp poll).
- `auto-handoff-sweep.sh`: `OVERSHOOT_TOKENS=100000`, `OVERSHOOT_TOKENS_1M=300000`,
  `OVERSHOOT_FRESH=3600` (the overshoot alarm), `COMPACT_WAIT_ALERT=1800` (the compact-wait
  alarm).
- `session-resume-watch.sh`: `BUFFER_MIN=4` (minutes past reset), `WAKE`, `MAX_WAIT`.
- `auto-handoff-watch.sh`: `REQUEST_MAX_AGE=3600` — TTL for a `handoff-request` / `compact-request` marker.
- `cache-warm-watch.sh` (env, not constants): `CC_CACHE_TTL=300` (the prompt-cache window),
  `CC_CACHE_WARN=30` (when the countdown appears), `CC_CACHE_MAXLIFE=7200`, `CC_CACHE_NAP_MAX=60`.

## Cache warmth: why the tab label

Claude Code invokes the `statusLine` command **only on conversation updates**. Measured on a live
session: across 120 s of idle it was not invoked once. So the status line is a photograph, and
anything in it that decays with wall-clock time becomes a lie the moment the session goes idle —
a `cache:hot` that stays green for an hour, with the countdown and expiry states unreachable
precisely when they would be useful. The split follows from that:

| Surface                                 | Shows                                                    | Why there                                                                                          |
| --------------------------------------- | -------------------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| status line (`cc_cache_seg`)            | `cache⌛07:06:12` — the wall-clock time the cache lapses | An absolute deadline is still true however stale the render is. Fixed colour, for the same reason. |
| herdr tab label (`cache-warm-watch.sh`) | ` ⌛28s` in the last 30 s, then ` •cold`                 | herdr repaints its own tab bar while Claude Code is idle, so it can actually count down.           |

The watcher is launched per turn by the Stop hook, exits as soon as a newer transcript entry shows
the cache was refreshed, and never memorises a label: it reads the live one and appends or strips
only its own suffix, so renaming a tab mid-countdown is safe and a killed watcher leaves nothing
to restore. The status line clears a stale badge on its first render of a new turn (`--clear`),
since a render happening at all is proof the cache was just refreshed.

## Voluntary handoff-request (hand off below threshold)

`THRESHOLD` is reactive: the watcher fires only *after* context crosses it. But a session
quiesced at a clean phase boundary sometimes *knows* the next phase is heavy and will blow past
the threshold *inside* the phase — where there is no idle window for the watcher to use. It can
ask to hand off *before* opening that phase:

```bash
bash ~/.agents/skills/autodev/bin/request-handoff.sh            # raise for THIS session
bash ~/.agents/skills/autodev/bin/request-handoff.sh --cancel   # withdraw it
bash ~/.agents/skills/autodev/bin/request-handoff.sh <sid>      # operate on an explicit session id
```

This drops an empty `~/agents/state/<sid>.handoff-request` marker — a **second trigger path**
into the same watcher. On the next idle Stop the watcher runs the normal
handoff → `/compact` → reload **even below `THRESHOLD`**. The marker bypasses *only* the
threshold gate; every other safety gate (idle, pane-live, pane-ownership, cooldown, cycle-lock)
still applies, and it is consumed the moment the watcher commits, so it fires **once**. A marker
older than `REQUEST_MAX_AGE` (default 1h) is treated as stale, ignored, and removed, so a
forgotten request can't fire arbitrarily later.

### Compact-request (handoff already written — just compact + reload)

`--compact-only` is a **third trigger path** for the case where a handoff is *already written*
(you invoked the `handoff` skill yourself) and all that's left is the compact +
reload. The reactive `THRESHOLD` gate never fires below 35%, and a plain `handoff-request` would
make the watcher write a *second, redundant* handoff — so neither fits.

```bash
bash ~/.agents/skills/autodev/bin/request-handoff.sh --compact-only --handoff "$hf"   # raise
bash ~/.agents/skills/autodev/bin/request-handoff.sh --compact-only --cancel          # withdraw
```

This drops `~/agents/state/<sid>.compact-request`. The watcher honors it as a **compact-only**
cycle: it **skips a second handoff** and goes straight to `/compact` → reload (same safety gates,
same TTL, consumed once). The `handoff` skill files this automatically after every handoff, which
is what makes a below-threshold handoff actually compact instead of silently stalling. It
**defers** (no marker) when the watcher is already mid-cycle, so a watcher-driven handoff
never double-fires a compact.

`--compact-only --handoff <path>` records the **per-session** reload pointer
`~/agents/handoffs/.latest.<sid>`, naming the file the session just wrote. It does so **before**
the deferral above, and therefore records it even when no marker is filed. That ordering is
load-bearing rather than tidy: on the threshold path the watcher invokes the handoff itself, so
its cycle lock is *always* live while the handoff skill runs, and the deferral is the common case,
not an edge case. A pointer written after the check would never be written on the harness's main
route — the reload would then tell the session that it has no handoff. Recording which handoff *we*
wrote is bookkeeping about ourselves: idempotent, racing nothing, and correct whether or not a
cycle gets filed.

This is the only pointer that is ever read back. Older handoff skills also wrote
`~/agents/handoffs/.latest`, which is shared, machine-wide and last-writer-wins: it names whoever
handed off most recently, and old ones still lie on the machines. No program here reads or writes
it. The watcher and the post-compaction SessionStart hook read **only** `.latest.<sid>` and
**never fall back** to the shared file (nor to "the newest handoff in the directory"). A missing
pointer **fails closed** — the session is told to re-orient from its own transcript. Resuming
nothing is recoverable; silently resuming another session's mission while the pane still reads
healthy is not.

After a `/handoff` turn the watcher keeps `.latest.<sid>` when it names a file that exists and no
compaction (`~/agents/state/<sid>.compacted`) is newer than it, also when the pointer is older than
the `/handoff`: the session may have written its handoff just before. Any other pointer is dropped
with one `WARN` line (a folder in its place stays where it is), and the reload says that there is no
handoff. A `compact-request` is valid by the same rule (`own_pointer_stands` in
`bin/request-lib.sh`): the age of the pointer counts, and an edit of an old handoff file does not
make a spent request valid again. The watcher, the SessionStart hook, `request_valid` and
`request-handoff.sh` all read the pointer through `pointer_handoff` in the same file: a link
(symbolic or hard), more than one line, a path that is not absolute or is itself a symbolic link, or
a missing file counts as no pointer. One limit: a regular own pointer, or a saved reload marker,
that a watcher from before this rule filled with another session's path cannot be told from a good
one, and the first compaction uses it up. That holds for the watcher, for the SessionStart hook and
for a filing without `--handoff`: none of them takes a pointer that is older than the last
compaction.

Just before a full cycle commits, the watcher looks once more for a valid `compact-request`. When
the session has filed one meanwhile, the cycle goes on as compact-only and no second `/handoff` is
sent, whatever started it.

Always pass `--handoff`. Without it, `--compact-only` files a marker only when `.latest.<sid>`
already names an existing handoff and no compaction has used that pointer up, so a re-run after an
earlier `--handoff` still works. Otherwise it **refuses**: exit 2, one stderr line telling you to
pass `--handoff <absolute path>`, and no marker, on the mid-cycle path too. It **never copies** the
shared `.latest`: that file names whichever session handed off last, and copying it once
pointed a seat at another seat's handoff. The pointed-to file's name need not hold the sid (handoff
files are named `<YYYY.MM.DD HH.MM.SS> handoff-<topic>.md`); `.latest.<sid>` is written only by an
explicit `--handoff` for that sid, and that is the proof.

Resolution of "this session" is `explicit arg` → the host session environment
(`$CLAUDE_CODE_SESSION_ID`, `$CODEX_SESSION_ID`, or `$CODEX_THREAD_ID`) → the reverse pane-owner
file, and it **hard-fails if identities disagree** rather than
risk targeting a different live session (herdr recycles pane ids). Call it only from the
**mother** session — a subagent resolves to its own child id, not the driving session.

## usage-table: how full each Claude week is

When Claude Code gives the status line a weekly limit, `cc-statusline.sh` writes it to
`$AUTODEV_HOME/state/usage-week.<config folder>.<reset time>`. The weekly reading needs Bash 5, GNU
`mv` and `flock`; without one of them no reading is written and the status line stays as it is.
Two commands work on these files:

```bash
autodev/bin/usage-table.py tick          # for a timer, each 30 minutes: history + table
autodev/bin/usage-table.py show          # print the table; the first word is OLD after 2 hours without a tick
autodev/bin/usage-table.py show --json   # print state/usage-table.json as it is
```

There is one row for each config folder and open week. An account is never named: a folder whose
account was changed has two rows, because the reset times differ, and `in_use` is true for the one
with the newest reading of the last 2 hours. `full_at_85` is when the week reaches 85 percent at
the rate of the last 24 hours. `sign` is a word for a reader: `stop` from 95, `high` from 85,
`fast` when the week fills faster than 0.85 of its time passes (until that is under 0.80), else
`normal`. When two readings lie far apart, the points between them are spread evenly over that
time. Nothing is sent or stopped. No timer is installed.

`tick` removes a reading file one day after its reset time, and history lines after 15 days. Files
with the older name `usage-week.<reset time>` are neither read nor removed.

## fleet-digest: one JSON snapshot instead of 20+ Bash calls

`fleet-digest.sh` is a read-only, no-judgment **collector**, not a decision-maker: it snapshots
fleet state — recent Claude Code sessions (`*.ctx`), herdr panes, git worktrees under one or
more roots, and open GitHub PRs per remote — into one atomically-written JSON file. Nothing in
it fetches, writes, or acts; it exists so a PM/fleet session (or any future consumer) can read
one small file instead of firing 20+ Bash calls whose output then sits in its prompt prefix on
every later turn. No LLM involved.

```bash
bash ~/.claude/skills/autodev/bin/fleet-digest.sh                      # writes $AUTODEV_HOME/state/fleet-digest.json (+ a companion summary, see below)
bash .../fleet-digest.sh --out /path/to/digest.json --root ~/Code --root ~/other-code
bash .../fleet-digest.sh --session-max-age 3600 --timeout 45           # tune windows
```

**Output contract** (`schema_version: 1`): a top-level `generated_at`/`generated_at_iso`,
`duration_ms`, `host`, and four sections — `sessions`, `panes`, `worktrees`, `prs`. Every
section independently carries `ok` (bool), `error` (string or `null`), and `collected_at`, so a
consumer can tell **"empty" apart from "failed"** — an empty `worktrees` array with `ok:true`
means no repos were found; `ok:false` means the walk itself broke, and any array present alongside
it is a **partial, best-effort result** (e.g. worktrees from every root except the one that
failed), never a silent empty-vs-failure conflation. Sections fail independently: a missing `gh`
only downs `prs`; an unreadable root only downs `worktrees`; `sessions` and `panes` are unaffected
either way. `ok` and `error` are not strictly coupled: `prs` can be `ok:true` with a non-null
`error` when PR listing itself succeeded but a secondary step degraded (see PR labelling below) —
`ok:false` is reserved for "the section's actual job broke." The digest is always written, even
if every section failed, via an atomic write-to-temp-then-`mv` in the output directory.

**PR authorship is labelled, never dropped.** Under a broad `--root` most PRs found belong to
upstream repos you don't own (clones of e.g. googletest, Catch2) — real signal, not something to
filter out, since dropping data reintroduces the exact "not collected" vs. "not present" ambiguity
the ok/error contract exists to prevent. Instead every PR carries `author_login` and `is_mine`
(`true`/`false`), compared against the authenticated `gh` user — resolved **once per run**
(`gh api user -q .login`, not once per PR) and exposed at `prs.my_login`. If that resolution
fails, `prs.my_login` is `null`, every PR's `is_mine` is `null` (never `false` — `false` would
assert "definitely not mine" about data that was never actually checked), and `prs.error` says so
even though `prs.ok` stays `true` (PR listing itself still worked).

**The companion summary is what a session should read by default.** The full digest runs
~250 KB (~64k tokens) on a machine with a few hundred worktrees and remotes — reading the whole
thing on every turn defeats the point of collecting it out-of-band in the first place, costing
more prefix than the 20+ Bash calls it replaces. `fleet-digest.sh` also writes a second file,
`--summary-out` (default: `--out` with `.json` replaced by `-summary.json`, e.g.
`fleet-digest-summary.json`), with the same atomic-write discipline, containing only:
per-section counts, a `failed_sources` list (section + source + error, so a consumer knows what
to distrust without re-deriving it), worktrees that are dirty/ahead/behind (not all of them), and
PRs where `is_mine:true` (not all of them). Measured on this machine the summary is ~50 KB against
the full digest's ~320 KB — an 84% cut, but not the "few KB" the design aimed at, because the
signal itself is genuinely that big: ~100 of ~375 worktrees really are dirty or diverged, and ~29
open PRs really are yours. That is worth knowing before you plan around this file: at ~13k tokens
the summary is cheap to `jq` a projection out of and still expensive to read whole, so **project
what you need rather than reading either file end to end** — `jq '.prs.remotes[].prs[]'`,
`jq '.worktrees.entries[] | select(.dirty)'`, and so on. **Read the summary by default; reach
for the full `--out` digest only when the summary's counts say there's more to look at than the
summary itself carries** (e.g. `worktrees.count` is much larger than
`worktrees.dirty_or_ahead_behind_count`, and you need every worktree's path, not just the dirty
ones). A summary build/write failure is logged to stderr as a warning but never fails the run or
rolls back the full digest, which by that point has already been written and remains the
authoritative artifact.

**Staleness caveat.** The collector never runs `git fetch` — `worktrees`' ahead/behind counts and
`prs`' open-PR lists reflect whatever the last fetch (by you, or anything else) already pulled
down, not live upstream state. Treat the digest as a cache of local knowledge, not a live query.

**Scheduling.** Not wired into `install.sh` (it's a standalone artifact, not a hook/watcher pair);
run it from cron or a systemd user timer the same way `auto-handoff-sweep.sh` is scheduled (see
`bin/install.sh` for the timer-with-cron-fallback pattern this repo already uses):

```
*/15 * * * * bash ~/.claude/skills/autodev/bin/fleet-digest.sh >>~/agents/logs/fleet-digest.log 2>&1
```

Bounded runtime (parallelized per-worktree/per-remote collection; ~25s observed against ~370
worktrees and ~57 remotes on the reference machine) makes a 15-minute cadence comfortable; tune
`--timeout` down if a section is timing out rather than genuinely erroring, or the interval down
if the fleet is much smaller.
## PM-nudger: nudge a PM whose fleet has finished

A herdr campaign runs one PM (project-manager) session plus N worker sessions, one pane each.
When the last worker finishes, nothing tells the PM: the workers' completion produces no event
inside the PM's session, so no Stop hook fires there and the PM sits idle indefinitely.
`pm-nudge-sweep.sh` supplies the missing signal.

**Same edge-vs-level lesson as `auto-handoff-sweep.sh`.** "PM idle AND every worker idle/done/gone"
is a *level*. An idle PM emits no further edges, so only a clock can ever notice it — which is why
this is a timer, never a hook.

**Detection is deterministic; the model only writes prose.** Whether to type into a live session
is a safety decision, and a safety decision made by a sampled model has a failure rate. The
sweeper decides entirely from `herdr workspace list` / `herdr pane list` JSON and file mtimes, with
no LLM in the path. Only *after* it has decided does `pm-nudge-compose.py` ask Haiku for the words,
and if that call fails, times out, or returns junk, the nudge fires anyway with the fixed baseline
**"All your sessions are done, collect and close as needed. What's next?"**. Model down must not
mean campaign stalled.

### Classification

|          | Rule                                                                                          | Env override         |
| -------- | --------------------------------------------------------------------------------------------- | -------------------- |
| PM pane  | `cwd` basename matches `-pm[0-9]*$` (case-insensitive) **and** the label is not ticket-shaped | `PM_NUDGE_PM_RE`     |
| worker   | ticket-shaped label `^i[0-9]+-.*-D\S*A[0-9]+`                                                 | `PM_NUDGE_WORKER_RE` |
| campaign | a workspace with ≥ 1 surviving PM pane                                                        | —                    |

The worker regex **reclassifies**: a worker started inside the PM's own checkout has a PM-shaped
cwd, so cwd alone would name it the PM and hand the nudge to a busy worker. The ticket label wins.
Both regexes are inferred from observed naming, not guaranteed by herdr — hence the overrides.

For the *quiet* test, every non-PM pane in a campaign workspace counts as a worker, including
unlabelled ones. That is wider than "matches the worker regex" on purpose: an unlabelled busy pane
is still somebody's live work, and waiting costs one timer tick while typing over it does not.

### Firing rules

Fires only when the PM is `idle` or `done`, every other pane in its workspace is `idle`/`done`/gone,
and that has held continuously for `PM_NUDGE_DEBOUNCE` (default 300 s). It **never** fires while any
pane in the workspace is `blocked` — and a blocked pane *resets* the debounce window, so a workspace
that passed through a block earns its quiet period again from zero. `PM_NUDGE_COOLDOWN` (default
7200 s) stops an idle PM being re-nudged every tick.

Two things worth stating outright rather than leaving to be discovered:

- **`done` is a real herdr `agent_status`** alongside `idle`/`working`/`blocked`/`unknown`, and it
  is treated exactly like `idle` here: finished, not busy, not waiting on a human. Upstream herdr
  docs omit it; `mux-lib.sh` has always enumerated it. `unknown` is *not* quiet — it counts as busy.
- **A PM workspace with zero workers fires.** "Every worker is idle/done/gone" is vacuously true
  when the workers are gone, and a lone PM whose fleet finished and whose panes were then closed is
  the commonest shape of the exact situation this daemon exists for. Suppressing it would gut the
  feature, so the log says `(no worker panes present: vacuously quiet)` when this is why it fired.

### Safety ladder

| Mode           | What it does                                                                                                             |
| -------------- | ------------------------------------------------------------------------------------------------------------------------ |
| *(default)*    | Dry run: decide and log, touch nothing.                                                                                  |
| `--report`     | Dry run plus a per-workspace classification table on stdout. Cannot stage; `--report` forces dry mode.                   |
| `--stage-only` | `herdr pane send-text` — the text lands in the PM's input line, **unsubmitted**.                                         |
| `--send`       | Stage, then `send-keys Enter`. Requires `$STATE/pm-nudge.armed`; without it, degrades to a dry run and logs `NOT ARMED`. |

Before acting, `--send`/`--stage-only` re-read the pane's status **live** (the list snapshot can be
tens of seconds stale by the time the composer returns) and run the shared awaiting-human gate
(below). A pane showing a question or prompt, or one herdr will not let us read, gets **nothing**:
not Enter, and not staged text either, because in a select menu typed characters are keystrokes and
a digit picks an option. It records no cooldown, so the next pass retries.

Newlines are stripped from the nudge text, in the composer and again in the shell. An embedded
newline in a `send-text` payload submits it — which would silently turn `--stage-only` into a send.

### The composer

`pm-nudge-compose.py` reads a facts JSON on stdin, prints one sentence on stdout, and exits
non-zero on *any* problem so the sweeper falls back to the baseline. It is a standalone process,
not a Claude Code subagent turn: an in-session turn pays a 100–400 k-token prefix rewrite before it
thinks at all (~$0.169/call measured here) against ~$0.0005 for a bare Haiku call. Model id is the
**bare, undated** `claude-haiku-4-5` at $1.00 / $5.00 per 1 M input / output tokens.

`--dry-prompt` renders the exact prompt without a key or a token, so it can be reviewed and diffed.

The key comes from `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN` in the environment when either is
set. Otherwise the composer reads the `ANTHROPIC_API_KEY` line of a key file: `$PM_NUDGE_KEY_FILE`,
else `~/.config/anthropic/env`. Launchers strip secret-named variables, so the composer must not
depend on inheriting one. The file holds `export ANTHROPIC_API_KEY=...` or
`ANTHROPIC_API_KEY=...` (quotes allowed, last line wins); it is parsed, never sourced. A file that
is not a regular file, not owned by the user, or open to group or others is refused. No key and
no file exits 1 and names the places it looked. No message carries the key or a line of the file.

Facts fed to it: the campaign label, the PM's working directory and how long it has been quiet, the
labels of workers still present, the labels of workers whose panes have closed *since the quiet
window opened* (tracked in `pm-nudge/<ws>.seen`, so "all five finished" stays sayable after the
panes go), and — only if `~/agents/state/fleet-digest.json` exists, is fresh, and is small —
whatever that file holds. That last one is opportunistic: it does not exist on this machine, and
nothing degrades when it is absent.

### Install

```bash
bash ~/.claude/skills/autodev/bin/pm-nudge-install.sh
bash ~/.claude/skills/autodev/bin/pm-nudge-install.sh --no-venv   # timer only
AUTODEV_HOME=~/agents PM_NUDGE_SWEEP_EVERY=5min bash .../pm-nudge-install.sh
```

Deliberately **separate from `install.sh`**, which edits `settings.json` and owns three hooks. This
daemon touches no hooks at all — it is a timer and a venv — and folding it in would put an optional,
network-touching, API-key-using feature behind the switch that turns on the core harness.

It writes a systemd user timer (`pm-nudge-sweep.timer`, `OnBootSec=3min`, `OnUnitActiveSec=5min`)
with `KillMode=process` and a `TimeoutStartSec` backstop, falling back to a tagged cron line.
`ExecStart` is `pm-nudge-sweep.sh --send`, which is the *safe* choice and not the bold one: without
the armed file `--send` is inert, whereas `--stage-only` would write into panes from the moment the
timer started. **Installing arms nothing.**

The venv lands at `$AUTODEV_HOME/venv/pm-nudge` — under the runtime home, not in the repo, per the
code-vs-data rule above — and the sweeper invokes `$PM_NUDGE_VENV/bin/python` by absolute path,
never `python3`. Two traps the installer works around, both live on this machine:

- `python3` first on `$PATH` is anaconda, whose base env cannot import the SDK at all
  (`cannot import name 'validate_core_schema' from 'pydantic_core'`) — but a venv built *from* it
  gets a clean site-packages and works. `/usr/bin/python3` imports the SDK fine yet cannot build a
  usable venv, because Debian ships `ensurepip` in a separate `python3-venv` package. The
  interpreter probe therefore requires **`venv`, `ssl` *and* `ensurepip`** and proves each candidate
  before use.
- A `PYTHONPATH` exporting six research checkouts puts them *ahead* of the venv's site-packages, so
  a venv built precisely to be isolated is not. Every composer call runs `python -E -s`
  (`PM_NUDGE_PY_ARGS`), and the installer strips `PYTHONPATH`/`PYTHONHOME` while building.

### Control switches and tunables

| File under `$AUTODEV_HOME/state/` | Effect                                                                                                                                                                                                                                                                                      |
| --------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `pm-nudge.armed`                  | Arm `--send` (stage **and** Enter). Absent ⇒ `--send` is a dry run.                                                                                                                                                                                                                         |
| `disable-pm-nudge`                | Global kill switch. Beats armed, beats every mode.                                                                                                                                                                                                                                          |
| `pm-nudge/<ws>.since`             | Debounce marker: when the quiet window opened, plus the PM pane id it was earned against (herdr recycles pane ids).                                                                                                                                                                         |
| `pm-nudge/<ws>.seen`              | Workers observed during the open window, so departed ones stay nameable.                                                                                                                                                                                                                    |
| `pm-nudge/<ws>.cooldown`          | mtime of the last actual nudge.                                                                                                                                                                                                                                                             |
| `pm-nudge/<ws>.dry-noted`         | Rate-limits the dry-run "would have fired" notice to one per cooldown. Nothing consumes dry-run state, so an unarmed daemon would otherwise log the same line 288×/day forever. Deliberately a *separate* file: a dry run must never be able to suppress the first real nudge after arming. |

Env tunables: `PM_NUDGE_DEBOUNCE=300`, `PM_NUDGE_COOLDOWN=7200`, `PM_NUDGE_MAX_CHARS=240`,
`PM_NUDGE_COMPOSE_TIMEOUT=30`, `PM_NUDGE_PM_RE`, `PM_NUDGE_WORKER_RE`,
`PM_NUDGE_HERDR`, `PM_NUDGE_VENV`, `PM_NUDGE_PY`, `PM_NUDGE_PY_ARGS`, `PM_NUDGE_COMPOSER`,
`PM_NUDGE_DIGEST`, `PM_NUDGE_DIGEST_MAX_AGE`, `PM_NUDGE_KEY_FILE`. Log: `$AUTODEV_HOME/logs/pm-nudge.log`.

### What the rule actually selects here

`pm-nudge-sweep.sh --report`, run read-only against live herdr on 2026.08.28 23.41 (one workspace label anonymized):

```
WS   LABEL      PM-PANE   PM-ST    VERDICT
w1   ProjA      w1:p7G    blocked  HOLD: blocked pane(s) w1:p7G
w7   main       -         -        excluded: no pane cwd matches the PM regex
w8   ARC        -         -        excluded: no pane cwd matches the PM regex
w9   Papers     -         -        excluded: no pane cwd matches the PM regex
wB   T3         wB:p21    blocked  HOLD: blocked pane(s) wB:p21
wE   House      -         -        excluded: no pane cwd matches the PM regex
wF   plasma     wF:p1R    done     HOLD: blocked pane(s) wF:p50
wG   Gracie     wG:p4F    idle     FIRE: 1 worker all idle/done, quiet 464s >= 300s
wH   SCM        wH:p1B    done     FIRE: 1 worker all idle/done, quiet 464s >= 300s
wJ   NS         wJ:p2Z    idle     FIRE: 0 workers (vacuously quiet), quiet 464s >= 300s
wP   Carmel     wP:p1     working  HOLD: PM is working
```

Seven campaigns (`w1 wB wF wG wH wJ wP`); Alon's four ordinary working spaces (`w7` main, `w8` ARC,
`w9` Papers, `wE` House) are correctly *not* campaigns — none of their pane cwds is PM-shaped, even
though several of their panes carry ticket-shaped labels. `wH` is the reclassification case: both
its panes sit in `.../scm-pm2`, and the ticket label on `wH:p28` is what makes `wH:p1B` the PM.
`wJ` is the vacuous case. Statuses move minute to minute; re-run `--report` for the current picture.

## Known limits (the fragile, unsupported link)

- Driving an agent by sending keys to its pane (herdr or tmux) is **not officially supported**; mid-typing collisions are
  possible. Both watchers gate on a real idle check and **defer** while the pane is busy
  (long turn, `/compact`, or background agents) — the host queues input while busy, so a
  perpetually-busy run may have no safe injection window until it next goes idle.
- **A pane awaiting the human is never typed into.** An open `AskUserQuestion` menu or permission
  prompt does not queue input: Enter *answers* it with the pre-highlighted option (usually the
  `(Recommended)` one), and the agent records that as the owner's decision. This happened twice on
  2026-09-23. `mux_awaiting_human` in `mux-lib.sh` detects it from herdr's `blocked` status or from
  the dialog's own chrome at the bottom of the pane (`Esc to cancel`/`Enter to select` footers, the
  `❯ N.` selector, numbered Yes/No rows), and fails **safe**: an unreadable or blank pane counts as
  awaiting. `mux_send_line`, `mux_stage_text` and `mux_send_key` all re-check it and refuse
  (exit 3) at the keystroke, so no sender can skip it; `mux_busy` also counts it as busy so the
  watchers' waits treat it like a running turn. Senders log `DEFER awaiting-human` and retry on the
  next sweep/Stop; a deferral stamps no cooldown and no abort count, and never escalates into a send.
  `mux_send_key --own-prompt` is the one bypass, for a dialog the caller's own command just opened
  (Codex's `/compact` confirmation).
  Fixtures: `test/fixtures/panes/`; tests: `test/test-awaiting-human.sh`.
- **A pane where a person is typing is never typed into** (I-970). Right before the keystroke the
  same three senders read the composer twice, 30 s apart, on every pane. Both reads must show the
  harness's empty composer (`limit-banner.py --composer-clear`), unchanged. For a send of text into
  a Claude pane under herdr, a composer that holds only the harness's faint suggested prompt counts
  as empty (I-1494): every character in it is faint in one more read with its codes. Text, an unknown
  placeholder or layout, an unreadable screen, a scrolled pane, or a turn that started during the
  wait refuses with `MUX_REFUSAL_REASON=composer-busy`. Callers log `DEFER composer-busy` and retry
  on their next tick. One quiet window covers a line sent in two parts (tmux's text then Enter, or
  the PM-nudger's stage then Enter): between the parts the guard reads once, after a 1 s settle, and
  the composer must hold exactly our text, so one send costs 31 s, not 61 s. Codex's footer is read
  by its fixed shape (model row, keys row, split-off `N% context left`, each at most once), so a
  draft line that reads like a footer row is still a draft. A scrolled pane alone is not a person
  (I-1023): the auto-handoff watcher still types its reload, `/handoff` or `/compact` into a
  scrolled herdr pane when the pane is unfocused, its live bottom was read from the scrollback
  (never the viewport), both reads agree on composer, scroll offset and focus, and one more read of
  offset and focus right before the keys still agrees. Before that, the pane must have sat
  unfocused at one scroll offset for 10 min (`MUX_SCROLL_STILL_S`), seen on two reads that far apart
  (two watcher passes): the first sighting is kept per pane and per herdr terminal (`terminal_id`)
  in `state/scroll-still/`, with our session and the pane's agent session in it, and timed by the
  kernel's uptime under one boot id, not the wall clock (I-1023 r5). A changed offset, a focus,
  the live bottom, another terminal or session (A, then B, then A again counts), a reboot, an
  unreadable record, and any refusal on the way to the keys other than this hold (a dialog, a
  presence refusal, an unreadable screen, a draft, the watcher's busy gate) start the clock again.
  A record that cannot be removed leaves a mark in `state/scroll-still-reset/`, and the pane stays
  held until a later reset succeeds. A draft of whitespace alone (blank lines, spaces, a tab,
  U+3000) is a draft, and a blank line typed between the two reads is a change; on tmux, whose
  read may keep row padding, trailing spaces alone cannot be judged. Until then the pane is held
  (`composer-busy (scrolled-held)`), as before I-1023. Its opt-in (`MUX_SCROLLED_OK=1`) is set
  after it sources `mux-lib.sh`, which drops any inherited copy, so no other sender can inherit
  it. A focused scrolled pane refuses as `scrolled-focused`; every other sender, and tmux copy mode,
  still refuses a scrolled pane. Known limits, held by no check here: herdr reports no input
  events, so two equal reads cannot prove that nobody scrolled, focused, typed and erased, and put
  everything back in between (the at-bottom two-read rule has the same limit); and a scrollback
  read is trusted to be current: the parser requires the composer to be the lowest box, with a
  row under it that proves it live, and the seat's tag must sit in the last 12
  rows, but a stale read of the same session that meets both would pass. The box decides, not the
  rows under it (I-1485): the first or the second row under the box must match the whole shape of
  a status row the parser knows (the status line, the context bar, the mode footer, the update and
  `/clear` notices, the `Context:` and `Background tasks:` rows), never just its start. An unknown
  row, such as Claude Code's list of running agents, is no draft and no proof. It refuses only
  when it can be another composer, a dialog, another agent's view or a person at work (a history
  search, a paste, speech, a stashed draft): a rule, a prompt glyph, a numbered option, the words of
  these states (also when a narrow pane wraps them over two rows), `◯ main`, or a row at column 0.
  A row that herdr's unwrapped read glues to the end of a full row counts as a row: `row_starts`
  works out from the columns where one can start, and in a doubt a marker there refuses.
  The compared region holds the box, the known rows, and the first part of the first two unknown
  rows over the agent list, which names the mode, also when the status line has two rows; so a
  changed mode is a change, and the clock and the token counts of that list are none. For this
  watcher, every
  `pane get` after a screen read refuses when herdr reports the pane `blocked` (a menu opened
  after the read), at the live bottom as well as scrolled (`composer-busy (blocked)`; the last
  check of a scrolled pane, right before the keys, logs it as `changed`).
  Threat model (Methods order 486.1): the guard protects against accidental drafts, meaning any
  free text a person types. It does not protect against a draft built to mimic the empty composer
  or the status rows. Two limits follow, and the row shapes are not narrowed further to chase them:
  a fake empty box (a rule line, a bare `❯`, a rule line) typed inside a draft reads as the live
  composer; typed text that fits a status-row shape reads as that status row.
  Two more limits are named, not fixed (I-1023 r5). The send is not atomic: between the last `pane
  get` and the keys there is a short window in which a person can focus the pane and type, or a
  menu can open; herdr has no conditional send, and the upstream request covers it. At the live
  bottom a focused pane takes the line, as on `main`: this change does not alter the
  focused-at-bottom rule.
  A status row's location takes any folder name `cc_location` renders on one row (`my [repo]`,
  `trial  1`; I-1023 r7). One more limit is named: `cc_location` prints names through `printf %b`,
  so a folder name holding `\n`, `\r`, `\b` or `\c` does not render on one row, and that status row
  is refused. The guard then holds the send; it never types. The status line's model place takes
  the display name (`Opus 5.5`) or, for a model the harness has no name for, its raw id
  (`claude-opus-5-6[1m]`: `claude-`, then lower-case letters, digits, `-` and `.`, and an optional
  bracketed suffix); the rest of the row keeps its whole shape. A refusal says what it saw, in
  words with its length, on the refusal line, the watcher's `DEFER` line and both notices: no
  composer found; a row under the composer that is not a known status row (the composer itself
  may be empty: an unknown status row is the likely cause); text in the composer; blank text in
  the composer. It never carries the text.
  Nothing pages: a send that one tool has deferred this way for 10 min leaves the seat one line in
  its lane inbox through `session-send`, naming the
  tool, the command and the reason, and sends the same line to the seat's owner: the plane's
  `.pm/config.json` `persona` for a PM manager seat (its workdir, symbolic links and `..`
  resolved, is the plane's primary checkout), `persona:method` for a Persona seat (only a
  `persona:<name>` value of `AUTODEV_ALERT_LANE_TO` replaces it); never Slack, never the PI. The
  owner's copy keeps its own flag, set only when the lane answers DELIVERED or QUEUED, so a failed
  one is tried again at the next refusal. A send that goes through resets the count. Tests:
  `test/test-scrolled-pane.sh`. The 30 s
  wait runs under each caller's lock (the watcher's cycle lock, the resume lock, the PM-nudger's
  cycle lock); every other taker of those locks skips and retries, none blocks on them. Two callers
  cannot wait for their next tick. The resume watcher runs from Stop events, and clearing a draft
  makes none, so at reset it keeps its wait record and lock and retries every 30 s until the send
  goes, the session completes a turn, the banner leaves, or 2 h pass (then one lane notice,
  nothing typed). The PM-nudger's unit is killed at 180 s, so it starts a workspace's send only
  while a whole send (composer timeout + 31 s + slack) fits in its 150 s budget
  (`PM_NUDGE_BUDGET`); the rest log `DEFER budget` and go first in the next run's order
  (`state/pm-nudge/deferred`). A workspace whose PM holds a draft costs one composer call, then
  backs off for 300 s (`PM_NUDGE_DRAFT_BACKOFF`, `state/pm-nudge/<ws>.draft`): no model call and
  no cooldown until it ends, so one seat's draft cannot keep the later campaigns from their nudge.
  Tests: `test/test-composer-guard.sh`, `test/test-limit-resume.sh`, `test/test-pm-nudge.sh`.
- `/compact` cannot be triggered by the model or a hook — only the user or the external
  watcher (via herdr or tmux). The host does not reliably auto-continue after `/compact`; the watcher's explicit
  continue-send (and the `SessionStart(compact)` hook) is what resumes.
- **The awaiting-human check is a heuristic over rendered text**, not a supported API: it greps
  the bottom of the pane for dialog chrome. It is deliberately biased (unreadable means awaiting),
  but a novel dialog with chrome it has never seen could still read as "clear" unless herdr's own
  detector reports it `blocked`.
- **PM-nudger's classification regexes are inferred** from observed campaign naming, not
  guaranteed by herdr, and are env-overridable for exactly that reason.
- **Phoenix unverified-live premises** (can't be probed without a real limit; the
  parse→wait→continue path is dry-run-verified): (a) that the `Stop` hook fires when a turn
  is cut off by the limit; (b) that the reset time the banner states is when work can resume.
  Phoenix no longer types `/usage-credits`: on this host (client 2.1.326) it opened a "Select
  login method" picker in 12 of 19 sends, which covered the pane for hours.

## Uninstall

Restore the pre-install backup the installer wrote next to your settings
(`settings.json.bak.autodev.<epoch>`), or remove the three entries whose commands point at
`.../autodev/bin/` from `hooks.Stop`, `hooks.SessionStart`, and `statusLine`.
