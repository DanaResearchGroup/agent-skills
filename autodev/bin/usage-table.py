#!/usr/bin/env python3
"""A table of the Claude weeks: how full, how fast, until when.

  usage-table.py tick          read the readings, add to the history, write the table
  usage-table.py show [--json] print the table

The status line (cc-statusline.sh) leaves the weekly percentage of an account in
$AUTODEV_HOME/state/usage-week.<config folder>.<reset time>. `tick`, for a timer, turns these
files into usage-table.json there: one row for each config folder and open week. An account is
never named: two accounts of one folder have two reset times, so they are two rows.

The signs in the table are words for a reader. Nothing is sent, stopped or started here.

Exit codes: 0 done; 1 a fault, with one line on stderr; 2 wrong use; 75 another tick is running.
AUTODEV_USAGE_NOW (seconds) stands in for the clock in tests.
"""

import argparse
import bisect
import contextlib
import fcntl
import itertools
import json
import os
import re
import stat
import sys
import time

MINUTE, HOUR, DAY = 60, 3600, 86400
WEEK = 7 * DAY

READING_MAX = 200            # bytes; a longer file is none of ours
JOIN = HOUR                  # reset times less than this apart are one week
IN_USE = 2 * HOUR            # the newest reading of a folder in use is at most this old
HISTORY_KEEP = 15 * DAY
REMOVE_AFTER = DAY           # a reading file goes when its reset time is longer ago
RATE_MIN_HOURS = 3
PACE_MIN_PASSED = 10         # percent of the week
FULL = 85
STOP, HIGH = 95, 85
FAST_ON, FAST_OFF = 0.85, 0.80
OLD = 2 * HOUR               # `show` calls an older table OLD
LOCKED = 75

HISTORY, TABLE, LOCK = "usage-history.tsv", "usage-table.json", "usage-table.lock"

FOLDER = r"[A-Za-z0-9_-]{1,40}"
FIGURE = r"[0-9]{1,3}(?:\.[0-9]{1,30})?"
TIME = r"[0-9]{1,12}"
NAME_RE = re.compile(rf"usage-week\.({FOLDER})\.([1-9][0-9]{{0,11}})")
READING_RE = re.compile(rf"pct=({FIGURE}) ts=({TIME})\n?".encode())
LINE_RE = re.compile(rf"({TIME})\t({FOLDER})\t({TIME})\t({FIGURE})\t({TIME})".encode())


class Fault(Exception):
    """One line for stderr."""


def clock():
    text = os.environ.get("AUTODEV_USAGE_NOW")
    if text is None:
        return int(time.time())
    if not re.fullmatch(r"[1-9][0-9]{0,11}", text):
        raise Fault("AUTODEV_USAGE_NOW is no time in seconds")
    return int(text)


def state_folder():
    home = os.environ.get("AUTODEV_HOME") or os.path.join(os.path.expanduser("~"), "agents")
    return os.path.join(home, "state")


def plain(value, digits=None):
    """A number as an int when it is whole, so that it is printed without .0."""
    if digits is not None:
        value = round(value, digits)
    return int(value) if value == int(value) else value


def figure(text):
    """A percentage from a file; None when it is over 100. A tiny one is 0, as in the status
    line: Python would print it as 5e-05, which the history's reader refuses."""
    value = float(text)
    if value > 100:
        return None
    return plain(value) if value >= 0.001 else 0


# ---- files: every name is opened inside the state folder, and never through a link ----

def read_regular(folder, name, limit=None):
    """The bytes of a regular file; None when it is none, or longer than the limit."""
    if not stat.S_ISREG(os.stat(name, dir_fd=folder, follow_symlinks=False).st_mode):
        return None          # a pipe or a device is not even opened
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    with open(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None
        data = f.read() if limit is None else f.read(limit + 1)
    return None if limit is not None and len(data) > limit else data


def replace(folder, name, data):
    """Put data in the file's place in one step. The temporary name is fixed, so that what a
    killed tick left is used again; only the holder of the lock comes here."""
    tmp = name + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW | os.O_NONBLOCK,
                 0o600, dir_fd=folder)
    try:
        with open(fd, "wb") as f:
            os.fchmod(fd, 0o600)
            f.write(data)
            f.flush()
            os.fsync(fd)
        os.replace(tmp, name, src_dir_fd=folder, dst_dir_fd=folder)
    except OSError:
        with contextlib.suppress(OSError):
            os.unlink(tmp, dir_fd=folder)
        raise


# ---- what the files say ----

def read_readings(folder, now):
    """(readings, count passed over, names to remove). A reading is (folder, reset, used, read_at)."""
    readings, passed_over, old = [], 0, []
    for name in sorted(os.listdir(folder)):
        match = NAME_RE.fullmatch(name)
        if not match:
            continue
        who, reset = match[1], int(match[2])
        try:
            data = read_regular(folder, name, READING_MAX)
        except FileNotFoundError:
            continue
        except OSError:
            data = None
        if now - reset > REMOVE_AFTER:
            if data is not None:
                old.append(name)
            continue         # what is none of ours stays, and is no news for ever
        if data is None:
            passed_over += 1
            continue
        found = READING_RE.fullmatch(data)
        used = figure(found[1]) if found else None
        if used is None:
            passed_over += 1
            continue
        readings.append((who, reset, used, int(found[2])))
    return readings, passed_over, old


def join_weeks(readings):
    """One week for the reset times of a folder that lie less than an hour apart, as the
    server's time can move by seconds: the highest figure, the newest time at which that
    figure was read, and the latest reset time."""
    weeks = []
    for who, reset, used, read_at in sorted(readings):
        week = weeks[-1] if weeks else None
        if week and week["folder"] == who and reset - week["reset"] < JOIN:
            week["resets"].append(reset)
            week["reset"] = reset
            week["used"], week["read_at"] = max((week["used"], week["read_at"]), (used, read_at))
        else:
            weeks.append({"folder": who, "reset": reset, "resets": [reset],
                          "used": used, "read_at": read_at})
    return weeks


def same_week(week, who, reset):
    """Does a line or row of an earlier tick belong to this week?"""
    return week["folder"] == who and any(abs(reset - r) < JOIN for r in week["resets"])


def parse_history(data):
    """(lines, count passed over). A line is (tick, folder, reset, used, read_at)."""
    lines, passed_over = [], 0
    parts = data.split(b"\n")
    if parts.pop():          # no line end: cut, even when it still looks whole
        passed_over += 1
    for part in parts:
        match = LINE_RE.fullmatch(part)
        used = figure(match[4]) if match else None
        if used is None:
            passed_over += 1
            continue
        lines.append((int(match[1]), match[2].decode(), int(match[3]), used, int(match[5])))
    return lines, passed_over


def read_history(folder):
    try:
        data = read_regular(folder, HISTORY)
    except FileNotFoundError:
        return b"", [], 0
    if data is None:
        raise Fault(f"{HISTORY} is no regular file")
    return (data, *parse_history(data))


def read_fast(folder):
    """(folder, reset) of each row that the old table calls fast. A table that cannot be read
    has none: it is about to be replaced."""
    try:
        rows = json.loads(read_regular(folder, TABLE) or b"{}")["rows"]
        return [(row["folder"], row["reset"]) for row in rows
                if row.get("sign") == "fast" and type(row["reset"]) is int]
    except (OSError, ValueError, LookupError, TypeError, AttributeError, RecursionError):
        return []


# ---- what the table says ----

def last_day(week, lines, now):
    """(points, hours) of the last 24 hours, (None, None) under 3 hours of history.

    The times are those of the readings, not of the ticks. Between two readings nobody knows
    when the points came (the account may have been used from another folder or machine), so
    they are spread evenly over that time, and not all put into the last 24 hours."""
    known = sorted((line[4], line[3]) for line in lines
                   if line[4] <= now and same_week(week, line[1], line[2]))
    if not known:
        return None, None
    times = [read_at for read_at, _ in known]
    # A figure never falls within a week; a clock that went back can sort them so.
    figures = list(itertools.accumulate((used for _, used in known), max))
    start = now - DAY
    after = bisect.bisect_right(times, start)
    if after == 0:
        since, hours = figures[0], (now - times[0]) / HOUR
    else:
        since, hours = figures[after - 1], 24
        if after < len(times):
            part = (start - times[after - 1]) / (times[after] - times[after - 1])
            since += (figures[after] - since) * part
    if hours < RATE_MIN_HOURS:
        return None, None
    return max(0, week["used"] - since), hours


def full_at(week, points, hours, now):
    if week["used"] >= FULL:
        return "now"
    if points is None:
        return None
    if points == 0:
        return "not this week"
    at = now + (FULL - week["used"]) / (points / hours) * HOUR
    return "not this week" if at > week["reset"] else round(at)


def sign(used, pace, was_fast):
    if used >= STOP:
        return "stop"
    if used >= HIGH:
        return "high"
    if pace is not None and (pace > FAST_ON or (was_fast and pace >= FAST_OFF)):
        return "fast"
    return "normal"


def make_row(week, lines, fast, in_use, now):
    used = week["used"]
    passed = min(100, max(0, 100 * (now - (week["reset"] - WEEK)) / WEEK))
    # Rounded far below what matters, so that a pace of 0.80 is not 0.7999999999999999.
    pace = round(used / passed, 9) if passed >= PACE_MIN_PASSED else None
    points, hours = last_day(week, lines, now)
    was_fast = any(same_week(week, who, reset) for who, reset in fast)
    return {
        "folder": week["folder"],
        "reset": week["reset"],
        "in_use": in_use,
        "used": used,
        "read_at": week["read_at"],
        "week_passed": plain(passed, 1),
        "pace": None if pace is None else plain(pace, 3),
        "last_day": None if points is None else plain(points, 3),
        "last_day_hours": None if hours is None else plain(hours, 1),
        "full_at_85": full_at(week, points, hours, now) if in_use else None,
        "sign": sign(used, pace, was_fast),
    }


def weeks_in_use(weeks, now):
    """The week with the newest reading of each folder, when that is fresh. Weeks that are over
    count too: when the newest reading is of one, no open week of that folder is in use. A
    reading from ahead came from a clock that was wrong: it gives way to any other, and from
    further ahead than 2 hours it counts for nothing. A minute is left for a reading that was
    written while this tick began."""
    def rank(week):
        return week["read_at"] <= now + MINUTE, week["read_at"]

    newest = {}
    for week in weeks:
        if abs(now - week["read_at"]) <= IN_USE:
            best = newest.get(week["folder"])
            if best is None or rank(week) >= rank(best):
                newest[week["folder"]] = week
    return list(newest.values())


def tick(folder):
    now = clock()
    readings, passed_over, old_names = read_readings(folder, now)
    weeks = join_weeks(readings)
    weeks_open = [week for week in weeks if week["reset"] > now]
    in_use = weeks_in_use(weeks, now)

    old_data, lines, lines_passed_over = read_history(folder)
    lines = [line for line in lines if now - line[0] <= HISTORY_KEEP]
    for week in weeks_open:
        entry = (week["reset"], week["used"], week["read_at"])
        mine = [line for line in lines if same_week(week, line[1], line[2])]
        if not mine or mine[-1][2:] != entry:
            lines.append((now, week["folder"], *entry))
    data = "".join("\t".join(map(str, line)) + "\n" for line in lines).encode()

    fast = read_fast(folder)
    table = {
        "schema": "usage-table/1",
        "made_at": now,
        "rows": [make_row(week, lines, fast, any(week is w for w in in_use), now)
                 for week in weeks_open],
        "readings_passed_over": passed_over,
        "history_lines_passed_over": lines_passed_over,
    }
    # The history first: a tick that ends between the two leaves a table that the next one makes
    # anew, and a history whose line the next one finds and does not write again.
    if data != old_data:
        replace(folder, HISTORY, data)
    replace(folder, TABLE, (json.dumps(table, indent=1) + "\n").encode())
    for name in old_names:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(name, dir_fd=folder)


def tick_locked():
    folder = os.open(state_folder(), os.O_RDONLY | os.O_DIRECTORY)
    # Not the lock on the folder itself: that one is the status line's.
    lock = os.open(LOCK, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600, dir_fd=folder)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("usage-table: another tick is running", file=sys.stderr)
        return LOCKED
    tick(folder)             # reads everything, the clock too, under the lock
    return 0


# ---- show ----

def moment(seconds):
    return time.strftime("%m-%d %H:%M", time.localtime(seconds))


def age_text(age):
    if age < 0:
        return f"{-age // MINUTE} minutes ahead of this clock"
    if age < 2 * HOUR:
        return f"{age // MINUTE} minutes old"
    return f"{age / HOUR:.1f} hours old"


def table_text(table, now):
    made = table["made_at"]
    age = now - made
    head = f"{'OLD ' if age > OLD else ''}usage table of {moment(made)}, {age_text(age)}"
    for key, what in (("readings_passed_over", "reading files"), ("history_lines_passed_over", "history lines")):
        if table[key]:
            head += f"; {table[key]} {what} could not be read"
    if not table["rows"]:
        return f"{head}\nno open week"
    cells = [("folder", "in use", "used", "read at", "reset", "week passed", "pace",
              "last day", "85% at", "sign")]
    for row in table["rows"]:
        full, points = row["full_at_85"], row["last_day"]
        cells.append((
            row["folder"],
            "yes" if row["in_use"] else "no",
            f"{row['used']:g}%",
            moment(row["read_at"]),
            moment(row["reset"]),
            f"{row['week_passed']:g}%",
            "-" if row["pace"] is None else f"{row['pace']:.2f}",
            "-" if points is None else f"+{points:g} in {row['last_day_hours']:g}h",
            "-" if full is None else full if isinstance(full, str) else moment(full),
            row["sign"],
        ))
    widths = [max(map(len, column)) for column in zip(*cells)]
    return "\n".join([head] + ["  ".join(c.ljust(w) for c, w in zip(line, widths)).rstrip() for line in cells])


def show(as_json):
    path = os.path.join(state_folder(), TABLE)
    try:
        data = read_regular(None, path)
    except FileNotFoundError:
        raise Fault("no table yet; `usage-table.py tick` writes it") from None
    if data is None:
        raise Fault(f"{TABLE} is no regular file")
    if as_json:
        sys.stdout.buffer.write(data)
        return 0
    try:
        text = table_text(json.loads(data), clock())
    except (ValueError, LookupError, TypeError, AttributeError, OverflowError, RecursionError):
        raise Fault(f"{TABLE} cannot be read as a table") from None
    print(text)
    return 0


def main():
    parser = argparse.ArgumentParser(description="A table of the Claude weeks: how full, how fast, until when.")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("tick", help="read the readings, add to the history, write the table")
    commands.add_parser("show", help="print the table").add_argument(
        "--json", action="store_true", help="print the table's file as it is")
    args = parser.parse_args()
    try:
        return tick_locked() if args.command == "tick" else show(args.json)
    except (Fault, OSError) as error:
        print("usage-table: " + " ".join(str(error).split()), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
