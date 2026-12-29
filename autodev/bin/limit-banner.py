#!/usr/bin/env python3
"""Read a Claude Code pane's text on stdin and judge its usage-limit banner.

Pure: reads stdin and the clock (or --now), writes one line to stdout, and
touches no file. session-resume-watch.sh runs it on every check, so the tests
feed it exactly what the watcher reads.

A banner counts only when it is LIVE: the newest thing the session wrote. Read
from the bottom of the pane, the screen must hold, in this order and nothing
else:

  status rows      at most MAX_STATUS non-empty rows under the composer box
  composer box     a rule, the prompt row(s) starting with the prompt glyph, a rule
  trailer rows     only the rows Claude Code itself prints under a limit banner
                   (TRAILERS below); blank rows are skipped
  the banner       "⎿  You've hit your <kind> limit · resets <when>"

Anything else between the banner and the composer box (the session's own
output, a menu, a later prompt) means the banner is history, and nothing is
detected. A dialog drawn over the composer (the login picker) leaves no
composer box, so nothing is detected under it either.

Reset time. The banner gives a clock time ("7:30am"), sometimes with a date
("Nov 16, 8am"), and an optional IANA zone. The turn summary under it
("✻ Sautéed for 41s · done 6:35 AM") gives the banner's own clock time B, in
the host's local zone. The reset is:

  dated banner   that date and time (this year; next year if that is more
                 than half a year back);
  clock banner, B known
                 the first instance of the clock time at or after B: B's date
                 when the clock time is not earlier than B, else the next day.
                 So it is tomorrow only when the clock time has passed today
                 AND the banner is newer than it ("resets 12:05am" under
                 "done 11:57 PM" is the next day);
  clock banner, no turn summary
                 today only, and only while it is still ahead. Never tomorrow:
                 without B, tomorrow is a guess.

A reset that is not in the future detects nothing.

Output (one line):
  detect  "reset=<epoch> human=<label> kind=<kind>", exit 0
  none    "none reason=<token>", exit 1, token one of
          no-banner | no-composer | not-newest | no-reset | reset-passed |
          banner-time-unknown

Other modes:
  --live-only        exit 0 while a live banner is on screen, whatever its time
  --composer-clear   exit 0 when the screen ends in an EMPTY composer box
                     (Claude Code's box by default). With --harness codex the
                     composer is Codex's prompt row over its status rows, and a
                     known placeholder (CODEX_PLACEHOLDERS) counts as empty;
                     --harness any accepts either. --expect TEXT asks instead
                     that the composer hold exactly TEXT (whitespace ignored, so
                     the harness's own wrapping cannot fail it). Claude's box
                     must have a known status row as the first or second row
                     under it, and no row that can be another composer or a
                     dialog; other unknown rows do not matter (I-1485).
                     --region also prints the composer region (the composer and
                     the rows under it, for Claude the known ones only), for the
                     send guard to compare two reads.
                     Whitespace typed alone is still a draft (I-1023 r5): a
                     blank row, a tab or a U+3000 inside the box refuses, and
                     --exact-spaces (a herdr read, whose rows carry no
                     padding) also refuses a space beyond the one after "❯".
                     Under Codex's prompt row, a blank row beyond its one gap
                     row above the footer is a typed newline (I-1023 r6).
                     A refusal writes one stderr line, "composer-clear: refused
                     class=<no-box|status-row|box-text|box-space> len=<n>:
                     <words>": the kind of row read as text, its length, and
                     the same in words (CLASS_WORDS), never the text (I-1046).
                     The send guard logs it.
                     --suggestion (Claude Code only) reads two screens from
                     stdin, the plain read, a NUL, then the same pane read with
                     its codes, and also takes a composer that holds nothing but
                     the harness's faint suggested prompt (only_suggestion,
                     I-1494). Only the send guard asks for it, before it types
                     text. The other users of --composer-clear
                     (mux_presence_flag_recheck, the sweep's
                     _limit_wait_screen_check_locked, and composer_clear in
                     session-resume-watch.sh) stay on plain text, where a
                     suggestion refuses: they only keep a flag, or a pane's line
                     on needs-owner.list, longer.
  --describe         print "key=<Escape|Ctrl-C> screen=<one line>": what the
                     bottom of the screen shows and the key that would clear it
  --evidence         after the one line above, a second line for the log-only
                     proof: "verdict=live" or "verdict=history:<reason>" (this
                     run's own result), then "banner=<row>", the banner row it
                     matched (else the newest row naming a limit, else empty),
                     shell-quoted, control characters blanked, at most
                     BANNER_MAX characters. Same exit code; judges nothing anew.
"""

import argparse
import datetime as dt
import functools
import re
import shlex
import sys
import time
import unicodedata

MAX_STATUS = 6        # non-empty status rows allowed under the composer box
# How far composer() looks for Claude's lower rule: the status rows and, under the
# mode row, the list of running agents (I-1485). From 2.1.332's bundle (`ECe`): a
# "● main" row, a window of 5 agents, one "N more" row, then one row per workflow,
# with no limit. The send guard wants the session's tag in the last 12 rows of the
# screen (mux_screen_present_once), so it serves no more than 10 rows under the
# status row and the mode row. A row splits into at most 3 pieces (GLUE_SPACES:
# the name's column, the description, the right end).
MAX_UNDER = MAX_STATUS + 3 * 10
MAX_COMPOSER = 12     # prompt rows allowed inside the composer box
BANNER_MAX = 200      # characters of the banner row --evidence prints

RULE = re.compile(r"^\s*─{3,}[─\s]*$")
# A renamed session's title sits inside the composer's upper rule
# ("──── my-seat ─"); that rule may carry it, the lower one never does.
TITLED_RULE = re.compile(r"^\s*─{3,}.*─\s*$")
# Codex draws no box: its prompt row starts with "›" and its status rows sit
# under it. Only rows that name its own chrome count as status; any other row
# under the prompt is composer text. Its empty composer shows a dimmed
# placeholder, which plain text cannot tell from typed text, so only the
# placeholders listed here read as empty; any other text refuses.
CODEX_PROMPT = re.compile(r"^\s*›(\s|$)")
# Codex's footer has a fixed shape. Top to bottom, each row at most once:
#   the model row   "model · path · Context 18% used · thread"
#   the keys row    "← for agents · ? for shortcuts"
#   the left piece  "50% context left", split off the keys row's right end
# A row is given the highest role it matches; read bottom-up, each row's role
# must rank above the one below it. So the footer is at most three rows, and a
# row above the model row (or a second keys or left row) is composer text,
# however much it reads like chrome: a draft whose second line is "50% context
# left" stays a draft (I-970).
CODEX_FOOTER = (
    re.compile(r"\d+% context left"),
    re.compile(r"[?←] for (shortcuts|agents)"),
    re.compile(r"Context \d+% (used|left)"),
)
CODEX_STATUS = re.compile("|".join(r.pattern for r in CODEX_FOOTER))
CODEX_PLACEHOLDERS = ("Ask Codex to do anything", "Ask a follow-up question")
PROMPT = re.compile(r"^\s*❯(\s|$)")
OPTION = re.compile(r"^\s*❯\s*\d+\.")
# The rows Claude Code draws under its composer box. Each is matched WHOLE on
# the stripped row (fullmatch: anchored at both ends), and only the parts the
# harness fills in vary: numbers, a percent, a clock time, a model name, a
# repo, a branch, a worktree name. A row that merely starts like one of them
# ("Context: unsent draft", "AUTO-HANDOFF arbitrary draft") is not one (I-1023
# r3). One of them as the first or the second row under the box is the proof that
# the box is live; under_refusal() says what the other rows may be (I-1485).
_TOK = r"\d+(?:\.\d+)?[km]?"                     # 87.4k, 200k, 1m, 812
# cc_location prints the branch as git names it (`symbolic-ref --short`), the
# short SHA when detached, or "?" (I-1023 r6). So a branch takes every character
# git allows in a ref name: none of the ASCII controls, space, "~", "^", ":",
# "?", "*", "[" or a backslash (git-check-ref-format). "fix#123", "feat=foo" are
# branches; "*" after one is cc_location's dirty mark.
_REF_CHAR = r"[^\s~^:?*\[\\\x00-\x1f\x7f]"
_BRANCH = r"(?:" + _REF_CHAR + r"+|\?)"
# A repo or worktree name is a folder's basename, printed as it is: a folder
# may hold any character but "/" and NUL, so "my [repo]", "trial  1" (two
# spaces) and " x ][" are all names cc_location renders (I-1023 r7). A name
# therefore takes any run of characters on the row; the "@", the branch and
# the bracketed marker after it, and the head of the row before it, still
# have to be there. Named limit: a name holding a backslash escape that
# cc_location's `printf %b` turns into a row break, a cursor move or a stop
# (`\n`, `\r`, `\b`, `\c`) does not render on one row, so its status row is
# refused (the guard holds the send; it never types).
_NAME = r".+"
# Claude Code's own /goal marker, drawn at the right end of the status row
# (I-495).
_GOAL = r"◎ /goal (?:active|paused)(?: \(\d+[smhdw]\))?"
# Claude Code's credits notice (the words in _CREDITS), drawn at the right end
# of the status row once the account runs on credits; the exact words only
# (I-1061). It is read, never sent. Like the "new task?" notice (I-1046), a
# running /goal marker follows it, joined by " · ".
_CREDITS = r"Now using usage credits(?: · " + _GOAL + r")?"
# Claude Code's context notices, drawn at the right end of the status row the
# same way (I-1198), each in its exact words. From 2.1.332's bundle: `mee`
# writes the token warning, a notification that a /goal marker follows with
# " · "; its hint is `v8e("warning")`, a /model command for a 1M-context model,
# or "/compact to free up space" after "Context low". `sut` writes the uncached
# notice, at 50k tokens or more. A percent is a whole number from 0 to 100.
_PCT = r"(?:100|[1-9]?\d)%"
_MODEL_1M = r"/model (?:opus|sonnet)\[1m\]"
_MODEL_HINT = r"(?: · " + _MODEL_1M + r")?"
_CONTEXT_WARNING = r"(?:" + r"|".join((
    _PCT + r" context used",
    r"(?:100|[1-9]\d?)% until auto-compact",
    r"auto-compact next",
)) + r")" + _MODEL_HINT
_CONTEXT_LOW = (r"Context low \(" + _PCT + r" remaining\)"
                r"(?: · (?:" + _MODEL_1M + r"|/compact to free up space))?")
_GOAL_JOINT = r"(?: · " + _GOAL + r")?"
_UNCACHED = r"~(?:[5-9]\d|[1-9]\d{2,3})k uncached · /clear to start fresh"
_CONTEXT_NOTICE = (r"(?:(?:" + _CONTEXT_WARNING + r"|" + _CONTEXT_LOW + r")" + _GOAL_JOINT
                   + r"|" + _UNCACHED + r")")
# cc-statusline.sh: badge, session tag, AUTODEV, model and tokens, (pct%),
# cache⌛hh:mm:ss, cc_location's "repo@branch[*] [wt:name]|[primary]|[!primary]",
# spar:N%, the PM questions badge. A model name is capitalised words with an
# optional version ("Opus 4.8", "Claude"), or the raw model id the harness
# shows for a model it has no display name for: "claude-", a lower-case letter,
# then lower-case letters, digits, "-" and ".", at most 64 characters in all,
# with an optional bracketed suffix ("[1m]") (I-1198).
_MODEL_ID = r"claude-[a-z][a-z0-9.-]{0,56}(?:\[[0-9]+[a-z]+\])?"
_STATUS_LINE = (
    r"[^\w\s❯]{1,3}\s+"
    r"(?:AUTO-HANDOFF: (?:ARMED|DRY-RUN|OFF|NO PANE|UNREACHABLE)"
    r"|AUTO-HANDOFF STUCK — /compact yourself"
    r"|AUTO-RESUME @ (?:reset|(?:[A-Z][a-z]{2}\d{1,2} )?\d{1,2}(?::\d{2})?[ap]m))"
    r"(?:\s+⟨cc:[A-Za-z0-9._-]+⟩)?"
    r"(?:\s+AUTODEV)?"
    r"\s+(?:[A-Z][A-Za-z]*(?: [A-Z][A-Za-z]*)?(?: \d+(?:\.\d+)*)?|" + _MODEL_ID + r") " + _TOK +
    r"(?: \(\d+(?:\.\d+)?%\))?"
    r"(?:\s+cache⌛\d{2}:\d{2}:\d{2})?"
    r"(?:\s+" + _NAME + r"@" + _BRANCH + r"\*? \[(?:wt:" + _NAME + r"|primary|!primary)\])?"
    r"(?:\s+spar:\d+(?:\.\d+)?%)?"
    r"(?:\s+❓ \d+ Qs(?: — WAITING ON YOU)?)?"
    # the /goal marker, the credits notice or a context notice, right-aligned
    # on the same row (I-495, I-1061, I-1198)
    r"(?:\s+(?:" + _GOAL + r"|" + _CREDITS + r"|" + _CONTEXT_NOTICE + r"))?")
# cc-context-bar.sh: the bar (colour cells read as spaces; NO_COLOR letters,
# "." free, "#"/"╱" buffer), then up to four "■ name size" legend items (with an
# ellipsis after them), "used/window" and the no-snapshot hint. It draws a
# legend item only for a category above zero, so at zero tokens the row is
# the bar and "0/200k · run /context for categories" alone (I-1023 r7).
_BAR_ITEM = r"(?:■|[MmSTPIAO]) [a-z0-9_-]+ " + _TOK
_CONTEXT_BAR = (
    r"(?:(?:[MmSTPIAO.#]+|╱+)\s+)?"
    r"(?:" + _BAR_ITEM + r"(?: · " + _BAR_ITEM + r"){0,3}(?: …)?\s+)?"
    + _TOK + "/" + _TOK + r"(?: · run /context for categories)?")
# The mode row while work runs in the background (I-495, I-1198): the mode, the
# work's label, then the hint. Taken from Claude Code 2.1.332's bundle, where
# `ron` and `Kkt` write the label, `$ee` adds "needs your input" or, for one
# ultraplan, "↓ to view", and the footer `zpt` puts the row together; check
# them again at each harness update. A count and its noun agree in number.
_PLURAL = r"(?:[2-9]|[1-9]\d+)"


def _count(noun):
    """'1 <noun>' or '<N> <noun>s' for N of 2 or more."""
    return r"(?:1 " + noun + r"|" + _PLURAL + r" " + noun + r"s)"


_NEEDS_INPUT = r"(?: · needs your input)?"
_BG_LABEL = r"(?:" + r"|".join((
    _count("shell") + r"(?:, " + _count("monitor") + r")?",
    _count("monitor"),
    _count("background agent"),
    _count("background task"),
    _count("scheduled task"),
    _count("team"),
    _count("background dynamic workflow"),
    _count("Artifact comment monitor"),
    _count("MCP task"),
    r"◇ " + _count("cloud session"),
    r"◇ " + _count("cloud dynamic workflow"),
    r"dreaming",
    r"auto-mode scan",
    r"saving memories",
)) + r")" + _NEEDS_INPUT
_ULTRAPLAN = r"(?:◆ ultraplan ready|◇ ultraplan needs your input|◇ ultraplan)" + _NEEDS_INPUT
# The segments that can stand between the mode and the label, or after the plain
# mode row's key hint (I-1204). From the same bundle, 2.1.332: `zpt` draws, in
# this order, the mode, the agents hint of a background session, the
# pull-request segment, the label and the hint; a session in the foreground has
# the agents hint after the pull-request segment. `TQs` writes the badge (a
# GitHub "PR #N" or a GitLab "MR !N"; its review state is only a colour), `Evr`
# the two notices drawn in the badge's place, `VG` the agents hint. On a narrow
# pane `zpt` leaves out "(shift+tab to cycle)" beside a badge. Not here, because
# their words are not fixed: footerLinksRegexes links, the footer indicator and
# an artifact's title.
_PR_SEG = r"(?:" + r"|".join((
    r"PR #[1-9]\d*",
    r"MR ![1-9]\d*",
    r"gh auth login for PR status",
    r"install gh for PR status",
)) + r")"
_AGENTS = r"← (?:" + r"|".join((
    r"for agents",
    r"1 agent",
    r"(?:[2-9]|[1-9]\d|99\+) agents",
    r"(?:[1-9]\d?|99\+) done",
)) + r")"
_CYCLE = r" \(shift\+tab to cycle\)"
_PLAIN_TAIL = r"(?:" + r"|".join((
    _CYCLE + r"(?: · " + _AGENTS + r")?",
    r"(?:" + _CYCLE + r")?(?: · " + _AGENTS + r")? · " + _PR_SEG,
    r"(?:" + _CYCLE + r")? · " + _PR_SEG + r" · " + _AGENTS,
)) + r")"
_BG_ROW = (
    r"(?:[⏵⏸]{1,2} )?"
    r"(?:auto mode|accept edits|plan mode|bypass permissions|don't ask|manual mode) on · "
    r"(?:" + _AGENTS + r" · )?"
    r"(?:" + _PR_SEG + r" · )?"
    r"(?:" + _BG_LABEL + r"|" + _ULTRAPLAN + r"(?: · ↓ to view)?)"
    r" · ↓ to (?:manage|resume subagent)")
_PLAIN_ROW = r"(?:[⏵⏸]{1,2} )?(?:auto mode|accept edits|plan mode|bypass permissions) on" + _PLAIN_TAIL
MODE_ROW = re.compile(_PLAIN_ROW + r"|" + _BG_ROW)
CLAUDE_STATUS = tuple(re.compile(p) for p in (
    _STATUS_LINE,
    _CONTEXT_BAR,
    _PLAIN_ROW,
    _BG_ROW,
    r"\? for shortcuts",
    r"✔ Update installed · Restart to apply",
    # the notice, split off the status row; with a /goal running, the marker
    # follows it on the same split-off row, joined by " · " (I-1046)
    r"new task\? /clear to save \d+(?:\.\d+)?k tokens(?: · " + _GOAL + r")?",
    r"Context: (?:\[[█░]+\] )?" + _TOK + r" / " + _TOK,
    r"Background tasks: \d+ running",
    # the /goal marker split off its status row by a long padding run (I-495)
    _GOAL,
    # the credits notice split off the same way (I-1061)
    _CREDITS,
    # a context notice split off the same way (I-1198)
    _CONTEXT_NOTICE,
))

# herdr's unwrapped read can glue a full-width row to the next one, so the
# banner may follow a long run of padding on its row. Anything else before the
# tool-result glyph (prose quoting the banner) does not count.
BANNER = re.compile(
    r"(?:^|\s{2,})⎿\s+You['’]ve hit your (?P<kind>[^·]*?)\s*limit"
    r"(?:\s*·\s*resets\s+(?P<when>.+?))?\s*$")
ANY_BANNER = re.compile(r"hit your [^·]*limit", re.IGNORECASE)

WHEN = re.compile(
    r"^(?:(?P<mon>Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?\s+"
    r"(?P<day>\d{1,2}),?\s+)?"
    r"(?P<h>\d{1,2})(?::(?P<m>\d{2}))?\s*(?P<ap>[ap])\.?m\.?"
    r"(?:\s*\((?P<tz>[A-Za-z_]+(?:/[A-Za-z0-9_+-]+)+|UTC)\))?\s*$",
    re.IGNORECASE)

DONE = re.compile(
    r"^✻\s+\S+\s+for\s+[0-9hms ]+·\s+done\s+"
    r"(?:(?P<wd>Mon|Tues|Wednes|Thurs|Fri|Satur|Sun)day\s+)?"
    r"(?P<h>\d{1,2}):(?P<m>\d{2})\s*(?P<ap>[AP])M(?:\s+·.*)?$")

TRAILERS = [
    re.compile(r"^/usage-credits to finish what you['’]re working on\.?$"),
    re.compile(r"^●\s+Usage limit reached(?: again)? · continuing automatically at .+ · esc to cancel$"),
    re.compile(r"^●\s+Goal paused · usage limit reached · continues automatically when it resets$"),
    DONE,
]

MONTHS = {m: i + 1 for i, m in enumerate(
    "jan feb mar apr may jun jul aug sep oct nov dec".split())}
WEEKDAYS = {"mon": 0, "tues": 1, "wednes": 2, "thurs": 3, "fri": 4, "satur": 5, "sun": 6}


# The multiplexer's unwrapped read glues a full-width row to the row after it:
# a rule runs straight into the prompt ("────❯ ") or into the indented status or
# mode row under the box ("────   <status row>"), and a padded row into the next
# one's text. Split those back apart before reading the structure.
# INDENT_RULE reads only the head of a raw row, from column 0, where the box's
# rules start (composer_box, I-1208).
GLUE_SPACES = re.compile(r"(\s{24,})")
LEAD_RULE = re.compile(r"^(\s*─{20,})(?=[^─\s])")
# A rule, plain spaces (they stay with the row after it), then that row. Not a
# titled rule, which ends in "─".
INDENT_RULE = re.compile(r"^(─{20,})(?= +[^─\s])(?!.*─\s*$)")
# A titled upper rule run into the prompt row ("──── my-seat ─❯ "), split at the
# first prompt glyph, so that a glyph in a draft after it stays in the draft.
TITLE_PROMPT = re.compile(r"^(\s*─{20,} .*?─)(?=❯(?:\s|$))")
# A row of the conversation: its bullet at column 0. A tool result's mark is no
# sign of one: it is indented, as a draft's rows are (I-1208).
TALK = re.compile(r"[●·✢✳✶✻✽]\s")
# An earlier slash command, and the first row of its result, which stands under the
# command's last row. The harness draws a plain space after an earlier prompt's
# glyph; the no-break space is the live prompt's (PROMPT_SEP), so not a command's.
COMMAND = re.compile(r"❯ /\S")
RESULT = re.compile(r"\s*⎿")
# The upper rule run into the first row of a draft: the prompt glyph, the shell
# mode's "!", or the draft's indent, right after a rule sign. When that row ends in
# a rule sign too, the two read as one titled rule. A title may hold the same signs:
# upper_edge tells the two apart (I-1208).
RULE_DRAFT = re.compile(r"─(?:[❯!]\s|\s\s)")
RULE_RUN = re.compile(r"─{20,}")
TAIL_RULE = re.compile(r"(?<=[^─\s])(─{20,}\s*)$")
# Whitespace other than a plain space (a tab, U+3000, a no-break space): the
# harness draws none inside its composer box, so it is typed (I-1023 r5).
ODD_SPACE = re.compile(r"[^\S ]")
# The one exception: the separator Claude Code draws right after the prompt
# glyph. It was a plain space; Claude Code 2.1.332 draws a no-break space
# (U+00A0) there, on the empty prompt row and under a draft alike, and herdr
# returns it as drawn (I-1046). That one character is chrome and reads as the
# plain space; any whitespace after it is still typed.
PROMPT_SEP = re.compile(r"^( *❯)\u00a0")


def widths(text):
    """(fewest, most) terminal columns that text[:i] takes, for each i from 0 to
    len(text). They differ where terminals do: at a sign made of several code points
    (joined signs, a skin tone, U+FE0F), a combining letter, a code point this Python
    does not know (I-1208)."""
    fewest = most = 0
    joined = False
    yield 0, 0
    for c in text:
        kind = unicodedata.category(c)
        width = 2 if unicodedata.east_asian_width(c) in "WF" or kind == "Cn" else 1
        if kind in ("Mn", "Me", "Cf"):
            most += c == "\ufe0f"
        else:
            most += width
            if not (joined or kind in ("Mc", "Cn") or "\u1160" <= c <= "\u11ff"
                    or "\U0001f3fb" <= c <= "\U0001f3ff"):
                fewest += width
        joined = c == "\u200d" or unicodedata.combining(c) == 9   # a joiner, a virama
        yield fewest, most


def columns(text):
    """(fewest, most) terminal columns `text` takes (widths)."""
    *_, whole = widths(unicodedata.normalize("NFC", text))
    return whole


@functools.lru_cache(maxsize=None)
def row_starts(text, width):
    """The places where a row of the screen can start inside the raw row `text`, on a
    pane `width` columns wide: for each edge of a pane that `text` reaches, the indexes
    that can stand at column 0. The raw row's own start is the first. An edge has one
    index, or several where the columns leave a doubt: where terminals count a sign
    differently (widths), and after a wide sign, for a terminal can leave the last
    column of that row empty, which the read does not show. A wide sign that meets
    that last column wraps, and then it stands at column 0 itself: the index before it
    is one of that edge's too (I-1485). test-composer-guard.sh (G25) compares this
    with a model terminal."""
    edges = {0: {0}}
    empty, pane, before = 0, -1, (0, 0)   # `empty`: columns that may be missing, one a pane
    sign, start = 0, 0        # the last sign that takes a column, the columns before it
    for i, (fewest, most) in enumerate(widths(text)):
        step = fewest - before[0], most - before[1]
        if step[1] and step != (0, 1):   # (0, 1): U+FE0F and such widen the sign before
            sign, start = i - 1, before[1]
        if step not in ((0, 0), (1, 1)):
            if start // width != pane:
                pane = start // width
                empty += 1
            if (start + empty) % width == 0:
                edges.setdefault((start + empty) // width, set()).add(sign)
        before = fewest, most
        edge = (most + empty) // width
        while edge and edge * width >= fewest:
            edges.setdefault(edge, set()).add(i)
            edge -= 1
    return [sorted(edges[edge]) for edge in sorted(edges)]


def at_column_0(head, width):
    """Whether what follows `head` in its raw row can start at column 0 of a pane
    `width` columns wide: a whole number of panes fits what `head` takes."""
    fewest, most = columns(head)
    return most // width * width >= fewest


def pane_rule_starts(text, width):
    """The indexes in `text` of a rule sign from which the rest can take exactly
    `width` columns, as the upper rule does, with its title or without (I-1208)."""
    for start in range(len(text) - 1, -1, -1):
        if text[start] == "─":
            fewest, most = columns(text[start:])
            if fewest > width:
                return
            if most >= width:
                yield start


def may_start_row(head, width):
    """Whether what follows `head` in its raw row may start at column 0, where
    at_column_0 is too narrow. Only signs of one column each give a sure width: at a
    wide one a terminal can leave the last column of a row empty, and the read does
    not show it (I-1208)."""
    return columns(head) != (len(head), len(head)) or len(head) % width == 0


def upper_edge(head, row, width):
    """Whether `row`, a TITLED_RULE that follows `head` in its raw row, is or ends in
    a rule at column 0. It is not where the upper rule can end at a RULE_DRAFT: a
    draft's row is glued on there. In a title that sign stands before the pane's edge,
    and the whole rule takes one pane. Else a rule that starts the raw row is an edge,
    whatever its width. Any other is glued to the text
    before it, so it needs proof: no row of a draft is a pane wide, for the harness
    wraps it 4 columns before the pane's edge. The rule must be able to be one pane,
    and with the text since the last rule sign before it, it must take a pane at the
    fewest. The width of the text before it is not needed (I-1208)."""
    text = head + row
    for m in RULE_DRAFT.finditer(text, len(head)):
        starts = pane_rule_starts(text[:m.start() + 1], width)
        if any(may_start_row(text[:start], width) for start in starts):
            return False
    if not head and row[0] == "─":
        return not RULE_DRAFT.search(row) or 0 in pane_rule_starts(row, width)
    if next(pane_rule_starts(row, width), None) is None:
        return False
    for m in RULE_RUN.finditer(row):
        before, rule = head + row[:m.start()], row[m.start():]
        # Only an indent before it: the run then holds a full row and the edge.
        glued = before.strip() or columns(before + rule)[1] >= 2 * width
        if glued and columns(before[before.rfind("─") + 1:] + rule)[0] >= width:
            return True
    return False


def segments(text):
    """(piece, the text before it in its raw row) for every row split into the
    screen's rows, raw: trailing whitespace is kept (each glue run stays on the row
    before it) and blank rows are kept too."""
    out = []
    for raw in text.splitlines():
        body = raw.rstrip()
        pieces = GLUE_SPACES.split(body)
        seps = pieces[1::2] + [raw[len(body):]]
        head = ""
        for i, part in enumerate(p + s for p, s in zip(pieces[0::2], seps)):
            m = LEAD_RULE.match(part)
            if not m and i == 0:
                m = TITLE_PROMPT.match(part) or INDENT_RULE.match(part)
            if m:
                cut = m.end()
            else:
                m = TAIL_RULE.search(part)
                cut = m.start() if m else 0
            if cut:
                out.append((part[:cut], head))
            out.append((part[cut:], head + part[:cut]))
            head += part
    return out


def raw_rows(text):
    """(rows, their heads (segments), raw segments, index of each row in the segments).
    The rows are the segments that are not blank, without trailing whitespace."""
    segs = segments(text)
    idx = [i for i, (r, _) in enumerate(segs) if r.strip()]
    return ([segs[i][0].rstrip() for i in idx], [segs[i][1] for i in idx],
            [r for r, _ in segs], idx)


def box_space_draft(raw, expect, exact):
    """The raw row inside Claude's composer box that holds a draft made of
    whitespace alone (I-1023 r5), else None: a blank row (a typed newline), a
    tab or U+3000, and, for an empty composer, anything but the one prompt row
    "❯" with at most the one separator the harness draws after it when `exact`
    (herdr trims the row's padding, so any further space was typed). Without
    `exact` (tmux, whose read may keep padding) trailing plain spaces cannot be
    judged. The separator may be U+00A0 (PROMPT_SEP)."""
    if not raw:
        return ""
    seen = [PROMPT_SEP.sub(r"\1 ", raw[0], count=1)] + raw[1:]
    for r, shown in zip(raw, seen):
        if not shown.strip() or ODD_SPACE.search(shown):
            return r
    if expect is None:
        empty = re.fullmatch(r" *❯ ?" if exact else r" *❯ *", seen[0])
        return None if len(seen) == 1 and empty else raw[0]
    return raw[-1] if exact and seen[-1].endswith("  ") else None


def typed_length(rows_, glyph):
    """Length of the text on composer rows `rows_` after the prompt glyph: the
    size of what a refusal read as text, logged in place of the text."""
    text = "\n".join(rows_).strip()
    return len(text[len(glyph):].strip() if text.startswith(glyph) else text)


def composer_box(lines, heads, under=MAX_STATUS):
    """(upper rule, lower rule) indexes of the live composer box, or None. `heads`
    holds the text before each row in its raw row (raw_rows). At most `under` rows
    stand under the box.

    An edge is a rule at column 0 of the pane. The harness indents every row of a
    draft, so an indented rule is a draft's or the conversation's, never an edge
    (I-1208). The lower rule is one pane wide, which tells where a row glued to
    the one before it starts (at_column_0, upper_edge).

    Should a draft hold a rule at column 0 with a prompt row under it, that pair
    reads as an empty box inside the real one. So of the edges in range with a
    prompt row under them the farthest wins, and the draft refuses. The search ends
    at the conversation: a bullet, or an older box, whose lower rule has a status row
    under it. An earlier command with its result is not the end, for a draft can hold
    a copy of one: its rule is passed over, and from there the search has no range,
    so that it meets the real upper rule of a long draft."""
    n = len(lines)
    for lo in range(n - 1, max(-1, n - 2 - under), -1):
        width = len(lines[lo])
        if lines[lo][0] != "─" or not RULE.match(lines[lo]) or not at_column_0(heads[lo], width):
            continue
        hi, below, passed = None, lo, False   # `below`: the edge met last
        for k in range(lo - 1, -1, -1):
            if k < lo - 1 - MAX_COMPOSER and not passed:
                break
            if hi is not None and TALK.match(lines[k]) and at_column_0(heads[k], width):
                break
            if not TITLED_RULE.match(lines[k]) or not upper_edge(heads[k], lines[k], width):
                continue
            first = lines[k + 1]
            if PROMPT.match(first) and not OPTION.match(first):
                if (hi is not None and COMMAND.match(first)
                        and any(map(RESULT.match, lines[k + 2:below]))):
                    passed = True
                else:
                    hi = k
            elif hi is None:
                return None
            elif claude_status_row(first):
                break
            elif passed:
                return None   # a draft in shell mode, or one scrolled in its box
            below = k
        return None if hi is None else (hi, lo)
    return None


def codex_footer_rank(row):
    """The highest CODEX_FOOTER role `row` matches, or -1."""
    return max((k for k, r in enumerate(CODEX_FOOTER) if r.search(row)), default=-1)


def codex_composer(lines):
    """(prompt row index, first status row index) of Codex's live composer, or None."""
    # The lowest chrome row may have notices under it (a right-aligned
    # "⚠ 1 warning · f2 to view" splits off as its own row); the status block
    # is the footer read upward from there, bounded by CODEX_FOOTER's shape.
    n = len(lines)
    low = next((i for i in range(n - 1, max(-1, n - 1 - MAX_STATUS), -1)
                if CODEX_STATUS.search(lines[i])), None)
    if low is None:
        return None
    status, rank = low, codex_footer_rank(lines[low])
    while status > 0 and codex_footer_rank(lines[status - 1]) > rank:
        status -= 1
        rank = codex_footer_rank(lines[status])
    for p in range(status - 1, max(-1, status - 1 - MAX_COMPOSER), -1):
        if CODEX_PROMPT.match(lines[p]):
            return p, status
    return None


def claude_status_row(row):
    """True when `row`, a row under Claude's composer box, is one of its status rows,
    or one of them glued to the mode row after it: a status or notice row, the
    mode row's indent (two plain spaces or more), then the mode row, each whole
    (I-1208)."""
    s = row.strip()
    if PROMPT.match(s):
        return False
    if any(r.fullmatch(s) for r in CLAUDE_STATUS):
        return True
    return any(MODE_ROW.fullmatch(s, m.end()) and not MODE_ROW.fullmatch(s, 0, m.start())
               and any(r.fullmatch(s, 0, m.start()) for r in CLAUDE_STATUS)
               for m in re.finditer(r" {2,}", s))


# An unknown row under the box that can belong to another composer, to an open
# dialog, to another agent's view, or to a person at work while the box is empty
# (I-1485):
#   a rule, at any column;
#   a prompt glyph anywhere in it. The harness also draws "❯" at column 0 of the
#   row a person selected in the agent list (2.1.332, `em`), where a key goes to
#   the list and not to the composer;
#   a numbered option (OPTION_ROW), or a dialog's own words: mux-lib.sh's
#   MUX_AWAIT_*_RE, which mux_awaiting_human reads at the bottom of the pane only
#   (test-composer-guard.sh holds the two copies together);
#   "◯ main" (AWAY): the hollow circle on the main row says that the person looks at
#   another agent, and the composer writes to that agent (2.1.332, `ICe`);
#   the states of the footer in which a key does not go to the empty box, or a
#   draft is on its way to it (2.1.332, `mte`, `Mpt`, `zpt`, `OK`): the history
#   search, whose query stands in the footer; a paste that is not in yet; a key that
#   asks to be pressed again; speech; vim's visual mode; a selected footer item
#   ("enter to view tasks"); a stashed draft, which the next submit puts back.
# The words are looked for over the ends of the rows too: a narrow pane wraps them.
FOREIGN_WORDS = re.compile(
    r"(?i:esc to cancel|enter to select|enter to confirm|tab to amend"
    r"|press enter to continue|\(y/n\)|\[y/n\]"
    r"|search prompts:|no matching prompt:|pasting…|again to exit|again to detach"
    r"|listening…|keep holding…|processing…|-- visual|\benter to |draft stashed)")
FOREIGN = re.compile(r"─{3,}|[❯›]|" + FOREIGN_WORDS.pattern)
# The unwrapped read glues a row to the end of a row that fills the pane, so neither of
# these two may be looked for at the start of a raw row only. "◯ main" counts after any
# blank, in a known row too; an option at each place where a row can start (row_starts).
AWAY = re.compile(r"(?:^|\s)◯ main(?:\s|$)")
OPTION_ROW = re.compile(r"\s*\d+\.\s")
# How the harness starts a row under the box: two blanks, or one before the agent
# list's "↓ 3 more".
HARNESS_START = re.compile(r"  | [↑↓] \d+ more")
# Text behind two blanks that does not start with a sign of the harness's own rows (an
# agent, the main row, "↓ 3 more", the mode): the blanks can be the padding of a full
# row.
PADDED_TEXT = re.compile(r"(?<=\s\s)(?!◯ |● main(?:\s|$)|[↑↓] \d+ more|[⏵⏸])\S")
# How the mode row starts when it draws a mode: the vim mark, or the mode's sign.
MODE_START = re.compile(r"-- [A-Z]|[⏵⏸]")
# A row of the agent list: its main row, or an agent's.
AGENT_ROW = re.compile(r"● main(?:\s|$)|◯ ")
BLANKS = re.compile(r"\s*")


def foreign_start(row, head, width):
    """Whether, at a place where a row of the screen can start in `row`, an unknown row
    under the box that follows `head` in its raw row, a numbered option stands or a
    row at column 0. In a doubt about the place an option at any of them counts, and so
    does PADDED_TEXT. Other text at one of them is no sign alone: it can be the end of
    the row before. There the row must start as the harness starts one, at one of the
    places at least.

    Known cost: the doubt grows with each glued row that holds signs of a doubtful
    width. With several such signs in each agent's description, the screen is refused
    from the fifth glued row on, as it was before I-1485; the bound of 15 minutes
    (cc-handoff-gate.sh) then frees the seat."""
    text, begin = head + row, len(head)
    if OPTION_ROW.match(row) or row[0] != " " and at_column_0(head, width):
        return True
    for places in row_starts(text, width):
        if places[-1] < begin:
            continue
        if any(m.end() > begin for m in (OPTION_ROW.match(text, p) for p in places) if m):
            return True
        if len(places) == 1:
            if text[places[0]:places[0] + 1] not in ("", " "):
                return True
        elif (any(p >= begin and PADDED_TEXT.match(text, p) for p in places)
              or not any(p == len(text) or HARNESS_START.match(text, p) for p in places)):
            return True
    return False


def under_refusal(rows, heads, width):
    """None when `rows`, all the rows under an empty box of a pane `width` columns
    wide, let the box be the live composer; else the length of the row that does not
    (0 when there is no row at all). `heads` as in raw_rows.

    The box decides, not the rows under it (I-1485): the harness draws new rows there
    with each version, and a list of their forms was behind five times in one month.
    So an unknown row is no draft, and no proof either. The proof is a known status or
    mode row, first or second under the box; no row may hold AWAY; and no unknown row
    may be FOREIGN, a numbered option, or start at column 0 (foreign_start, which also
    finds a row glued to the end of another one). The harness draws the list's rows at
    column 2 and its "N more" row at column 1; at column 0 stand the conversation, the
    edges of a dialog and the cursor of a list.

    Why a copy of such a screen does not pass:
      in a draft       the harness indents each row of a draft, so the copy's rules are
                       no edges (composer_box); the real box is found, with text in it;
      in a tool's output, or in a reply
                       these are indented too, and the real box is lower;
      an older box in the conversation
                       the real box is lower. When a dialog hides the real one, the
                       older box is met, and a row under it refuses: a bullet or the
                       dialog's rule at column 0, its cursor, its options, its words.
    One case can pass: an older box with its status row, and under it, in place of
    the composer, a screen with no rule, no glyph, no option, none of the words, and
    no row at column 0. No such screen is known in 2.1.332; the send guard's other
    checks (herdr's `blocked`, the session's tag in the last 12 rows, two equal
    reads) are all that would hold it."""
    known = [claude_status_row(r) for r in rows]
    for row, head, k in zip(rows, heads, known):
        if AWAY.search(row) or \
                not k and (FOREIGN.search(row) or foreign_start(row, head, width)):
            return len(row.strip())
    # The unknown rows joined with one blank, from the last one up: the first hit is
    # the row in which a wrapped phrase starts. Each run of blanks counts as one, for
    # the two rows of a phrase can be glued with their padding between.
    unknown = [r.strip() for r, k in zip(rows, known) if not k]
    for i in reversed(range(len(unknown))):
        if FOREIGN_WORDS.search(re.sub(r"\s+", " ", " ".join(unknown[i:]))):
            return len(unknown[i])
    if any(known[:2]):
        return None
    return len(rows[0].strip()) if rows else 0


def first_parts(rows, heads, width):
    """[(index in `rows`, first part)] of the first two unknown rows under the box that
    start a row of the screen, and of each unknown mode row (MODE_START) after them, up
    to the list of agents. `rows` and `heads` as in under_refusal: a row there can be
    the right end of a screen row, which starts none, or hold the end of one and the
    start of the next, glued (row_starts).

    Known rows are not counted, for the region has them whole: with a status line of two
    rows the mode row is the third. Two notices can stand over it too, so the mode row
    does not depend on the count. The list ends the search: its rows go when the agents
    end, and that is no person's key. Who is looked at in the list needs no compare:
    AWAY refuses in each read.

    The first part ends at the first " · " or run of two blanks. In the mode row
    (2.1.332, `zpt`) it is the vim mark, if any, the mode's sign and the mode's name
    with " on"; with no mode drawn it is a fixed label or a count of tasks, agents or
    drafts. No clock and no token count stands in it."""
    found, unknown = [], 0
    for k, (row, head) in enumerate(zip(rows, heads)):
        if claude_status_row(row):
            continue
        text, seen = head + row, set()
        for place in (p for places in row_starts(text, width) for p in places):
            at = BLANKS.match(text, place).end()
            # What starts a raw row starts a screen row, whatever its indent. Else the
            # indent tells: the harness indents a row under the box by 2 at the most,
            # and the status line's own text begins with one blank more.
            if at in seen or not len(head) <= at < len(text) or not (
                    BLANKS.fullmatch(text, 0, at)
                    or at - place <= 3 and text[at - 2:at] == "  "):
                continue
            seen.add(at)
            if AGENT_ROW.match(text, at):
                return found
            if unknown < 2 or MODE_START.match(text, at):
                found.append((k, re.split(r" · | {2,}", text[at:], maxsplit=1)[0]))
        unknown += bool(seen)
    return found


# What each refusal class saw, in words, for every line that reports one (the
# send guard's log and stderr, the lane notices). Never the text itself: it may
# be a person's draft. Lower-case ASCII words and ",:;()" only, so a reader can
# take the words by their shape (mux-lib.sh's _mux_composer_read).
CLASS_WORDS = {
    "no-box": "no composer found (length %d)",
    "status-row": "a row under the composer that is not a known status row (length %d);"
                  " the composer itself may be empty: an unknown status row is the likely cause",
    "box-text": "text in the composer (length %d)",
    "box-space": "blank text in the composer (length %d)",
}


def squeeze(text):
    return re.sub(r"\s+", "", text)


def claude_region(lines, heads, segs, idx, box):
    """The rows of Claude's composer region that two reads compare (composer() says
    which and why). `box` is composer_box's, and under_refusal let the rows under it
    pass, so one of them is known."""
    low = box[1] + 1
    region = segs[idx[box[0]]:idx[box[1]] + 1]
    parts = [(low + k, part) for k, part in
             first_parts(lines[low:], heads[low:], len(lines[box[1]]))]
    known = [k for k in range(low, len(lines)) if claude_status_row(lines[k])]
    last = max([k for k, _ in parts] + known)
    for i in range(idx[box[1]] + 1, idx[last] + 1):
        if not segs[i].strip() or claude_status_row(segs[i]):
            region.append(segs[i])
        else:
            region += [part for k, part in parts if idx[k] == i]
    return region


def composer(lines, heads, harness, expect, segs, idx, exact):
    """(region, None): the rows of the composer region when the composer is empty (or
    holds exactly `expect`). Else (None, (class, length)), naming what was read
    as text, for the log, which never gets the text itself:
      no-box      no composer of the harness found (an unknown layout, a dialog)
      status-row  a row under Claude's box that keeps it from being the live
                  composer, or no known status row there (under_refusal)
      box-text    text in the composer (not `expect`)
      box-space   a draft of whitespace alone (box_space_draft; Codex's rows)
    with the length of that row, or of the text (0 for no-box). `segs` and
    `idx` (raw_rows) are for the whitespace-only draft checks and for the region.

    The send guard compares the region of two reads. Claude's holds the whole box,
    blank rows too (a blank line typed between the reads is a change, I-1023 r5), and
    the known rows under it with the blank rows between them. Of the first two unknown
    rows over the agent list, and of the mode row wherever it stands over that list, it
    holds the first part (first_parts). Of any other unknown row it holds nothing, nor
    their count: the agent
    list holds a clock and a token count that change each second, and an agent that
    ends takes its row away (I-1485). A person's key still shows: a typed key lands in
    the box, "?" takes the known rows away, the arrow into the list draws the cursor,
    which refuses, and a mode key changes the first part of the mode row."""
    if harness in ("claude", "any"):
        box = composer_box(lines, heads, MAX_UNDER)
        if box:
            low = box[1] + 1
            bad = under_refusal(lines[low:], heads[low:], len(lines[box[1]]))
            if bad is not None:
                return None, ("status-row", bad)
            inside = lines[box[0] + 1:box[1]]
            body = squeeze("".join(inside))
            if not (body.startswith("❯") and body[1:] == squeeze(expect or "")):
                return None, ("box-text", typed_length(inside, "❯"))
            r = box_space_draft(segs[idx[box[0]] + 1:idx[box[1]]], expect, exact)
            if r is not None:
                return None, ("box-space", len(r))
            return claude_region(lines, heads, segs, idx, box), None
        if harness == "claude":
            return None, ("no-box", 0)
    found = codex_composer(lines)
    if not found:
        return None, ("no-box", 0)
    inside = lines[found[0]:found[1]]
    body = squeeze("".join(inside))[1:]
    if expect is None:
        empty = body == "" or body in (squeeze(p) for p in CODEX_PLACEHOLDERS)
    else:
        empty = body == squeeze(expect)
    if not empty:
        return None, ("box-text", typed_length(inside, "›"))
    raw = [segs[i] for i in idx[found[0]:found[1]]]
    # Every raw row from the prompt row down to the footer, blank ones too:
    # Codex draws ONE blank gap row above its footer, so a second blank
    # row is a newline typed into the composer (I-1023 r6).
    span = segs[idx[found[0]]:idx[found[1]]]
    odd = next((r for r in span if ODD_SPACE.search(r)), None)
    if odd is not None:
        return None, ("box-space", len(odd))
    if sum(1 for r in span if not r.strip()) > 1:
        return None, ("box-space", 0)
    if exact and expect is None and body == "" and not re.fullmatch(r" *› ?", raw[0]):
        return None, ("box-space", len(raw[0]))
    return segs[idx[found[0]]:], None


# The codes of a read with `--format ansi`: SGR (its parameters captured), then,
# all unknown here, OSC, any other CSI, and an escape sign alone.
CODE = re.compile(r"\x1b(?:\[([0-9;:]*)m|\][^\x07\x1b\n]*(?:\x07|\x1b\\)|\[[0-?]*[ -/]*[@-~]|)")
# The SGR parameters that leave the attribute faint as it is. 38, 48 and 58 are
# here with ":" only: with ";" they take the parameters after them (sgr_faint).
SGR_OTHER = re.compile(
    r"[13-9]|21|2[3-57-9]|[34][0-79]|5[359]|(?:9|10)[0-7]|4:[0-5]"
    r"|[345]8:(?:5:\d+|2:(?:\d*:)?\d+:\d+:\d+)")


def sgr_faint(params, faint):
    """The attribute faint after one SGR code, or None for a code not known here.
    Only 2 sets it; 0 (or no number) and 22 end it. The numbers of a colour are
    no attributes: the 2 in "38;5;2" and in "38;2;8;8;8" is not faint."""
    todo = params.split(";")
    while todo:
        p = todo.pop(0)
        if p in ("38", "48", "58"):
            size = {"5": 1, "2": 3}.get(todo.pop(0) if todo else "")
            if size is None or len(todo) < size or not all(map(str.isdigit, todo[:size])):
                return None
            del todo[:size]
        elif p in ("", "0", "22"):
            faint = False
        elif p == "2":
            faint = True
        elif not SGR_OTHER.fullmatch(p):
            return None
    return faint


def read_codes(coded):
    """(text without its codes, whether each character is faint, the indexes in
    the text where a code stands that is not known here). Each row starts not
    faint: whether a row takes over the attribute of the row above is not known,
    so a row must carry its own code."""
    text, faint, unknown = [], [], []
    now, at = False, 0
    for m in list(CODE.finditer(coded)) + [None]:
        for c in coded[at:m.start() if m else len(coded)]:
            now = now and c != "\n"
            text.append(c)
            faint.append(now)
        if m:
            at = m.end()
            after = None if m[1] is None else sgr_faint(m[1], now)
            if after is None:
                unknown.append(len(text))
            else:
                now = after
    return "".join(text), faint, unknown


def segment_starts(text):
    """The index in `text` of each raw segment that raw_rows gives for it."""
    starts, at = [], 0
    for line in text.splitlines(keepends=True):
        inside = at
        for piece, _ in segments(line):
            starts.append(inside)
            inside += len(piece)
        at += len(line)
    return starts


def only_suggestion(plain, coded):
    """Whether Claude's composer holds nothing but a suggested prompt: every
    character after the prompt glyph and its one separator is faint, blanks too
    (I-1494). `plain` is the read already judged box-text, `coded` the same pane
    read with its codes just after it. Any doubt is a no: no box in either, a box
    that is not the same (a key came between the two), a code not known here or a CR
    in it or after it (a cursor move there can draw into the box), a blank row or an
    odd space. main() has already made the CR LF at the end of each coded row an LF.
    herdr trims the padding of a plain row, so a row of `coded` may have more blanks at
    its end; they must be faint too.

    Limits. A suggestion on two rows whose second row carries no code of its own
    refuses (read_codes). A caller that names no session (MUX_SESSION empty, as in
    pm-nudge-sweep.sh) has no known harness, so the guard never asks here and a
    suggestion refuses. A key pressed after the guard's last read is not seen, as
    before."""
    text, faint, unknown = read_codes(coded)
    boxes = []
    for screen in (plain, text):
        lines, heads, segs, idx = raw_rows(screen)
        box = composer_box(lines, heads, MAX_UNDER)
        if box is None:
            return False
        upper, lower = idx[box[0]], idx[box[1]]
        boxes.append(segs[upper:lower + 1])
    seen, shown = boxes
    if len(seen) != len(shown) or not all(s in (c, c.rstrip(" ")) for s, c in zip(seen, shown)):
        return False
    inside = shown[1:-1]
    prompt = PROMPT_SEP.sub(r"\1 ", inside[0], count=1)
    if not prompt.startswith("❯ ") or len(prompt) < 3 or box_space_draft(inside, "", False) is not None:
        return False
    starts = segment_starts(text)
    # From the start of the raw row that holds the upper rule: what stands before
    # a glued rule on that row can still act in the box.
    first = text.rfind("\n", 0, starts[upper]) + 1
    # A CR that ends no row moves the cursor to the start of its row, so what follows can
    # draw over typed text; it counts as an unknown code does.
    if any(i >= first for i in unknown) or "\r" in text[first:]:
        return False
    return all(faint[i] or text[i] == "\n" for i in range(starts[upper + 1] + 2, starts[lower]))


def live_banner(lines, heads, extra=()):
    """(banner match, trailer rows) when the newest content is a banner, else (None, reason)."""
    box = composer_box(lines, heads)
    if box is None:
        return None, "no-composer"
    trailer = []
    for i in range(box[0] - 1, -1, -1):
        row = lines[i]
        m = BANNER.search(row)
        if m:
            return m, trailer
        s = row.strip()
        if any(t.match(s) for t in TRAILERS) or any(t.match(s) for t in extra):
            trailer.append(s)
            continue
        return None, "not-newest"
    return None, "not-newest"


def local_zone():
    return dt.datetime.now().astimezone().tzinfo


def zone(name):
    if not name:
        return local_zone()
    try:
        from zoneinfo import ZoneInfo
        return ZoneInfo(name)
    except Exception:
        return None


def hour24(h, ap):
    h = int(h) % 12
    return h + 12 if ap.lower() == "p" else h


def banner_time(trailer, now):
    """Epoch of the turn summary under the banner (local zone), or None."""
    for s in trailer:
        m = DONE.match(s)
        if not m:
            continue
        n = dt.datetime.fromtimestamp(now).astimezone()
        t = n.replace(hour=hour24(m["h"], m["ap"]), minute=int(m["m"]), second=0, microsecond=0)
        if m["wd"]:
            t -= dt.timedelta(days=(n.weekday() - WEEKDAYS[m["wd"].lower()]) % 7)
        if t.timestamp() > now:
            t -= dt.timedelta(days=7 if m["wd"] else 1)
        return t.timestamp()
    return None


def reset_epoch(when, trailer, now):
    """(epoch, human) of the reset, or (None, reason)."""
    m = WHEN.match(when or "")
    if not m:
        return None, "no-reset"
    tz = zone(m["tz"])
    if tz is None:
        return None, "no-reset"
    h, mi = hour24(m["h"], m["ap"]), int(m["m"] or 0)
    human = "%s:%02d%sm" % (m["h"], mi, m["ap"].lower())
    n = dt.datetime.fromtimestamp(now, tz)
    if m["mon"]:
        try:
            r = dt.datetime(n.year, MONTHS[m["mon"][:3].lower()], int(m["day"]), h, mi, tzinfo=tz)
            if r.timestamp() < now - 183 * 86400:
                r = r.replace(year=n.year + 1)
        except ValueError:
            return None, "no-reset"
        human = "%s%s_%s" % (m["mon"][:3].title(), int(m["day"]), human)
    else:
        b = banner_time(trailer, now)
        if b is None:
            r = n.replace(hour=h, minute=mi, second=0, microsecond=0)
            if r.timestamp() <= now:
                return None, "banner-time-unknown"
        else:
            bd = dt.datetime.fromtimestamp(b, tz)
            r = bd.replace(hour=h, minute=mi, second=0, microsecond=0)
            if r < bd.replace(second=0, microsecond=0):
                r = (bd + dt.timedelta(days=1)).replace(hour=h, minute=mi, second=0, microsecond=0)
    if m["tz"]:
        human += "_" + m["tz"]
    r = r.timestamp()
    if r <= now:
        return None, "reset-passed"
    return int(r), human


def describe(lines):
    tail = [s.strip() for s in lines[-12:] if not RULE.match(s)]
    text = " ".join(tail)
    key = "Ctrl-C" if re.search(r"ctrl[- +]c", text, re.IGNORECASE) else "Escape"
    shown = " / ".join(tail[-4:]) if tail else "(blank screen)"
    shown = re.sub(r"[\x00-\x1f\x7f]", " ", shown)
    if len(shown) > 160:
        shown = shown[:157] + "..."
    return "key=%s screen=%s" % (key, shown)


def evidence(lines, m, result):
    """The --evidence line: this run's result, and the banner row it judged."""
    if m is not None:
        row = m.string
    else:
        row = next((s for s in reversed(lines) if ANY_BANNER.search(s)), "")
    row = re.sub(r"[\x00-\x1f\x7f]", " ", row.strip())[:BANNER_MAX]
    verdict = "live" if result is None else "history:%s" % result
    return "verdict=%s banner=%s" % (verdict, shlex.quote(row))


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--now", type=float)
    ap.add_argument("--live-only", action="store_true")
    ap.add_argument("--composer-clear", action="store_true")
    ap.add_argument("--harness", choices=("claude", "codex", "any"), default="claude")
    ap.add_argument("--expect")
    ap.add_argument("--region", action="store_true")
    ap.add_argument("--exact-spaces", action="store_true")
    ap.add_argument("--suggestion", action="store_true")
    ap.add_argument("--describe", action="store_true")
    ap.add_argument("--evidence", action="store_true")
    a = ap.parse_args(argv)
    now = a.now if a.now is not None else time.time()
    text = sys.stdin.read()
    if a.suggestion:
        text, _, coded = text.partition("\0")
        # herdr ends each row of the read with codes by CR LF, and of the plain read by LF.
        coded = coded.replace("\r\n", "\n")
    lines, heads, segs, idx = raw_rows(text)

    if a.describe:
        print(describe(lines))
        return 0
    if a.composer_clear:
        region, why = composer(lines, heads, a.harness, a.expect, segs, idx, a.exact_spaces)
        if (a.suggestion and a.harness == "claude" and a.expect is None
                and region is None and why[0] == "box-text" and only_suggestion(text, coded)):
            region = claude_region(lines, heads, segs, idx, composer_box(lines, heads, MAX_UNDER))
        if region is None:
            print("composer-clear: refused class=%s len=%d: %s"
                  % (why + (CLASS_WORDS[why[0]] % why[1],)), file=sys.stderr)
            return 1
        if a.region:
            print("\n".join(r.rstrip() for r in region).rstrip("\n"))
        return 0

    m, rest = live_banner(lines, heads)
    if m is None:
        reason = rest if any(ANY_BANNER.search(s) for s in lines) else "no-banner"
        print("none reason=%s" % reason)
        if a.evidence:
            print(evidence(lines, None, reason))
        return 1
    if a.live_only:
        print("live")
        return 0
    r, human = reset_epoch(m["when"], rest, now)
    if r is None:
        print("none reason=%s" % human)
        if a.evidence:
            print(evidence(lines, m, human))
        return 1
    kind = re.sub(r"\s+", "-", m["kind"].strip()) or "usage"
    print("reset=%d human=%s kind=%s" % (r, human, kind))
    if a.evidence:
        print(evidence(lines, m, None))
    return 0


if __name__ == "__main__":
    sys.exit(main())
