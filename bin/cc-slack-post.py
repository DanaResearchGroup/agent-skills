#!/usr/bin/env python3
"""Post a message to the CC comms Slack channel as the bot.

Usage:
    cc-slack-post.py "<message>" [thread_ts]
    cc-slack-post.py --which-channel
    cc-slack-post.py --no-channel-notice <caller>
    cc-slack-post.py --unposted [--since <YYYY-MM-DD | ISO time>] [--json]
    cc-slack-post.py --guard-status

Posting prints "OK" then the message ts, and exits 0.

Exit codes:
    0   posted (or, for the read-only modes, done)
    1   post failed: token unreadable, network error, or a Slack error.
        One line is appended to the unposted log, with its reason.
        For --guard-status: the text check is set and broken.
    2   usage error; nothing is logged.
    78  no channel (EX_CONFIG): nothing was sent and no request was made.
        Prints one "ERR" line that says where to set the channel, and appends
        one line to the unposted log.

Channel, first match wins (resolve_channel()):
    1. CC_SLACK_CHANNEL in this process's environment.
    2. env.CC_SLACK_CHANNEL in the Claude Code settings file,
       $CLAUDE_CONFIG_DIR/settings.json, else ~/.claude/settings.json.
       The file is opened read-only and only that one key is taken; nothing
       else in it is printed, logged or copied. A missing, empty, unreadable or
       malformed file, or a value that is not a non-empty string, is no channel.
    Systemd units and plain shells never see Claude Code's settings `env`
    block, which is why the poster reads the file itself.

Text check (optional): a machine can have words that must never go online. Its
owner names a check program in .config/cc-slack/guard.conf, in the home folder
that the user database gives (not $HOME: a caller's environment must not switch
the check off). The file holds comments, blank lines and one line
"check <absolute path of a program>". No file: no check, and every text goes out.
Before each send the program gets the full text on standard input, as UTF-8,
with no arguments, in "/" and with a small fixed environment: HOME, LANG, PATH,
and TMPDIR, a new empty folder (mode 700) for this one call. The poster makes it
in the caller's own TMPDIR (an absolute path of a real folder, not a link), else
in the system's temp folder, and removes it with all that is in it after the
check ends. Its output is thrown away. Its exit code decides:
    0               clear: the text goes out byte for byte.
    1               hit: a fixed neutral line goes out in the text's place.
    anything else   cannot judge: the neutral line. So are a signal, a program
                    that does not start, no answer in 10 s, no place for the
                    temp folder, a broken setting file, and a thread_ts that is
                    not a Slack time (it would go online unchecked, so it is
                    dropped).
Standard output and the exit code do not change. After the send, one line on
standard error says that the text was held back. No option sends a text past a
check that is set. Held log: state/slack-held.jsonl beside the unposted log,
{"ts", "caller", "reason", "message_len"}, reason "hit" or "cannot-judge"; never
the text. --guard-status prints "guard: none", "guard: set" or
"guard: broken (<why>)" and sends nothing; "set" means that the program cleared a
harmless text just now.

What the check cannot see: a word that the machine's program does not know; a
program that is not this poster and talks to Slack by itself; a setting file
that somebody removed (--guard-status then says "none").

The caller's TMPDIR is the caller's choice, and no other variable of the caller
reaches the program. A caller that points it at a bad place gets the neutral
line: the check is against mistakes, not against a caller who works to hide a
word. What the poster cannot see or mend, and what happens then:
    a session with no writable temp folder at all: the neutral line;
    a program that ignores TMPDIR and writes elsewhere: its own fault; where it
        cannot write it cannot judge, and what it leaves there stays;
    a caller that removes the folder while the check runs: the program fails,
        the neutral line;
    a poster that is killed during the check, or a process that the program
        leaves behind and that still writes: the folder can stay.

Unposted log: ${AUTODEV_HOME:-$HOME/agents}/state/slack-unposted.jsonl, one JSON
line per line not posted: {"ts", "caller", "reason", "message_len", "detail"}.
The message text is never written, also when the server's answer repeats it.
Reasons: no-channel, token-unreadable, request-failed, slack-error.
`--unposted` counts them by reason, with the time each reason was first seen; a
missing or empty log counts as 0.

`--no-channel-notice <caller>` is for callers that got exit 78: it prints
"slack: no channel" at most once per day per caller, through a dated marker
state/slack-no-channel.<caller>.<YYYY-MM-DD>, and always exits 0.

Other environment:
    CC_SLACK_TOKEN_FILE  default "~/.claude/.slack-bot-token"
    CC_SLACK_CALLER      the calling program's name for the unposted log;
                         default: the parent process's name
    CC_SLACK_API_URL     tests only: a loopback (127.0.0.1/localhost) URL that
                         replaces Slack's chat.postMessage endpoint
    CC_SLACK_GUARD_CONF  tests only: another setting file for the text check;
                         it counts only while CC_SLACK_API_URL is loopback
    CC_SLACK_TODAY       tests only: YYYY-MM-DD that replaces today's date
"""
import datetime
import glob
import http
import json
import os
import pwd
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

EXIT_POST_FAILED = 1
EXIT_USAGE = 2
EXIT_NO_CHANNEL = 78

API_URL = "https://slack.com/api/chat.postMessage"
UNPOSTED_LOG = "slack-unposted.jsonl"
HELD_LOG = "slack-held.jsonl"
NOTICE_PREFIX = "slack-no-channel."
LOOPBACK_HOSTS = ("127.0.0.1", "localhost", "::1")

GUARD_TIMEOUT = 10   # seconds for the check program's answer
# Where Python's tempfile looks when no variable names a folder. Its own search is
# not used: it also takes TMP and TEMP, a relative TMPDIR and, last, the current
# folder, which can be a repository or a folder that is synced to other machines.
DEFAULT_TEMP_PARENTS = ("/tmp", "/var/tmp", "/usr/tmp")
HIT = "hit"
CANNOT_JUDGE = "cannot-judge"
NEUTRAL_LINE = (
    "⚠️ A line for you was held back by this machine's text check. "
    "Look at the seat or job that waits for you; the local log has the time."
)


def _home(env):
    return env.get("HOME") or os.path.expanduser("~")


def _expand(path, env):
    """Expand a leading ~ against env's HOME (a systemd unit never expands it)."""
    if path == "~" or path.startswith("~/"):
        return _home(env) + path[1:]
    return os.path.expanduser(path)


def settings_path(env=None):
    """Path of the Claude Code settings file the channel may come from."""
    env = os.environ if env is None else env
    base = env.get("CLAUDE_CONFIG_DIR") or os.path.join(_home(env), ".claude")
    return os.path.join(_expand(base, env), "settings.json")


def _read_settings_channel(path):
    """(channel, None) from env.CC_SLACK_CHANNEL in `path`, else (None, why)."""
    try:
        # O_NONBLOCK: a FIFO in the settings file's place must not hang a timer.
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0))
    except FileNotFoundError:
        return None, "is missing"
    except OSError as e:
        return None, "is unreadable (%s)" % (e.strerror or type(e).__name__)
    try:
        with os.fdopen(fd, "rb") as f:
            if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                return None, "is not a regular file"
            raw = f.read()
    except OSError as e:
        return None, "is unreadable (%s)" % (e.strerror or type(e).__name__)
    if not raw.strip():
        return None, "is empty"
    try:
        data = json.loads(raw.decode("utf-8"))
    except (ValueError, RecursionError):
        return None, "is not valid JSON"
    block = data.get("env") if isinstance(data, dict) else None
    value = block.get("CC_SLACK_CHANNEL") if isinstance(block, dict) else None
    if value is None:
        return None, "has no env.CC_SLACK_CHANNEL"
    if not isinstance(value, str):
        return None, "has a non-string env.CC_SLACK_CHANNEL"
    if not value.strip():
        return None, "has an empty env.CC_SLACK_CHANNEL"
    return value.strip(), None


def resolve_channel(env=None):
    """Which channel, and from where; never posts.

    Returns (channel, source). On success source is "env CC_SLACK_CHANNEL" or
    "settings <path>". With no channel, channel is None and source says why,
    e.g. "<path> is missing". Import from another tool with
    importlib.util.spec_from_file_location (the file name has dashes), or run
    `cc-slack-post.py --which-channel`.
    """
    env = os.environ if env is None else env
    value = env.get("CC_SLACK_CHANNEL") or ""
    if value.strip():
        return value.strip(), "env CC_SLACK_CHANNEL"
    path = settings_path(env)
    channel, why = _read_settings_channel(path)
    if channel:
        return channel, "settings " + path
    return None, "%s %s" % (path, why)


def state_dir(env=None):
    env = os.environ if env is None else env
    base = env.get("AUTODEV_HOME") or os.path.join(_home(env), "agents")
    return os.path.join(_expand(base, env), "state")


def unposted_log_path(env=None):
    return os.path.join(state_dir(env), UNPOSTED_LOG)


def _clean_name(name):
    name = re.sub(r"[^A-Za-z0-9._-]", "_", name or "")[:64].strip("._")
    return name or "unknown"


def caller_name(env=None):
    """CC_SLACK_CALLER, else the parent process's script or program name."""
    env = os.environ if env is None else env
    if env.get("CC_SLACK_CALLER"):
        return _clean_name(env["CC_SLACK_CALLER"])
    try:
        with open("/proc/%d/cmdline" % os.getppid(), "rb") as f:
            argv = [a.decode("utf-8", "replace") for a in f.read().split(b"\0") if a]
    except OSError:
        return "unknown"
    if not argv:
        return "unknown"
    prog = os.path.basename(argv[0])
    interpreters = ("python", "python3", "bash", "sh", "dash", "zsh", "env", "node")
    if prog in interpreters and len(argv) > 1 and not argv[1].startswith("-"):
        prog = os.path.basename(argv[1])
    return _clean_name(prog)


def _now_iso():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _append_record(path, reason, message_len, env, **more):
    """Append one JSON line to `path`. Returns None, or why it failed."""
    record = {
        "ts": _now_iso(),
        "caller": caller_name(env),
        "reason": reason,
        "message_len": message_len,
        **more,
    }
    line = (json.dumps(record, ensure_ascii=False) + "\n").encode("utf-8")
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        # One write on an O_APPEND descriptor: concurrent posters never interleave.
        # O_NONBLOCK: a FIFO in the log's place must not hang the send.
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NONBLOCK
                     | getattr(os, "O_CLOEXEC", 0), 0o600)
        try:
            os.write(fd, line)
        finally:
            os.close(fd)
    except OSError as e:
        return "%s: %s" % (path, e.strerror or type(e).__name__)
    return None


def append_unposted(reason, message_len, detail="", env=None):
    """Append one line to the unposted log. Returns None, or why it failed."""
    env = os.environ if env is None else env
    return _append_record(unposted_log_path(env), reason, message_len, env, detail=str(detail)[:200])


def append_held(reason, message_len, env=None):
    """Append one line to the held log. Returns None, or why it failed."""
    env = os.environ if env is None else env
    return _append_record(os.path.join(state_dir(env), HELD_LOG), reason, message_len, env)


def _today(env):
    forced = env.get("CC_SLACK_TODAY", "")
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", forced):
        return forced
    return datetime.date.today().isoformat()


def no_channel_notice(caller, env=None):
    """The once-a-day line for `caller`, or "" when today's was already given.

    The marker is created with O_EXCL, so two callers racing on the same day
    print exactly one line between them; there is no check-then-create window.
    """
    env = os.environ if env is None else env
    caller = _clean_name(caller)
    sdir = state_dir(env)
    marker = os.path.join(sdir, "%s%s.%s" % (NOTICE_PREFIX, caller, _today(env)))
    try:
        os.makedirs(sdir, exist_ok=True)
        os.close(os.open(marker, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600))
    except FileExistsError:
        return ""
    except OSError as e:
        # Loud beats quiet: with no record of today, say it every time.
        return "slack: no channel (cannot record today's notice: %s)" % (e.strerror or type(e).__name__)
    # Drop only older days' markers: a caller whose clock read was just before
    # midnight must not delete the marker another caller made for the new day.
    stem = NOTICE_PREFIX + caller + "."
    for old in glob.glob(os.path.join(glob.escape(sdir), glob.escape(stem) + "*")):
        if os.path.basename(old)[len(stem):] < _today(env):
            try:
                os.unlink(old)
            except OSError:
                pass
    return "slack: no channel"


def _parse_time(text):
    """A date (UTC midnight) or ISO time as an aware datetime; None if invalid."""
    text = (text or "").strip()
    try:
        if re.fullmatch(r"\d{4}-\d{2}-\d{2}", text):
            return datetime.datetime.strptime(text, "%Y-%m-%d").replace(tzinfo=datetime.timezone.utc)
        t = datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        return None
    return t if t.tzinfo else t.replace(tzinfo=datetime.timezone.utc)


def count_unposted(since=None, env=None):
    """Count unposted lines at or after `since` (aware datetime or None).

    Returns {"log", "total", "reasons": {reason: {"count", "first"}}, "skipped"}.
    A missing log counts as 0; an unreadable one raises OSError, so a watchdog
    never reads a log it cannot open as all clear.
    """
    path = unposted_log_path(env)
    out = {"log": path, "total": 0, "reasons": {}, "skipped": 0}
    try:
        with open(path, "rb") as f:
            lines = f.read().decode("utf-8", "replace").splitlines()
    except FileNotFoundError:
        return out
    for line in lines:
        if not line.strip():
            continue
        try:
            rec = json.loads(line)
            if not isinstance(rec["ts"], str):  # a number or null is unreadable, not a crash
                raise TypeError("ts is not a string")
            ts = _parse_time(rec["ts"])
            reason = str(rec["reason"])
        except (ValueError, KeyError, TypeError):
            ts = None
        if ts is None:
            out["skipped"] += 1
            continue
        if since is not None and ts < since:
            continue
        out["total"] += 1
        slot = out["reasons"].setdefault(reason, {"count": 0, "first": rec["ts"]})
        slot["count"] += 1
        if ts < _parse_time(slot["first"]):
            slot["first"] = rec["ts"]
    return out


def _cmd_unposted(args):
    since, as_json = None, False
    i = 0
    while i < len(args):
        if args[i] == "--json":
            as_json = True
        elif args[i] == "--since" and i + 1 < len(args):
            since = _parse_time(args[i + 1])
            if since is None:
                print("ERR --since takes YYYY-MM-DD or an ISO time, got %r" % args[i + 1])
                return EXIT_USAGE
            i += 1
        else:
            print("usage: cc-slack-post.py --unposted [--since <date>] [--json]")
            return EXIT_USAGE
        i += 1
    try:
        res = count_unposted(since)
    except OSError as e:
        print("ERR cannot read %s: %s" % (unposted_log_path(), e.strerror or type(e).__name__))
        return EXIT_POST_FAILED
    # An offset --since filters correctly; print it in UTC so the Z is true.
    res["since"] = since.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if since else None
    if as_json:
        print(json.dumps(res, sort_keys=True))
        return 0
    head = "unposted %d" % res["total"]
    head += " since %s" % res["since"] if since else " (all time)"
    print(head + " — log %s" % res["log"])
    for reason, slot in sorted(res["reasons"].items()):
        print("  %s %d first %s" % (reason, slot["count"], slot["first"]))
    if res["skipped"]:
        print("  (%d unreadable line(s) skipped)" % res["skipped"])
    return 0


def _api_url(env):
    url = env.get("CC_SLACK_API_URL")
    if not url:
        return API_URL
    host = urllib.parse.urlsplit(url).hostname or ""
    return url if host in LOOPBACK_HOSTS else None


def _database_home():
    return pwd.getpwuid(os.getuid()).pw_dir


def guard_conf_path(env=None):
    """The text check's setting file. KeyError: the user database has no such user."""
    env = os.environ if env is None else env
    named = env.get("CC_SLACK_GUARD_CONF")
    if named and env.get("CC_SLACK_API_URL") and _api_url(env):
        return named   # a test: nothing it posts can leave this machine
    return os.path.join(_database_home(), ".config", "cc-slack", "guard.conf")


def read_guard(env=None):
    """(program, None) when a check is set, (None, None) when none is, and
    (None, why) when the setting is broken. `why` never quotes the file."""
    unreadable = None, "it cannot be read"
    try:
        path = guard_conf_path(env)
        # O_NONBLOCK: a FIFO in the file's place must not hang a timer.
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0))
    except FileNotFoundError:
        # A link that leads nowhere is a setting that lost its file, not no setting.
        dangling = any(os.path.islink(p) and not os.path.exists(p) for p in (path, os.path.dirname(path)))
        return unreadable if dangling else (None, None)
    except (OSError, KeyError):
        return unreadable
    try:
        with os.fdopen(fd, "rb") as f:
            if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                return unreadable
            lines = f.read().decode("utf-8").split("\n")
    except (OSError, ValueError):
        return unreadable
    programs = []
    for line in lines:
        words = line.split(None, 1)
        if not words or words[0].startswith("#"):
            continue
        if words[0] != "check":
            return None, "it has an unknown word"
        programs.append(words[1].strip() if len(words) > 1 else "")
    if not programs:
        return None, "it has no check line"
    if len(programs) > 1:
        return None, "it has two check lines"
    if not os.path.isabs(programs[0]):
        return None, "the path is not absolute"
    return programs[0], None


def _kill_group(proc):
    """Kill a check program that did not end, and its children."""
    for kill in (lambda: os.killpg(proc.pid, signal.SIGKILL), proc.kill):
        try:
            kill()
        except OSError:
            pass
    try:
        proc.wait(timeout=1)
    except subprocess.TimeoutExpired:
        pass


def _make_check_folder(env):
    """A new private folder for one call of the check program, or None."""
    parents = list(DEFAULT_TEMP_PARENTS)
    named = env.get("TMPDIR") or ""
    if os.path.isabs(named):
        named = os.path.normpath(named)   # lstat follows a link that ends in "/"
        try:
            if stat.S_ISDIR(os.lstat(named).st_mode):
                parents.insert(0, named)
        except OSError:
            pass
    for parent in parents:
        try:
            folder = tempfile.mkdtemp(prefix="cc-slack-check.", dir=parent)
            st = os.lstat(folder)
        except OSError:
            continue
        if stat.S_ISDIR(st.st_mode) and st.st_uid == os.getuid() and st.st_mode & 0o777 == 0o700:
            return folder
        try:
            os.rmdir(folder)   # takes an empty folder only, never a link
        except OSError:
            pass
    return None


def _remove_check_folder(folder):
    """Remove the folder and what the program left in it; follow no link.

    It says nothing and never fails: the verdict stands without it.
    """
    try:
        for _ in range(3):   # a killed child can still finish one last write
            shutil.rmtree(folder, ignore_errors=True)   # refuses a link in the folder's place
            if not os.path.lexists(folder):
                return
            if not stat.S_ISDIR(os.lstat(folder).st_mode):
                os.unlink(folder)
                return
            # The program can leave a folder that its owner cannot list.
            os.chmod(folder, 0o700)
            for root, dirs, _files in os.walk(folder):
                for path in (os.path.join(root, d) for d in dirs):
                    if not os.path.islink(path):
                        os.chmod(path, 0o700)
            time.sleep(0.05)
    except Exception:
        pass


def _run_check(program, text, folder):
    """None when `program` clears `text`, else HIT or CANNOT_JUDGE."""
    proc = code = None
    try:
        # A caller can hand down an ignored SIGCHLD. A child's exit status is then
        # lost, and subprocess reports a lost status as 0, which would read as clear.
        signal.signal(signal.SIGCHLD, signal.SIG_DFL)
        proc = subprocess.Popen(
            [program],
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,   # it could hold the word
            stderr=subprocess.DEVNULL,
            cwd="/",
            env={"HOME": _database_home(), "LANG": "C.UTF-8", "PATH": "/usr/local/bin:/usr/bin:/bin",
                 "TMPDIR": folder},
            start_new_session=True,      # its own process group, for _kill_group
        )
        proc.communicate(text.encode("utf-8"), timeout=GUARD_TIMEOUT)
        code = proc.returncode
    except Exception:   # whatever went wrong, nobody judged the text
        code = None
    finally:
        if proc is not None and proc.returncode is None:
            _kill_group(proc)
    if code == 0:
        return None
    return HIT if code == 1 else CANNOT_JUDGE


def ask_guard(program, text):
    """(held, why): held is None when `program` clears `text`, else HIT or
    CANNOT_JUDGE. `why` is None unless the program was not asked at all."""
    folder = _make_check_folder(os.environ)
    if folder is None:
        return CANNOT_JUDGE, "no temp folder can be made for the program"
    try:
        return _run_check(program, text, folder), None
    finally:
        _remove_check_folder(folder)


def check_text(message, thread=None, env=None):
    """What may go out: (text, thread, None), or the neutral line and why."""
    program, broken = read_guard(env)
    if program is None and broken is None:
        return message, thread, None
    if thread and not re.fullmatch(r"[0-9]+\.[0-9]+", thread):
        # Not a Slack time, e.g. the second word of an unquoted text. The program
        # judges the text only, so this value must not go online.
        return NEUTRAL_LINE, None, CANNOT_JUDGE
    held = CANNOT_JUDGE if broken else ask_guard(program, message)[0]
    return (NEUTRAL_LINE if held else message), thread, held


def _say_held(reason):
    """One line on standard error, after the lines on standard output: callers
    that merge the two streams read the first line. It never fails the post."""
    if sys.stderr is None:   # closed by the caller: 2 may be another file by now
        return
    try:
        if sys.stdout is not None:
            sys.stdout.flush()
    except (OSError, ValueError):
        pass
    try:
        os.write(2, ("cc-slack-post: the text check held this text back (%s)\n"
                     % reason.replace("-", " ")).encode("ascii"))
    except OSError:
        pass


def _cmd_guard_status():
    program, broken = read_guard()
    if program is None and broken is None:
        print("guard: none")
        return 0
    if program is not None:
        held, why = ask_guard(program, "guard status")
        if held:
            broken = why or ("the program calls a harmless text a hit" if held == HIT
                             else "the program cannot judge a harmless text")
    if broken:
        print("guard: broken (%s)" % broken)
        return EXIT_POST_FAILED
    print("guard: set")
    return 0


def _logged_exception(e):
    """The part of a failed request's error that no server can choose."""
    if isinstance(e, urllib.error.HTTPError):
        try:
            return "HTTP Error %d: %s" % (e.code, http.HTTPStatus(e.code).phrase)
        except ValueError:
            return "HTTP Error %d" % e.code
    return str(e) if isinstance(e, OSError) else type(e).__name__


def _logged_error(error, message):
    """Slack's error word, unless it is no such word, or it and the text overlap."""
    text = message.strip().lower()
    if (isinstance(error, str) and re.fullmatch(r"[a-z0-9_]+", error)
            and error not in text and text not in error):
        return error
    return "error not repeated here"


def _post_failed(reason, message, detail, logged=None):
    """`logged` replaces `detail` in the log, where no part of a text may stand."""
    why = append_unposted(reason, len(message), detail if logged is None else logged)
    print("ERR " + detail + (" (could not log it: %s)" % why if why else ""))
    return EXIT_POST_FAILED


def post(message, thread=None):
    channel, source = resolve_channel()
    if not channel:
        why = append_unposted("no-channel", len(message), source)
        logged = "could not log it: %s" % why if why else "logged to %s" % unposted_log_path()
        print(
            "ERR CC_SLACK_CHANNEL is not set: not in the environment, and %s — not posted, %s. "
            "Set env.CC_SLACK_CHANNEL in %s or export CC_SLACK_CHANNEL (see SETUP.md)."
            % (source, logged, settings_path())
        )
        return EXIT_NO_CHANNEL

    url = _api_url(os.environ)
    if url is None:
        print("ERR CC_SLACK_API_URL must be a loopback URL (it is for tests only)")
        return EXIT_USAGE

    token_file = os.path.expanduser(
        os.environ.get("CC_SLACK_TOKEN_FILE", "~/.claude/.slack-bot-token")
    )
    try:
        with open(token_file) as f:
            token = f.read().strip()
    except OSError as e:
        return _post_failed("token-unreadable", message, "cannot read token file %s: %s" % (token_file, e))

    text, thread, held = check_text(message, thread)
    if held:
        append_held(held, len(message))
    payload = {"channel": channel, "text": text}
    if thread:
        payload["thread_ts"] = thread
        # Always broadcast thread replies to the channel ("Also send to channel"):
        # plain thread replies do not trigger a Slack alert, so the user never
        # sees that a message is pending.
        payload["reply_broadcast"] = True

    code = _send(url, token, payload, message)
    if held:
        _say_held(held)
    return code


def _send(url, token, payload, message):
    """The one place that sends; post() calls it, after check_text()."""
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json; charset=utf-8",
        },
    )
    # A test's loopback URL never goes through a proxy: it must stay on this machine.
    handlers = [] if url == API_URL else [urllib.request.ProxyHandler({})]
    try:
        resp = json.load(urllib.request.build_opener(*handlers).open(req, timeout=30))
    except Exception as e:
        return _post_failed("request-failed", message, "request failed: %s" % e,
                            "request failed: " + _logged_exception(e))
    if not isinstance(resp, dict):
        return _post_failed("slack-error", message, "unexpected reply from Slack")

    if resp.get("ok"):
        print("OK")
        print(resp.get("ts", ""))
        return 0
    error = resp.get("error")
    return _post_failed("slack-error", message, str(error), _logged_error(error, message))


def main(argv=None):
    args = sys.argv[1:] if argv is None else argv
    first = args[0] if args else ""
    if first == "--unposted":
        return _cmd_unposted(args[1:])
    if first == "--which-channel":
        channel, source = resolve_channel()
        if channel:
            print("%s\t%s" % (channel, source))
            return 0
        print("ERR CC_SLACK_CHANNEL is not set: not in the environment, and %s" % source)
        return EXIT_NO_CHANNEL
    if first == "--no-channel-notice":
        line = no_channel_notice(args[1] if len(args) > 1 else "")
        if line:
            print(line)
        return 0
    if first == "--guard-status":
        return _cmd_guard_status()
    if first in ("-h", "--help"):
        print(__doc__)
        return 0
    if not first.strip():
        print("usage: cc-slack-post.py <message> [thread_ts]", file=sys.stderr)
        return EXIT_USAGE
    thread = args[1] if len(args) > 1 and args[1] not in ("", "-") else None
    return post(first, thread)


if __name__ == "__main__":
    sys.exit(main())
