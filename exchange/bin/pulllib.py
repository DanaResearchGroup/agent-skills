"""Shared parts of exchange-pull and exchange-relay-watch: the settings, both read from one env
file with the same refusals; atomic notice and state writes; a timed command with no shell.
"""

from __future__ import annotations

import contextlib
import errno
import fcntl
import json
import math
import os
import signal
import stat
import subprocess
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

REMIND = 6 * 3600  # a reminder this long after the last notice of an episode
STATUS = "last-run.json"  # exchange-pull writes it after each run; the relay watch reads it
PAGE_TIMEOUT = 60.0


class Refused(Exception):
    """A setting is unusable: refuse to start, exit 2."""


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


def read_config(env: dict[str, str]) -> Config:
    folders = {name: real_path(name, env, "folder") for name in FOLDERS}
    programs = {name: real_path(name, env, "program") for name in PROGRAMS}
    peer = peer_name(env)
    heartbeat = heartbeat_path(env, peer)
    page_cmd = real_path(PAGE_CMD, env, "program") if PAGE_CMD in env else None
    if heartbeat is not None and page_cmd is None:
        raise Refused(f"{PAGE_CMD} is not set; {HEARTBEAT} needs it")
    alerts = alert_patterns(env)
    if alerts and page_cmd is None:
        raise Refused(f"{PAGE_CMD} is not set; {ALERT_GLOB} needs it")
    return Config(tree=folders[TREE], cmd=programs[CMD], pre_push=programs[PRE_PUSH],
                  inbox=folders[INBOX], state=folders[STATE], peer=peer,
                  timeout=timeout(env), heartbeat=heartbeat, page_cmd=page_cmd,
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


def run_timed(argv: list[str], seconds: float, log) -> tuple[int, bool]:
    """Run `argv` with no shell, its output to the log, in its own process group. Past
    `seconds` the group gets SIGTERM, and SIGKILL KILL_GRACE later. Its exit code (negative
    for a signal) and whether it timed out. OSError when it cannot start."""
    log.flush()
    proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                            start_new_session=True, close_fds=True)
    try:
        return proc.wait(timeout=seconds), False
    except subprocess.TimeoutExpired:
        with contextlib.suppress(ProcessLookupError):
            os.killpg(proc.pid, signal.SIGTERM)
        try:
            return proc.wait(timeout=KILL_GRACE), True
        except subprocess.TimeoutExpired:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGKILL)
            return proc.wait(), True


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
        rc, timed_out = run_timed([str(page_cmd), line], PAGE_TIMEOUT, log)
    except OSError as e:
        return f"could not start: {errname(e)}"
    return timed_result(rc, timed_out, PAGE_TIMEOUT)


def read_small(path: Path, limit: int) -> tuple[str, bytes | None, os.stat_result | None]:
    """A small file read whole, never through a link: ("missing", None, None); ("malformed",
    None, None) for a link, a file that is not regular, or one over `limit` bytes; or ("read",
    its bytes, its fstat taken before the read)."""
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
    except OSError:
        return "malformed", None, None
    finally:
        os.close(fd)
    return ("malformed", None, None) if len(data) > limit else ("read", data, st)
