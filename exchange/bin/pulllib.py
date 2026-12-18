"""Shared parts of exchange-pull and exchange-relay-watch: the settings, read from one env file
(the shared part both check, and the pull-only part only the pull checks); atomic notice and
state writes; a timed command with no shell, and the sweep of what a command left running.
"""

from __future__ import annotations

import contextlib
import ctypes
import errno
import fcntl
import json
import math
import os
import re
import signal
import stat
import subprocess
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

import exchangelib as xl

TREE, CMD, PRE_PUSH = "EXCHANGE_PULL_TREE", "EXCHANGE_PULL_CMD", "EXCHANGE_PULL_PRE_PUSH"
INBOX, STATE, PEER = "EXCHANGE_PULL_INBOX", "EXCHANGE_PULL_STATE", "EXCHANGE_PULL_PEER"
TIMEOUT = "EXCHANGE_PULL_TIMEOUT"
HEARTBEAT, PAGE_CMD = "EXCHANGE_PULL_HEARTBEAT", "EXCHANGE_PULL_PAGE_CMD"
ALERT_GLOB = "EXCHANGE_PULL_ALERT_GLOB"
FOLDERS = (TREE, INBOX, STATE)
PROGRAMS = (CMD, PRE_PUSH)
DEFAULT_TIMEOUT = 600.0
KILL_GRACE = 10.0  # seconds between SIGTERM and SIGKILL to a command past its timeout
PROC = Path("/proc")  # the process table the leftover sweep reads
PR_SET_CHILD_SUBREAPER = 36

REMIND = 6 * 3600  # a reminder this long after the last notice of an episode
STATUS = "last-run.json"  # exchange-pull writes it after each run; the relay watch reads it
PAGE_TIMEOUT = 60.0


class Refused(Exception):
    """A setting is unusable: refuse to start, exit 2."""


@dataclass
class Shared:
    """The settings both units read: what the relay watch needs, and no more."""
    tree: Path
    inbox: Path
    state: Path
    peer: str
    page_cmd: Path | None = None


@dataclass
class Config:
    tree: Path
    cmd: Path
    pre_push: Path
    inbox: Path
    state: Path
    peer: str
    timeout: float
    heartbeat: str | None = None  # the heartbeat file's path in the tree
    page_cmd: Path | None = None
    alerts: tuple[str, ...] = ()  # fnmatch patterns for an alert file's name


@dataclass
class Run:
    """One run's clock: epoch seconds, the UTC text in files, and the local name prefix."""
    t: float

    @property
    def iso(self) -> str:
        return datetime.fromtimestamp(self.t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    @property
    def prefix(self) -> str:
        return datetime.fromtimestamp(self.t).strftime("%Y-%m-%d-%H%M")


# Settings.

def real_path(name: str, env: dict[str, str], kind: str) -> Path:
    """A setting that names a real folder (`kind` "folder") or a regular executable file:
    absolute, no `~`, no `..`, and no symbolic link anywhere on the way."""
    value = env.get(name, "")
    if not value:
        raise Refused(f"{name} is not set")
    if value.startswith("~"):
        raise Refused(f"{name} starts with ~; give an absolute path")
    if not os.path.isabs(value):
        raise Refused(f"{name} is not an absolute path")
    path = Path(value)
    if ".." in path.parts:
        raise Refused(f"{name} holds ..")
    try:
        resolved = path.resolve(strict=True)
        st = os.lstat(path)
    except (OSError, RuntimeError):
        raise Refused(f"{name} names nothing that exists") from None
    if resolved != path:
        raise Refused(f"{name} resolves through a symbolic link")
    if kind == "folder":
        if not stat.S_ISDIR(st.st_mode):
            raise Refused(f"{name} is not a folder")
    elif not (stat.S_ISREG(st.st_mode) and os.access(path, os.X_OK)):
        raise Refused(f"{name} is not a regular executable file")
    return path


def peer_name(env: dict[str, str]) -> str:
    value = env.get(PEER, "")
    if not value:
        raise Refused(f"{PEER} is not set")
    try:
        slug = xl.peer_slug(value)
    except xl.CannotRun:
        raise Refused(f"{PEER} is not a peer slug") from None
    if slug != value:
        raise Refused(f"{PEER} is not a peer slug")
    return slug


def timeout(env: dict[str, str]) -> float:
    value = env.get(TIMEOUT)
    if value is None:
        return DEFAULT_TIMEOUT
    try:
        seconds = float(value)
    except ValueError:
        raise Refused(f"{TIMEOUT} is not a number of seconds") from None
    if not (math.isfinite(seconds) and seconds > 0):
        raise Refused(f"{TIMEOUT} is not a positive number of seconds")
    return seconds


def usable(name: str, env: dict[str, str]) -> Path | None:
    try:
        return real_path(name, env, "folder")
    except Refused:
        return None


def heartbeat_path(env: dict[str, str], peer: str) -> str | None:
    """The heartbeat file's path in the tree, or None when unset: relative, plain parts only,
    and under the inbound folder, where the hub check can name it in a `take in:` line."""
    if HEARTBEAT not in env:
        return None
    value = env[HEARTBEAT]
    if not value:
        raise Refused(f"{HEARTBEAT} is empty")
    if value.startswith("~"):
        raise Refused(f"{HEARTBEAT} starts with ~; give a path in the tree")
    if os.path.isabs(value):
        raise Refused(f"{HEARTBEAT} is absolute; give a path in the tree")
    parts = value.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise Refused(f"{HEARTBEAT} holds an empty part, . or ..")
    if len(parts) < 2 or parts[0] != xl.inbound("hl", peer):
        raise Refused(f"{HEARTBEAT} is not a file under {xl.inbound('hl', peer)}/")
    return value


def alert_patterns(env: dict[str, str]) -> tuple[str, ...]:
    """The alert name patterns, `:`-separated; none when unset. Each matches a file name only,
    so a pattern with `/` or an empty one is refused."""
    if ALERT_GLOB not in env:
        return ()
    patterns = tuple(env[ALERT_GLOB].split(":"))
    if any(not p.strip() for p in patterns):
        raise Refused(f"{ALERT_GLOB} is empty or holds an empty pattern")
    if any("/" in p for p in patterns):
        raise Refused(f"{ALERT_GLOB} holds a /; a pattern matches a file name only")
    return patterns


def read_shared(env: dict[str, str]) -> Shared:
    """The shared settings, with their refusals. The relay watch reads these alone, so a pull-only
    setting that breaks (a pull command gone, a guard that lost its execute bit) cannot stop the
    watch that should page about it."""
    folders = {name: real_path(name, env, "folder") for name in FOLDERS}
    peer = peer_name(env)
    page_cmd = real_path(PAGE_CMD, env, "program") if PAGE_CMD in env else None
    for name in (STATE, INBOX):  # a pull may rewrite anything in the tree
        if folders[name].is_relative_to(folders[TREE]):
            raise Refused(f"{name} is inside {TREE}")
    return Shared(tree=folders[TREE], inbox=folders[INBOX], state=folders[STATE], peer=peer,
                  page_cmd=page_cmd)


def read_config(env: dict[str, str]) -> Config:
    """The pull's settings: the shared ones, then the pull-only ones, each with its refusal."""
    shared = read_shared(env)
    programs = {name: real_path(name, env, "program") for name in PROGRAMS}
    heartbeat = heartbeat_path(env, shared.peer)
    if heartbeat is not None and shared.page_cmd is None:
        raise Refused(f"{PAGE_CMD} is not set; {HEARTBEAT} needs it")
    alerts = alert_patterns(env)
    if alerts and shared.page_cmd is None:
        raise Refused(f"{PAGE_CMD} is not set; {ALERT_GLOB} needs it")
    return Config(tree=shared.tree, cmd=programs[CMD], pre_push=programs[PRE_PUSH],
                  inbox=shared.inbox, state=shared.state, peer=shared.peer,
                  timeout=timeout(env), heartbeat=heartbeat, page_cmd=shared.page_cmd,
                  alerts=alerts)


# Files and commands.

def write_new(folder: Path, stem: str, text: str) -> str:
    """Write `<stem>.md` into `folder` atomically and never over a file already there: a
    temporary name in the same folder, then a link to the final name (`-2`, `-3`, ... when the
    name is taken). Returns the name written."""
    tmp = folder / f".{stem}.md.tmp.{os.getpid()}"
    try:
        with open(tmp, "x", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        for n in range(1, 1000):
            name = f"{stem}.md" if n == 1 else f"{stem}-{n}.md"
            try:
                os.link(tmp, folder / name)
                return name
            except FileExistsError:
                continue
        raise FileExistsError(f"no free name for {stem}")
    finally:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(tmp)


def notice_within(inbox: Path, tail: str, now: float, window: float = REMIND) -> bool:
    """Whether the inbox holds a notice `YYYY-MM-DD-HHMM<tail>.md` (or `-N.md`) written less than
    `window` ago: the budget of a refusal notice when no usable state folder keeps an episode.
    An inbox that cannot be listed holds none."""
    earlier = re.compile(rf"^\d{{4}}-\d\d-\d\d-\d{{4}}{re.escape(tail)}(-\d+)?\.md$")
    with contextlib.suppress(OSError):
        for entry in os.scandir(inbox):
            if (earlier.match(entry.name)
                    and now - entry.stat(follow_symlinks=False).st_mtime < window):
                return True
    return False


def write_json(path: Path, data) -> None:
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    try:
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=1)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    finally:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(tmp)


def errname(e: OSError) -> str:
    return f"error {errno.errorcode.get(e.errno, e.errno)}" if e.errno else type(e).__name__


def result_of(rc: int) -> str:
    if rc < 0:
        try:
            return f"signal {signal.Signals(-rc).name}"
        except ValueError:
            return f"signal {-rc}"
    return f"exit {rc}"


def run_timed(argv: list[str], seconds: float, log, sweep: bool = False
              ) -> tuple[int, bool, str | None]:
    """Run `argv` with no shell, its output to the log, in its own process group. Past
    `seconds` the group gets SIGTERM, and SIGKILL KILL_GRACE later. Its exit code (negative
    for a signal), whether it timed out, and with `sweep`, whatever the result, what
    `sweep_group` found left running and killed (None when nothing). OSError when it cannot
    start."""
    log.flush()
    proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                            start_new_session=True, close_fds=True)
    try:
        rc, timed_out = proc.wait(timeout=seconds), False
    except subprocess.TimeoutExpired:
        timed_out = True
        with contextlib.suppress(ProcessLookupError):
            os.killpg(proc.pid, signal.SIGTERM)
        try:
            rc = proc.wait(timeout=KILL_GRACE)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGKILL)
            rc = proc.wait()
    return rc, timed_out, (left_result(*sweep_group(proc.pid)) if sweep else None)


def become_subreaper() -> bool:
    """Linux: a process orphaned below this one is re-parented to it, so a process that left
    its group or session is still found by `sweep_group`. False where that cannot be done."""
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        return libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) == 0
    except (OSError, AttributeError):
        return False


def live_children(proc: Path = PROC) -> list[tuple[int, int]]:
    """This process's children that are not zombies, as (pid, process group)."""
    me, out = os.getpid(), []
    with contextlib.suppress(OSError):
        for name in os.listdir(proc):
            if not name.isdigit():
                continue
            try:
                text = (proc / name / "stat").read_text(encoding="utf-8", errors="replace")
                state, ppid, pgrp = text[text.rindex(")") + 2:].split()[:3]
            except (OSError, ValueError):
                continue  # gone, or not a stat line
            if int(ppid) == me and state != "Z":
                out.append((int(name), int(pgrp)))
    return out


def reap() -> None:
    """Collect every child that has exited, so a killed one leaves no zombie."""
    with contextlib.suppress(ChildProcessError):
        while os.waitpid(-1, os.WNOHANG)[0]:
            pass


def group_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def sweep_group(pgid: int, grace: float = KILL_GRACE,
                children=live_children) -> tuple[int, int, bool]:
    """After a command's leader exited: kill what is left in its process group, and each child
    of this process outside it (a subreaper's re-parented orphans: what left the group or its
    session), with SIGTERM, then SIGKILL `grace` seconds later. Returns (processes found left,
    of them outside the group, whether any still runs after both). Called only while no other
    child of this process runs, since it reaps every child that exits."""
    left, outside = set(), set()
    group_seen = False
    sig, deadline, killed = signal.SIGTERM, time.monotonic() + grace, False
    while True:
        reap()
        kids = children()
        in_group = group_alive(pgid)
        group_seen = group_seen or in_group
        for pid, pgrp in kids:
            left.add(pid)
            if pgrp != pgid:
                outside.add(pid)
        if not kids and not in_group:
            return max(len(left), int(group_seen)), len(outside), False
        if time.monotonic() >= deadline:
            if killed:
                return max(len(left), 1), len(outside), True
            sig, deadline, killed = signal.SIGKILL, time.monotonic() + grace, True
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(pgid, sig)
        for pid, pgrp in kids:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                if pgrp == pid:  # it made a group of its own: what it started is in it
                    os.killpg(pgrp, sig)
                os.kill(pid, sig)
        time.sleep(0.05)


def left_result(left: int, outside: int, still: bool) -> str | None:
    """What a sweep found, as an alarm names it; None when nothing was left."""
    if not left:
        return None
    text = f"{left} process{'' if left == 1 else 'es'} left running"
    if outside:
        text += f", {outside} outside its process group"
    if still:
        text += ", still running after SIGKILL"
    return text


def timed_result(rc: int, timed_out: bool, seconds: float) -> str | None:
    """None for a clean exit; otherwise what went wrong, as an alarm names it."""
    if timed_out:
        return f"{result_of(rc)} after the {seconds:g} s timeout"
    return None if rc == 0 else result_of(rc)


def take_lock(path: Path) -> int | None:
    """The exclusive lock on `path`: its file descriptor, held; None when another holds it."""
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        return None
    except OSError:
        os.close(fd)
        raise
    return fd


def age_text(age: float | None) -> str:
    return "none on record" if age is None else f"{int(max(age, 0) // 60)} min ago"


def parse_iso(text: str) -> float | None:
    """An ISO 8601 time with a zone as epoch seconds, as exchange-lint reads the stamp; None for
    anything else."""
    try:
        when = datetime.fromisoformat(text.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    if when.tzinfo is None or when.utcoffset() is None:
        return None
    return when.timestamp()


def notice_due(ep: dict | None, cause: str, now: float) -> str | None:
    """Whether a notice is due for `cause`, and which: the first of an episode, a changed cause,
    or a reminder REMIND after the last one; None within the budget. `ep` holds the episode's
    `cause` and `last_page`."""
    if ep is None:
        return "the first of this episode"
    if ep.get("cause") != cause:
        return "the cause changed"
    last = ep.get("last_page")
    if not isinstance(last, (int, float)) or now - last >= REMIND:
        return "a reminder; one every 6 h while it lasts"
    return None


def send_notice(inbox: Path, stem: str, text: str, page_cmd: Path, line: str,
                log) -> str | None:
    """Write `<stem>.md` into the inbox, then run the page command with the one line (no
    shell, PAGE_TIMEOUT). What went wrong first, or None when both worked."""
    try:
        write_new(inbox, stem, text)
    except OSError as e:
        return f"notice file write {errname(e)}"
    return page(page_cmd, line, log)


def page(page_cmd: Path, line: str, log) -> str | None:
    """Run the page command with the one line (no shell, PAGE_TIMEOUT): what went wrong, or
    None when it worked."""
    try:
        rc, timed_out, _ = run_timed([str(page_cmd), line], PAGE_TIMEOUT, log)
    except OSError as e:
        return f"could not start: {errname(e)}"
    return timed_result(rc, timed_out, PAGE_TIMEOUT)


def snap(st: os.stat_result) -> tuple:
    """What shows that a file changed: inode, size, modification and change times."""
    return st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def steady(before: os.stat_result, after: os.stat_result, seen: tuple | None = None) -> bool:
    """Whether bytes read from one open file between two fstats of it are that file's bytes:
    the fstat after the read equals the one before it and, when given, the check's snapshot
    `seen` (a `snap`). A test made only before the read passes bytes that a writer changed
    during it."""
    return snap(before) == snap(after) and (seen is None or snap(after) == seen)


def read_small(path: Path, limit: int, seen: tuple | None = None
               ) -> tuple[str, bytes | None, os.stat_result | None]:
    """A small file read whole, never through a link: ("missing", None, None); ("malformed",
    None, None) for a link, a file that is not regular, one over `limit` bytes, or one that
    is not `steady` across the read (and so, when `seen` is given, not the file the check
    passed); or ("read", its bytes, its fstat)."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NOCTTY | os.O_NONBLOCK)
    except FileNotFoundError:
        return "missing", None, None
    except OSError:
        return "malformed", None, None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > limit:
            return "malformed", None, None
        data = b""
        while len(data) <= limit and (chunk := os.read(fd, limit + 1)):
            data += chunk
        after = os.fstat(fd)
    except OSError:
        return "malformed", None, None
    finally:
        os.close(fd)
    if len(data) > limit or not steady(st, after, seen):
        return "malformed", None, None
    return "read", data, after
