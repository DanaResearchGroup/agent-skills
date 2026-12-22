"""Tests for exchange/bin/exchange-pull: one pull, the stamp, the hub check, and the pointers.

Every case runs the real tool on a tree made by `exchange-init`, with a fake pull command
(fixtures/fake-pull) and a fake push guard (fixtures/fake-pre-push), both copied into the scratch
folder so no setting resolves through a link. Peer, plane and term names are synthetic. HOME is a
scratch folder holding the planes file, so no case reads this machine's own.
"""

import contextlib
import fcntl
import hashlib
import importlib.machinery
import importlib.util
import io
import json
import os
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timezone
from unittest import mock
from pathlib import Path

from readrace import rewritten_during_read

HERE = Path(__file__).resolve().parent
BIN = HERE.parent / "bin"
TOOL = BIN / "exchange-pull"
INIT = BIN / "exchange-init"
FAKE_PULL = HERE / "fixtures" / "fake-pull"
FAKE_GUARD = HERE / "fixtures" / "fake-pre-push"

PLANES = """\
# slug repo owning_persona zone
alpha example/alpha engineer any
beta  example/beta  researcher any
"""
PEER = "lmf"
OLD = time.mktime((2026, 1, 1, 0, 0, 0, 0, 0, -1))
STAMP = "2026-06-01T00:00:00Z"
TERM = "zorblax"  # one of fake-pre-push's synthetic terms

REPORT = "to-hl/artifacts/alpha/2026.12.01 a Weekly Report.md"
GATE = "to-hl/gates/beta/2026.12.01 a Merge Question.md"
BAD_NAME = "to-hl/artifacts/alpha/no date here.md"  # rule 4: not a dated name
TERM_FOLDER = f"to-hl/data/beta/2026.12.01 a {TERM.title()} Results"
CONTENT_MARK = "unique-content-marker-4711"

POINTER_RE = re.compile(rf"^\d{{4}}-\d{{2}}-\d{{2}}-\d{{4}}-from-exchange-pull-{PEER}"
                        r"-[0-9a-f]{12}(-\d+)?\.md$")
ALARM_RE = re.compile(rf"^\d{{4}}-\d{{2}}-\d{{2}}-\d{{4}}-from-exchange-pull-{PEER}"
                      r"-alarm(-\d+)?\.md$")
CLEARED_RE = re.compile(rf"^\d{{4}}-\d{{2}}-\d{{2}}-\d{{4}}-from-exchange-pull-{PEER}"
                        r"-alarm-cleared(-\d+)?\.md$")
POINTER_LINE = ("Read the copy at that path; it is the checked content. "
                "The tree path may since have changed.")
SETTINGS = ("EXCHANGE_PULL_TREE", "EXCHANGE_PULL_CMD", "EXCHANGE_PULL_PRE_PUSH",
            "EXCHANGE_PULL_INBOX", "EXCHANGE_PULL_STATE", "EXCHANGE_PULL_PEER")


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def load_tool():
    """exchange-pull as a module, for the cases that need a seam inside one run."""
    sys.dont_write_bytecode = True
    loader = importlib.machinery.SourceFileLoader("exchange_pull_tool", str(TOOL))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class PullBase(unittest.TestCase):
    tree_name = PEER  # the peer tree's folder name under the scratch folder

    def setUp(self):
        # Resolved, so a scratch folder reached through a link (macOS /var) is not refused.
        self.tmp = Path(tempfile.mkdtemp(prefix="exchange-pull-test-")).resolve()
        self.addCleanup(self._cleanup)
        self.home = self.tmp / "home"
        planes = self.home / ".config/factory/planes"
        planes.parent.mkdir(parents=True)
        planes.write_text(PLANES)
        self.tree = self.tmp / self.tree_name
        r = subprocess.run([sys.executable, str(INIT), str(self.tree), "--side", "hl",
                            "--peer", PEER, "--planes", str(planes)],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        (self.tree / ".last-transfer").write_text(STAMP + "\n")
        for p in [self.tree, *self.tree.rglob("*")]:
            os.utime(p, (OLD, OLD))
        tools = self.tmp / "tools"
        tools.mkdir()
        self.pull_cmd = tools / "pull"
        self.guard = tools / "pre-push"
        for src, dst in ((FAKE_PULL, self.pull_cmd), (FAKE_GUARD, self.guard)):
            shutil.copyfile(src, dst)
            os.chmod(dst, 0o755)
        self.src = self.tmp / "src"  # what the peer holds; the fake pull copies it all
        self.src.mkdir()
        self.inbox = self.tmp / "inbox"
        self.inbox.mkdir()
        self.state = self.tmp / "state"
        self.state.mkdir()
        self.pull_log = self.tmp / "pull.log"
        self.guard_log = self.tmp / "guard.log"
        # Later than the old stamp, earlier than any stamp a run writes now.
        self.mtime = time.time() - 120
        self.env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(self.home),
            "PYTHONDONTWRITEBYTECODE": "1",
            # exchange-screen reads the fake's terms, never the real patterns file.
            "PUSH_GUARD_PATTERNS": str(Path(__file__).resolve().parent / "fixtures"
                                       / "fake-patterns.conf"),
            "EXCHANGE_PULL_TREE": str(self.tree),
            "EXCHANGE_PULL_CMD": str(self.pull_cmd),
            "EXCHANGE_PULL_PRE_PUSH": str(self.guard),
            "EXCHANGE_PULL_INBOX": str(self.inbox),
            "EXCHANGE_PULL_STATE": str(self.state),
            "EXCHANGE_PULL_PEER": PEER,
            "FAKE_PULL_SRC": str(self.src),
            "FAKE_PULL_DEST": str(self.tree),
            "FAKE_PULL_LOG": str(self.pull_log),
            "FAKE_PRE_PUSH_LOG": str(self.guard_log),
        }

    def _cleanup(self):
        for dirpath, _, _ in os.walk(self.tmp):
            os.chmod(dirpath, 0o755)
        shutil.rmtree(self.tmp)

    def peer_writes(self, rel: str, text: str = "content\n") -> Path:
        p = self.src / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
        return p

    def run_pull(self, **env):
        full = {**self.env, "FAKE_PULL_MTIME": str(self.mtime)}
        for key, value in env.items():
            if value is None:
                full.pop(key, None)
            else:
                full[key] = value
        return subprocess.run([sys.executable, str(TOOL)], env=full, capture_output=True,
                              text=True, timeout=120)

    def inbox_names(self, pattern: re.Pattern) -> list[str]:
        return sorted(n for n in os.listdir(self.inbox) if pattern.match(n))

    def pointers(self) -> list[str]:
        return self.inbox_names(POINTER_RE)

    def alarms(self) -> list[str]:
        return self.inbox_names(ALARM_RE)

    def pointer_fields(self, name: str) -> dict[str, str]:
        text = (self.inbox / name).read_text()
        return {"copy": re.search(r"^- copy: (.+)$", text, re.M)[1],
                "sha256": re.search(r"^- sha256: ([0-9a-f]{64})$", text, re.M)[1],
                "source": re.search(r"^- source \(provenance only\): (.+)$", text, re.M)[1]}

    def pointed_at(self) -> set[tuple[str, str]]:
        """Each pointer's (source path line, sha256 line)."""
        return {(f["source"], f["sha256"]) for f in map(self.pointer_fields, self.pointers())}

    def copies(self) -> list[Path]:
        """The copy each pointer names, in pointer order."""
        return [Path(self.pointer_fields(n)["copy"]) for n in self.pointers()]

    def stamp(self) -> str:
        return (self.tree / ".last-transfer").read_text()

    def assertFailedRun(self, r, step: str) -> str:
        """A failed run: exit 1, no pointer, exactly one alarm naming `step`; its text."""
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(self.pointers(), [])
        alarms = self.alarms()
        self.assertEqual(len(alarms), 1, os.listdir(self.inbox))
        text = (self.inbox / alarms[0]).read_text()
        self.assertRegex(text, rf"(?m)^- step: {step}$")
        return text


class TestHeldFile(PullBase):
    def test_a_defect_on_one_file_delivers_no_file(self):
        self.peer_writes(REPORT, "# Weekly\n")
        self.peer_writes(BAD_NAME, "# Notes\n")
        text = self.assertFailedRun(self.run_pull(), "check")
        self.assertRegex(text, r"(?m)^- result: exit 1$")
        self.assertRegex(text, r"(?m)^- defect lines: 1$")
        self.assertNotIn("no date here", text)

    def test_a_term_in_a_folder_name_delivers_no_file(self):
        self.peer_writes(REPORT, "# Weekly\n")
        self.peer_writes(f"{TERM_FOLDER}/out.json", "{}\n")
        self.peer_writes(f"{TERM_FOLDER}/MANIFEST.sha256",
                         hashlib.sha256(b"{}\n").hexdigest() + "  out.json\n")
        text = self.assertFailedRun(self.run_pull(), "check")
        self.assertNotIn(TERM, text.lower())


class TestTermHit(PullBase):
    def test_a_term_in_content_is_caught_and_never_named(self):
        self.peer_writes(REPORT, "# Weekly\n")
        self.peer_writes(GATE, f"Merge the {TERM} change?\n")
        text = self.assertFailedRun(self.run_pull(), "check")
        self.assertNotIn(TERM, text.lower())
        self.assertNotIn("Merge Question", text)
        self.assertNotIn("Weekly Report", text)
        self.assertNotIn(str(self.tree), text)
        self.assertTrue(self.guard_log.exists(), "the push guard was never asked")


class TestFailedPull(PullBase):
    def test_a_failed_pull_alarms_and_runs_no_check(self):
        self.peer_writes(REPORT, "# Weekly\n")
        text = self.assertFailedRun(self.run_pull(FAKE_PULL_EXIT="23"), "pull")
        self.assertRegex(text, r"(?m)^- result: exit 23$")
        self.assertEqual(self.stamp(), STAMP + "\n")
        self.assertFalse(self.guard_log.exists(), "the check ran after a failed pull")
        self.assertFalse((self.tree / REPORT).exists())

    def test_a_pull_past_its_timeout_reports_a_signal(self):
        start = time.monotonic()
        r = self.run_pull(FAKE_PULL_SLEEP="60", EXCHANGE_PULL_TIMEOUT="1")
        self.assertLess(time.monotonic() - start, 30)
        text = self.assertFailedRun(r, "pull")
        self.assertRegex(text, r"(?m)^- result: signal SIG[A-Z]+\b.*timeout")
        self.assertEqual(self.stamp(), STAMP + "\n")
        self.assertFalse(self.guard_log.exists())

    def test_the_pull_command_gets_no_argument(self):
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(self.pull_log.read_text(), "pull\t0\n")


class TestCleanPull(PullBase):
    def test_two_new_files_give_two_pointers_once(self):
        a = self.peer_writes(REPORT, f"# Weekly\n{CONTENT_MARK}\n")
        b = self.peer_writes(GATE, "Merge it?\n")
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        want = {(str(self.tree / REPORT), sha256(a)), (str(self.tree / GATE), sha256(b))}
        self.assertEqual(self.pointed_at(), want)
        self.assertEqual(self.alarms(), [])
        for name in self.pointers():
            text = (self.inbox / name).read_text()
            self.assertNotIn(CONTENT_MARK, text)
            self.assertNotIn("# Weekly", text)
            self.assertIn(POINTER_LINE, text)
            self.assertRegex(text, r"(?m)^- size: \d+ bytes$")
            self.assertRegex(text, r"(?m)^- run: \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
            sha = re.search(r"^- sha256: (\w+)$", text, re.M)[1]
            self.assertTrue(name.endswith(f"-{sha[:12]}.md"), name)

        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.pointers()), 2, "a second run with nothing new pointed again")

        b = self.peer_writes(GATE, "Merge it now?\n")
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.pointers()), 3)
        self.assertIn((str(self.tree / GATE), sha256(b)), self.pointed_at())

    def test_two_files_with_the_same_content_get_two_pointers(self):
        self.peer_writes(REPORT, "same\n")
        self.peer_writes(GATE, "same\n")
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(len(self.pointers()), 2)
        self.assertEqual({path for path, _ in self.pointed_at()},
                         {str(self.tree / REPORT), str(self.tree / GATE)})

    def test_the_delivered_record_is_kept_in_the_state_folder(self):
        self.peer_writes(REPORT)
        self.assertEqual(self.run_pull().returncode, 0)
        record = json.loads((self.state / "delivered.json").read_text())
        self.assertEqual([(e["path"], e["copy"], e["pointer"]) for e in record],
                         [(str(self.tree / REPORT), str(self.copies()[0]), self.pointers()[0])])

    def test_a_pointer_is_never_left_as_a_temporary_file(self):
        self.peer_writes(REPORT)
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual([n for n in os.listdir(self.inbox) if n.startswith(".")], [])
        self.assertEqual([n for n in os.listdir(self.tree) if n.startswith(".last-transfer.")],
                         [])


class TestCheckedCopy(PullBase):
    """A pointer names a copy in <state>/taken/, made from the bytes the check passed."""

    def test_a_copy_holds_the_checked_bytes_read_only(self):
        a = self.peer_writes(REPORT, f"# Weekly\n{CONTENT_MARK}\n")
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        [name] = self.pointers()
        fields = self.pointer_fields(name)
        copy = Path(fields["copy"])
        self.assertEqual(copy, self.state / "taken" / f"{sha256(a)[:12]}-{Path(REPORT).name}")
        self.assertEqual(copy.read_bytes(), a.read_bytes())
        self.assertEqual(fields["sha256"], sha256(a))
        self.assertEqual(fields["source"], str(self.tree / REPORT))
        self.assertEqual(stat.S_IMODE(copy.stat().st_mode), 0o444)
        self.assertEqual(stat.S_IMODE((self.state / "taken").stat().st_mode), 0o700)
        self.assertEqual([n for n in os.listdir(self.state / "taken") if n.startswith(".")], [])

    def test_a_file_changed_after_delivery_keeps_its_checked_copy(self):
        self.peer_writes(REPORT, "# Weekly\nchecked\n")
        self.assertEqual(self.run_pull().returncode, 0)
        [copy] = self.copies()
        checked = copy.read_bytes()
        self.peer_writes(REPORT, f"# Weekly\nthe {TERM} plan\n")  # the next pull holds it
        r = self.run_pull()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(len(self.pointers()), 1, "a held file got a pointer")
        self.assertEqual(self.copies(), [copy])
        self.assertEqual(copy.read_bytes(), checked)
        self.assertEqual(copy.read_bytes(), b"# Weekly\nchecked\n")
        self.assertIn(TERM, (self.tree / REPORT).read_text())
        self.assertEqual(os.listdir(self.state / "taken"), [copy.name])

    def test_the_same_name_and_sha_share_one_copy(self):
        self.peer_writes("to-hl/artifacts/alpha/2026.12.01 a Same.md", "same\n")
        self.peer_writes("to-hl/artifacts/beta/2026.12.01 a Same.md", "same\n")
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(len(self.pointers()), 2)
        self.assertEqual(len(set(self.copies())), 1)
        self.assertEqual(len(os.listdir(self.state / "taken")), 1)

    def test_a_copy_with_other_bytes_is_never_overwritten(self):
        a = self.peer_writes(REPORT, "# Weekly\n")
        taken = self.state / "taken"
        taken.mkdir(mode=0o700)
        squatter = taken / f"{sha256(a)[:12]}-{Path(REPORT).name}"
        squatter.write_text("other bytes\n")
        text = self.assertFailedRun(self.run_pull(), "deliver")
        self.assertNotIn(str(self.tree), text)
        self.assertEqual(squatter.read_text(), "other bytes\n")

    def test_a_state_folder_inside_the_tree_is_refused(self):
        inside = self.tree / "hub-state"
        inside.mkdir()
        r = self.run_pull(EXCHANGE_PULL_STATE=str(inside))
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertFalse(self.pull_log.exists())


class TestCopyIntegrity(PullBase):
    """A source that changes while it is copied gets no pointer, and the run alarms."""

    def run_in_process(self, tool, read_chunk) -> int:
        env = {**self.env, "FAKE_PULL_MTIME": str(self.mtime)}
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(tool, "read_chunk", read_chunk), \
                mock.patch.object(tool, "become_subreaper", lambda: False), \
                contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            return tool.main()

    def test_a_source_written_during_its_copy_gets_no_pointer(self):
        self.peer_writes(REPORT, "# Weekly\n")
        tool = load_tool()
        target = self.tree / REPORT

        written = []

        def read_chunk(fd):
            chunk = tool.os.read(fd, tool.CHUNK)
            if chunk and not written:
                with open(target, "a") as fh:
                    fh.write("appended mid-copy\n")
                written.append(True)
            return chunk

        rc = self.run_in_process(tool, read_chunk)
        self.assertEqual(rc, 1)
        self.assertEqual(self.pointers(), [])
        self.assertEqual(len(self.alarms()), 1)
        text = (self.inbox / self.alarms()[0]).read_text()
        self.assertRegex(text, r"(?m)^- step: deliver$")
        self.assertEqual([n for n in os.listdir(self.state / "taken")], [])

    def test_bytes_that_do_not_hash_to_the_record_get_no_pointer(self):
        self.peer_writes(REPORT, "# Weekly\n")
        tool = load_tool()

        def read_chunk(fd):
            chunk = tool.os.read(fd, tool.CHUNK)
            return chunk[:-1] + b"X" if chunk else chunk

        rc = self.run_in_process(tool, read_chunk)
        self.assertEqual(rc, 1)
        self.assertEqual(self.pointers(), [])
        text = (self.inbox / self.alarms()[0]).read_text()
        self.assertRegex(text, r"(?m)^- step: deliver$")
        self.assertEqual([n for n in os.listdir(self.state / "taken")], [])


class TestLeftoverProcess(PullBase):
    """What the pull command leaves running is killed, and the pull step fails."""

    def child(self, pidfile: Path) -> int:
        pid = int(pidfile.read_text())
        self.addCleanup(self._kill, pid)
        return pid

    @staticmethod
    def _kill(pid: int) -> None:
        with contextlib.suppress(ProcessLookupError):
            os.kill(pid, signal.SIGKILL)

    def assertGone(self, pid: int) -> None:
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            with contextlib.suppress(OSError):  # dead but not yet reaped by its new parent
                if Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] == "Z":
                    return
            time.sleep(0.05)
        self.fail(f"the child {pid} is still running")

    def check_left(self, mode: str, want: str) -> None:
        self.peer_writes(REPORT)
        pidfile = self.tmp / "child.pid"
        r = self.run_pull(FAKE_PULL_LEAVE=mode, FAKE_PULL_CHILD_PID=str(pidfile))
        pid = self.child(pidfile)
        text = self.assertFailedRun(r, "pull")
        self.assertRegex(text, rf"(?m)^- result: exit 0; {want}$")
        self.assertEqual(self.stamp(), STAMP + "\n")
        self.assertFalse(self.guard_log.exists(), "the check ran after a pull that left a child")
        self.assertGone(pid)

    def test_a_child_left_in_the_group_fails_the_pull_and_is_killed(self):
        self.check_left("group", "1 process left running")

    @unittest.skipUnless(sys.platform.startswith("linux"), "needs a child subreaper")
    def test_a_child_that_left_its_session_fails_the_pull_and_is_killed(self):
        self.check_left("session", "1 process left running, 1 outside its process group")


class TestStampBeforeCheck(PullBase):
    def test_a_file_newer_than_the_old_stamp_passes(self):
        self.peer_writes(REPORT, "# Weekly\n")
        old = datetime.fromisoformat(STAMP.replace("Z", "+00:00")).timestamp()
        self.assertGreater(self.mtime, old)
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.pointers()), 1)
        self.assertNotEqual(self.stamp(), STAMP + "\n")
        self.assertRegex(self.stamp(), r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|\+00:00)\n$")


class TestLock(PullBase):
    def test_a_run_that_finds_the_lock_held_does_nothing(self):
        self.peer_writes(REPORT)
        with open(self.state / "exchange-pull.lock", "a") as fh:
            fcntl.flock(fh, fcntl.LOCK_EX)
            r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(r.stderr.splitlines()), 1, r.stderr)
        self.assertEqual(os.listdir(self.inbox), [])
        self.assertEqual(self.stamp(), STAMP + "\n")
        self.assertFalse(self.pull_log.exists())
        self.assertFalse((self.state / "delivered.json").exists())

    def test_a_record_written_while_the_lock_was_held_counts(self):
        # The lock never waits, so this proves only that each run reads the record afresh.
        p = self.peer_writes(REPORT)
        with open(self.state / "exchange-pull.lock", "a") as fh:
            fcntl.flock(fh, fcntl.LOCK_EX)
            self.assertEqual(self.run_pull().returncode, 0)
            (self.state / "delivered.json").write_text(json.dumps(
                [{"path": str(self.tree / REPORT), "sha256": sha256(p),
                  "copy": str(self.state / "taken" / "x"), "pointer": "x.md"}]))
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(self.pointers(), [])


class TestAlarmBudget(PullBase):
    def episode(self) -> dict:
        return json.loads((self.state / "alarm-episode.json").read_text())

    def test_one_alarm_per_episode_a_new_one_on_change_and_a_cleared_notice(self):
        for _ in range(3):
            self.assertEqual(self.run_pull(FAKE_PULL_EXIT="23").returncode, 1)
        self.assertEqual(len(self.alarms()), 1)

        self.peer_writes(BAD_NAME)
        self.assertEqual(self.run_pull().returncode, 1)
        self.assertEqual(len(self.alarms()), 2)
        self.assertEqual(self.inbox_names(CLEARED_RE), [])

        shutil.rmtree(self.src)
        self.src.mkdir()
        (self.tree / BAD_NAME).unlink()
        self.peer_writes(REPORT)
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.inbox_names(CLEARED_RE)), 1)
        self.assertEqual(len(self.pointers()), 1)
        self.assertFalse((self.state / "alarm-episode.json").exists())

        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(len(self.inbox_names(CLEARED_RE)), 1, "cleared twice")

    def test_a_reminder_after_six_hours(self):
        self.assertEqual(self.run_pull(FAKE_PULL_EXIT="23").returncode, 1)
        ep = self.episode()
        ep["last_alarm"] -= 6 * 3600 + 1
        (self.state / "alarm-episode.json").write_text(json.dumps(ep))
        self.assertEqual(self.run_pull(FAKE_PULL_EXIT="23").returncode, 1)
        self.assertEqual(len(self.alarms()), 2)
        self.assertEqual(self.run_pull(FAKE_PULL_EXIT="23").returncode, 1)
        self.assertEqual(len(self.alarms()), 2)

    def test_a_changed_exit_alarms_again(self):
        self.assertEqual(self.run_pull(FAKE_PULL_EXIT="23").returncode, 1)
        self.assertEqual(self.run_pull(FAKE_PULL_EXIT="12").returncode, 1)
        self.assertEqual(len(self.alarms()), 2)

    @unittest.skipIf(os.geteuid() == 0, "root writes into a read-only folder")
    def test_an_alarm_that_cannot_be_written_exits_3(self):
        os.chmod(self.inbox, 0o555)
        r = self.run_pull(FAKE_PULL_EXIT="23")
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        self.assertEqual(len(r.stderr.strip().splitlines()), 1, r.stderr)
        os.chmod(self.inbox, 0o755)
        self.assertEqual(os.listdir(self.inbox), [])
        r = self.run_pull(FAKE_PULL_EXIT="23")  # the alarm is still owed
        self.assertEqual(r.returncode, 1)
        self.assertEqual(len(self.alarms()), 1)


class TestConfig(PullBase):
    def assertRefused(self, r):
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertIn("exchange-pull: ", r.stderr)  # Python also exits 2 for a missing script
        self.assertEqual(self.pointers(), [])
        self.assertFalse(self.pull_log.exists(), "the pull ran on a refused config")
        self.assertEqual(self.stamp(), STAMP + "\n")

    def test_each_unset_setting_is_refused(self):
        for name in SETTINGS:
            with self.subTest(name=name):
                self.assertRefused(self.run_pull(**{name: None}))

    def test_an_empty_setting_is_refused(self):
        self.assertRefused(self.run_pull(EXCHANGE_PULL_TREE=""))

    def test_a_relative_path_is_refused_and_alarms(self):
        self.assertRefused(self.run_pull(EXCHANGE_PULL_TREE=PEER))
        self.assertEqual(len(self.alarms()), 1)
        text = (self.inbox / self.alarms()[0]).read_text()
        self.assertRegex(text, r"(?m)^- step: config$")
        self.assertIn("EXCHANGE_PULL_TREE", text)

    def test_a_tilde_path_is_refused(self):
        self.assertRefused(self.run_pull(EXCHANGE_PULL_STATE="~/state"))

    def test_a_symlinked_inbox_is_refused_and_not_written(self):
        link = self.tmp / "inbox-link"
        link.symlink_to(self.inbox)
        self.assertRefused(self.run_pull(EXCHANGE_PULL_INBOX=str(link)))
        self.assertEqual(os.listdir(self.inbox), [])

    def test_a_link_on_the_way_is_refused(self):
        link = self.tmp / "via"
        link.symlink_to(self.tmp)
        self.assertRefused(self.run_pull(EXCHANGE_PULL_TREE=str(link / PEER)))

    def test_a_dotdot_path_is_refused(self):
        self.assertRefused(self.run_pull(EXCHANGE_PULL_TREE=str(self.tmp / "src" / ".." / PEER)))

    def test_a_non_executable_cmd_is_refused(self):
        os.chmod(self.pull_cmd, 0o644)
        self.assertRefused(self.run_pull())

    def test_a_folder_as_cmd_is_refused(self):
        self.assertRefused(self.run_pull(EXCHANGE_PULL_CMD=str(self.tmp)))

    def test_a_missing_tree_is_refused(self):
        self.assertRefused(self.run_pull(EXCHANGE_PULL_TREE=str(self.tmp / "nowhere")))

    def test_a_bad_peer_or_timeout_is_refused(self):
        for env in ({"EXCHANGE_PULL_PEER": "../x"}, {"EXCHANGE_PULL_PEER": "hl"},
                    {"EXCHANGE_PULL_TIMEOUT": "0"}, {"EXCHANGE_PULL_TIMEOUT": "ten"},
                    {"EXCHANGE_PULL_TIMEOUT": "nan"}):
            with self.subTest(env=env):
                self.assertRefused(self.run_pull(**env))

    def test_a_refusal_alarms_once_per_episode(self):
        for _ in range(3):
            self.assertRefused(self.run_pull(EXCHANGE_PULL_TREE=PEER))
        self.assertEqual(len(self.alarms()), 1)

    def test_a_refusal_without_a_usable_state_alarms_once_in_six_hours(self):
        for _ in range(3):
            self.assertRefused(self.run_pull(EXCHANGE_PULL_STATE="state"))
        self.assertEqual(len(self.alarms()), 1)

class TestRunStatus(PullBase):
    """`last-run.json` in the state folder, the relay watch's view of each run."""

    def status(self) -> dict:
        return json.loads((self.state / "last-run.json").read_text())

    def assertRecent(self, at: str):
        when = datetime.fromisoformat(at.replace("Z", "+00:00"))
        self.assertIsNotNone(when.tzinfo)
        self.assertLess(abs(time.time() - when.timestamp()), 120)

    def test_a_failed_pull_writes_ok_false_and_the_step(self):
        r = self.run_pull(FAKE_PULL_EXIT="23")
        self.assertEqual(r.returncode, 1)
        st = self.status()
        self.assertEqual(set(st), {"at", "ok", "step", "exit"})
        self.assertEqual((st["ok"], st["step"], st["exit"]), (False, "pull", 1))
        self.assertRecent(st["at"])

    def test_a_failed_check_names_the_check(self):
        self.peer_writes(BAD_NAME)
        self.assertEqual(self.run_pull().returncode, 1)
        self.assertEqual((self.status()["ok"], self.status()["step"]), (False, "check"))

    def test_a_clean_pull_writes_ok_true(self):
        self.run_pull(FAKE_PULL_EXIT="23")
        self.peer_writes(REPORT)
        self.assertEqual(self.run_pull().returncode, 0)
        st = self.status()
        self.assertEqual((st["ok"], st["step"], st["exit"]), (True, None, 0))
        self.assertRecent(st["at"])

    def test_a_run_that_finds_the_lock_held_leaves_it_alone(self):
        self.assertEqual(self.run_pull(FAKE_PULL_EXIT="23").returncode, 1)
        before = (self.state / "last-run.json").read_bytes()
        with open(self.state / "exchange-pull.lock", "a") as fh:
            fcntl.flock(fh, fcntl.LOCK_EX)
            self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual((self.state / "last-run.json").read_bytes(), before)

    def test_a_run_refused_before_the_lock_writes_none(self):
        self.assertEqual(self.run_pull(EXCHANGE_PULL_TREE="relative").returncode, 2)
        self.assertEqual(len(self.alarms()), 1)  # the refusal ran, under the lock for its budget
        self.assertFalse((self.state / "last-run.json").exists())


REINIT_RE = re.compile(r"(?m)^- re-init owed: (.+)$")


class ReinitBase(PullBase):
    """Fixture for the re-init owed line: a peer tree whose AGENTS.md can be swapped."""

    def setUp(self):
        super().setUp()
        self.agents = self.tree / "AGENTS.md"
        self.current = self.agents.read_text()
        self.peer_writes(REPORT, "# Weekly\n")

    def put_agents(self, text: str) -> None:
        os.chmod(self.agents, 0o644)
        self.agents.write_text(text)
        os.chmod(self.agents, 0o444)
        os.utime(self.agents, (OLD, OLD))

    def older_template_text(self) -> str:
        """AGENTS.md as exchange-init rendered it from an older template: one line fewer."""
        sys.dont_write_bytecode = True
        sys.path.insert(0, str(BIN))
        try:
            import exchangelib as xl
        finally:
            sys.path.remove(str(BIN))
        lines = xl.TEMPLATE.read_text().splitlines(keepends=True)
        old = self.tmp / "AGENTS.md.tmpl.old"
        old.write_text("".join(lines[:-1]))
        with mock.patch.object(xl, "TEMPLATE", old):
            text = xl.render_agents("hl", PEER)
        self.assertNotEqual(text, self.current)
        return text

    def reinit_line(self, text: str) -> str:
        m = REINIT_RE.search(text)
        self.assertIsNotNone(m, text)
        return m[1]

    def defect_lines(self) -> list[str]:
        log = (self.state / "exchange-pull.log").read_text()
        return [ln for ln in log.splitlines() if ln.startswith("rule ")]

    def run_printed_command(self, line: str) -> None:
        """Run the line's command exactly as shlex reads it; the tree's AGENTS.md is current."""
        cmd = shlex.split(line.split("on HL run: ", 1)[1])
        self.assertEqual(Path(cmd[0]).name, "exchange-init")
        self.assertEqual(cmd[1], str(self.tree))
        planes = self.home / ".config/factory/planes"
        r = subprocess.run([sys.executable, *cmd, "--planes", str(planes)],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.agents.read_text(), self.current)


class TestReinitOwed(ReinitBase):
    """A check whose only defect is rule 8 on the tree's own AGENTS.md names the re-init that
    clears it. The run still fails, alarms within the budget and delivers nothing."""

    def test_an_older_template_names_the_reinit_and_delivers_nothing(self):
        old = self.older_template_text()
        self.put_agents(old)
        text = self.assertFailedRun(self.run_pull(), "check")
        self.assertRegex(text, r"(?m)^- result: exit 1$")
        self.assertRegex(text, r"(?m)^- defect lines: 1$")
        line = self.reinit_line(text)
        self.assertIn("this tree's AGENTS.md differs from the current template", line)
        self.assertIn(f"--side hl --peer {PEER}", line)
        self.assertIn("Nothing from this run was delivered.", text)
        self.assertEqual(self.agents.read_text(), old, "the pull re-ran exchange-init itself")

    def test_the_named_command_clears_it(self):
        self.put_agents(self.older_template_text())
        text = self.assertFailedRun(self.run_pull(), "check")
        self.run_printed_command(self.reinit_line(text))
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.pointers()), 1)
        self.assertEqual(len(self.inbox_names(CLEARED_RE)), 1)

    def test_a_hand_edited_agents_md_gets_the_line_and_no_template_claim(self):
        lines = self.current.splitlines(keepends=True)
        lines[0] = lines[0].rstrip("\n") + " (edited)\n"
        self.put_agents("".join(lines))
        line = self.reinit_line(self.assertFailedRun(self.run_pull(), "check"))
        self.assertIn("differs from the current template", line)
        self.assertNotRegex(line.lower(), r"template (has )?changed|changed template|"
                                          r"new template|older template|merge")

    def test_the_budget_and_the_episode_key_are_unchanged(self):
        self.put_agents(self.older_template_text())
        for _ in range(3):
            self.assertEqual(self.run_pull().returncode, 1)
        self.assertEqual(len(self.alarms()), 1)
        ep = json.loads((self.state / "alarm-episode.json").read_text())
        self.assertEqual(ep["key"], ["check", "exit 1"])

    def assertNoReinit(self, r, step: str = "check") -> None:
        text = self.assertFailedRun(r, step)
        self.assertIsNone(REINIT_RE.search(text), text)
        self.assertNotIn("re-init", text)

    def test_an_older_template_and_another_defect_get_no_line(self):
        self.put_agents(self.older_template_text())
        self.peer_writes(BAD_NAME, "# Notes\n")
        self.assertNoReinit(self.run_pull())
        lines = self.defect_lines()
        self.assertEqual(len(lines), 2, lines)
        self.assertTrue(any(ln.startswith("rule 8: AGENTS.md: ") for ln in lines), lines)

    def test_a_linked_agents_md_gets_no_line(self):
        good = self.tmp / "agents-elsewhere.md"
        good.write_text(self.current)
        for target in (good, self.tmp / "missing.md"):
            with self.subTest(target=target.name):
                with contextlib.suppress(FileNotFoundError):
                    (self.state / "exchange-pull.log").unlink()
                with contextlib.suppress(FileNotFoundError):
                    (self.state / "alarm-episode.json").unlink()
                for name in self.alarms():
                    (self.inbox / name).unlink()
                if not self.agents.is_symlink():
                    os.chmod(self.agents, 0o644)
                self.agents.unlink()
                os.symlink(target, self.agents)
                self.assertNoReinit(self.run_pull())
                self.assertIn("rule 1: AGENTS.md: missing; run exchange-init to write it",
                              self.defect_lines())

    def test_a_missing_agents_md_gets_no_line(self):
        os.chmod(self.agents, 0o644)
        self.agents.unlink()
        self.assertNoReinit(self.run_pull())

    def test_rule_8_on_another_path_gets_no_line(self):
        item = "to-hl/data/beta/2026.12.01 b Results"
        self.peer_writes(f"{item}/AGENTS.md")
        self.peer_writes(f"{item}/MANIFEST.sha256",
                         hashlib.sha256(b"content\n").hexdigest() + "  AGENTS.md\n")
        self.assertNoReinit(self.run_pull())
        self.assertEqual([ln.split(": ")[0:2] for ln in self.defect_lines()],
                         [["rule 8", f"{item}/AGENTS.md"]])

    def test_a_term_that_masks_the_line_gets_no_line(self):
        # The lint withholds a term in the message too, so the line no longer is the whole key:
        # the pull names no command it cannot be sure of.
        self.put_agents(self.older_template_text())
        self.assertNoReinit(self.run_pull(FAKE_PRE_PUSH_TERM="only the tool"))
        [line] = self.defect_lines()
        self.assertTrue(line.startswith("rule 8: AGENTS.md: ") and "[withheld]" in line, line)

    def test_a_failed_pull_gets_no_line(self):
        self.put_agents(self.older_template_text())
        self.assertNoReinit(self.run_pull(FAKE_PULL_EXIT="23"), "pull")

    def test_a_clean_tree_passes_and_writes_no_alarm(self):
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.alarms(), [])
        self.assertEqual(len(self.pointers()), 1)


REINIT_FALLBACK = (f"on HL run exchange-init with --side hl --peer {PEER} on the tree set in "
                   "EXCHANGE_PULL_TREE")


class TestReinitTreePathPrintedAsIs(ReinitBase):
    """A tree path shlex can quote but that escape_path leaves alone: the printed command,
    pasted as is, names the real tree and clears the alarm."""

    tree_name = f"{PEER} tree 'q\""

    def test_the_printed_command_round_trips_to_the_real_tree(self):
        self.put_agents(self.older_template_text())
        line = self.reinit_line(self.assertFailedRun(self.run_pull(), "check"))
        self.assertNotIn(REINIT_FALLBACK, line)
        self.run_printed_command(line)
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.inbox_names(CLEARED_RE)), 1)


class UnprintableTreeCases:
    """Mixed into a ReinitBase whose tree path escape_path would change: the line names the
    cause and exchange-init, but gives no command, since a printed one would name some other
    path."""

    def test_the_line_gives_no_command_and_names_the_setting(self):
        self.put_agents(self.older_template_text())
        line = self.reinit_line(self.assertFailedRun(self.run_pull(), "check"))
        self.assertIn("this tree's AGENTS.md differs from the current template", line)
        self.assertIn("exchange-init restores it", line)
        self.assertIn(REINIT_FALLBACK, line)
        self.assertNotIn("on HL run:", line)
        self.assertNotIn(str(INIT), line)
        self.assertNotIn(self.tmp.name, line)


class TestReinitTreeWithBackslash(UnprintableTreeCases, ReinitBase):
    tree_name = f"{PEER}\\tree"


class TestReinitTreeWithNewline(UnprintableTreeCases, ReinitBase):
    tree_name = f"{PEER}\ntree"



HEARTBEAT ="to-hl/gates/beta/2026.12.01 a Peer Health.json"  # a name rule 4 accepts
FAKE_PAGE = HERE / "fixtures" / "fake-page"
HB_RE = re.compile(rf"^\d{{4}}-\d{{2}}-\d{{2}}-\d{{4}}-from-exchange-pull-{PEER}"
                   r"-heartbeat(-\d+)?\.md$")
HB_CLEARED_RE = re.compile(rf"^\d{{4}}-\d{{2}}-\d{{2}}-\d{{4}}-from-exchange-pull-{PEER}"
                           r"-heartbeat-cleared(-\d+)?\.md$")


def iso(t: float) -> str:
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class HeartbeatBase(PullBase):
    def setUp(self):
        super().setUp()
        self.page_cmd = self.tmp / "tools" / "page"
        shutil.copyfile(FAKE_PAGE, self.page_cmd)
        os.chmod(self.page_cmd, 0o755)
        self.page_log = self.tmp / "page.log"
        self.env.update(EXCHANGE_PULL_HEARTBEAT=HEARTBEAT,
                        EXCHANGE_PULL_PAGE_CMD=str(self.page_cmd),
                        FAKE_PAGE_LOG=str(self.page_log))

    def beat(self, age: float = 60, **fields):
        body = {"source": "peer-probe", "at": iso(time.time() - age), "host": "peer-a"}
        body.update(fields)
        self.peer_writes(HEARTBEAT, json.dumps({k: v for k, v in body.items() if v is not None}))

    def pages(self) -> list[str]:
        if not self.page_log.exists():
            return []
        out = []
        for line in self.page_log.read_text().splitlines():
            argc, msg = line.split("\t", 1)
            self.assertEqual(argc, "1", "the page command takes one argument")
            out.append(msg)
        return out

    def hb_state(self) -> dict:
        return json.loads((self.state / "heartbeat.json").read_text())

    def set_hb_state(self, **fields):
        (self.state / "heartbeat.json").write_text(json.dumps(fields))


class TestHeartbeat(HeartbeatBase):
    def test_a_fresh_heartbeat_pages_nothing_and_gets_no_pointer(self):
        self.beat(age=60)
        self.peer_writes(REPORT)
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.pages(), [])
        self.assertEqual(self.inbox_names(HB_RE), [])
        self.assertEqual({p for p, _ in self.pointed_at()}, {str(self.tree / REPORT)})
        self.assertEqual(self.hb_state()["last_read"], "good")
        self.assertEqual(self.hb_state()["last_sha256"], sha256(self.tree / HEARTBEAT))
        self.assertFalse((self.state / "taken").exists() and any(
            "Peer Health" in n for n in os.listdir(self.state / "taken")))

    def test_a_stale_heartbeat_pages_once_per_episode(self):
        self.beat(age=31 * 60)
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        pages = self.pages()
        self.assertEqual(len(pages), 1)
        self.assertIn(PEER, pages[0])
        self.assertIn("stale", pages[0])
        self.assertRegex(pages[0], r"\b3[01] min\b")
        self.assertEqual(len(self.inbox_names(HB_RE)), 1)
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(len(self.pages()), 1)
        self.assertEqual(len(self.inbox_names(HB_RE)), 1)

    def test_a_reminder_every_six_hours(self):
        self.beat(age=31 * 60)
        self.assertEqual(self.run_pull().returncode, 0)
        st = self.hb_state()
        st["episode"]["last_page"] -= 6 * 3600 + 1
        (self.state / "heartbeat.json").write_text(json.dumps(st))
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(len(self.pages()), 2)

    def test_missing_pages_with_its_cause(self):
        self.peer_writes(REPORT)
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(len(self.pages()), 1)
        self.assertIn("missing", self.pages()[0])
        self.assertEqual(self.hb_state()["last_read"], "missing")

    def test_malformed_pages_with_its_cause(self):
        cases = {"an extra key": {"extra": "x"},
                 "a missing key": {"host": None},
                 "a non-string": {"source": 7},
                 "an at with no zone": {"at": "2026-12-01T00:00:00"},
                 "an at in the future": {"at": iso(time.time() + 6 * 60)},
                 "a bad at": {"at": "yesterday"}}
        for why, fields in cases.items():
            with self.subTest(why=why):
                self.page_log.unlink(missing_ok=True)
                (self.state / "heartbeat.json").unlink(missing_ok=True)
                self.beat(**fields)
                self.assertEqual(self.run_pull().returncode, 0)
                self.assertEqual(len(self.pages()), 1)
                self.assertIn("malformed", self.pages()[0])

    def test_bad_json_and_a_big_file_are_malformed(self):
        for text in ("{not json", json.dumps({"source": "x" * 5000, "at": iso(time.time()),
                                              "host": "h"})):
            with self.subTest(text=text[:10]):
                self.page_log.unlink(missing_ok=True)
                (self.state / "heartbeat.json").unlink(missing_ok=True)
                self.peer_writes(HEARTBEAT, text)
                self.assertEqual(self.run_pull().returncode, 0)
                self.assertIn("malformed", self.pages()[0])

    def test_a_held_heartbeat_is_not_read(self):
        before = time.time() - 10 * 60
        self.set_hb_state(last_at=before, last_read="good", episode=None)
        self.beat(age=60, source=f"probe {TERM}")
        r = self.run_pull()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(self.hb_state()["last_at"], before)
        self.assertEqual(self.hb_state()["last_read"], "good")
        self.assertEqual(self.pages(), [])

    def test_a_failed_pull_still_evaluates(self):
        self.set_hb_state(last_at=time.time() - 40 * 60, last_read="good", episode=None)
        r = self.run_pull(FAKE_PULL_EXIT="23")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(len(self.pages()), 1)
        self.assertIn("stale", self.pages()[0])
        self.assertRegex(self.pages()[0], r"\b(39|40) min\b")
        self.assertEqual(len(self.inbox_names(HB_RE)), 1)
        self.assertEqual(len(self.alarms()), 1)

    def test_fresh_after_stale_clears(self):
        self.beat(age=31 * 60)
        self.assertEqual(self.run_pull().returncode, 0)
        self.beat(age=60)
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        pages = self.pages()
        self.assertEqual(len(pages), 2)
        self.assertIn("cleared", pages[1])
        self.assertEqual(len(self.inbox_names(HB_CLEARED_RE)), 1)
        self.assertIsNone(self.hb_state()["episode"])
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(len(self.pages()), 2)

    def test_a_failing_page_command_alarms(self):
        self.beat(age=31 * 60)
        r = self.run_pull(FAKE_PAGE_EXIT="5")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(len(self.alarms()), 1)
        text = (self.inbox / self.alarms()[0]).read_text()
        self.assertRegex(text, r"(?m)^- step: page$")
        self.assertRegex(text, r"(?m)^- result: exit 5$")
        # Still owed: the next run pages again.
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(len(self.pages()), 2)

    def test_no_heartbeat_setting_means_no_check(self):
        self.peer_writes(REPORT)
        r = self.run_pull(EXCHANGE_PULL_HEARTBEAT=None)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.pages(), [])
        self.assertFalse((self.state / "heartbeat.json").exists())


class TestHeartbeatReadRace(HeartbeatBase):
    """The heartbeat bytes count only when the file is the one the check passed both before
    and after the read."""

    def test_a_heartbeat_rewritten_during_its_read_is_malformed(self):
        self.beat(age=31 * 60)
        self.assertEqual(self.run_pull().returncode, 0)  # a stale episode, paged once
        self.assertEqual(len(self.pages()), 1)
        before = self.hb_state()
        self.assertIsNotNone(before["episode"])
        fresh = json.dumps({"source": "peer-probe", "at": iso(time.time() - 60),
                            "host": "peer-a"})
        self.assertEqual(len(fresh), (self.tree / HEARTBEAT).stat().st_size)  # same size
        tool = load_tool()
        env = {**self.env, "FAKE_PULL_MTIME": str(self.mtime)}
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(tool, "become_subreaper", lambda: False), \
                rewritten_during_read(self.tree / HEARTBEAT, fresh) as done, \
                contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            rc = tool.main()
        self.assertEqual(done, [True], "the rewrite never ran")
        self.assertEqual(rc, 0)
        after = self.hb_state()
        self.assertEqual(after["last_read"], "malformed")
        self.assertIsNone(after["last_sha256"])  # its bytes were not judged
        self.assertEqual(after["last_at"], before["last_at"])
        self.assertIsNotNone(after["episode"])
        self.assertEqual(self.inbox_names(HB_CLEARED_RE), [])
        self.assertFalse(any("cleared" in p for p in self.pages()))


ALERT ="to-hl/artifacts/alpha/2026.12.01 a Alert Disk Full.md"
ALERT_TWO = "to-hl/artifacts/beta/2026.12.01 b Queue Page Notice.txt"
ALERT_GLOB = "* Alert *.md:* Page Notice.txt"  # two made-up name forms


class TestAlertPage(HeartbeatBase):
    """EXCHANGE_PULL_ALERT_GLOB: a file taken in whose name matches pages once."""

    def setUp(self):
        super().setUp()
        del self.env["EXCHANGE_PULL_HEARTBEAT"]
        self.env["EXCHANGE_PULL_ALERT_GLOB"] = ALERT_GLOB

    def record(self) -> list[dict]:
        return json.loads((self.state / "delivered.json").read_text())

    def test_an_alert_file_pages_once_per_sha(self):
        self.peer_writes(ALERT, "disk is full\n")
        self.peer_writes(REPORT)
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        copy = self.state / "taken" / f"{sha256(self.tree / ALERT)[:12]}-{Path(ALERT).name}"
        self.assertEqual(self.pages(), [f"exchange alert from {PEER}: "
                                        f"{Path(ALERT).name} ({copy})"])
        self.assertNotIn(str(self.tree), self.pages()[0])
        self.assertEqual(len(self.pointers()), 2)
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(len(self.pages()), 1)
        self.peer_writes(ALERT, "disk is full again\n")
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(len(self.pages()), 2)
        self.assertEqual(len(self.pointers()), 3)

    def test_the_page_holds_nothing_from_the_content(self):
        self.peer_writes(ALERT, f"{CONTENT_MARK}\n")
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertNotIn(CONTENT_MARK, self.pages()[0])

    def test_a_held_alert_file_is_never_paged_and_the_run_alarms(self):
        self.peer_writes(ALERT, f"the {TERM} disk is full\n")
        r = self.run_pull()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(self.pages(), [])
        self.assertEqual(self.pointers(), [])
        self.assertEqual(len(self.alarms()), 1)
        text = (self.inbox / self.alarms()[0]).read_text()
        self.assertRegex(text, r"(?m)^- step: check$")

    def test_either_of_two_name_forms_pages(self):
        self.peer_writes(ALERT)
        self.peer_writes(ALERT_TWO)
        self.peer_writes(REPORT)
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(sorted(self.pages()), sorted(
            f"exchange alert from {PEER}: {Path(rel).name} "
            f"({self.state / 'taken' / (sha256(self.tree / rel)[:12] + '-' + Path(rel).name)})"
            for rel in (ALERT, ALERT_TWO)))

    def test_no_pattern_means_a_pointer_only(self):
        self.peer_writes(ALERT)
        r = self.run_pull(EXCHANGE_PULL_ALERT_GLOB=None)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.pages(), [])
        self.assertEqual(len(self.pointers()), 1)

    def test_a_failed_page_alarms_keeps_the_pointer_and_retries(self):
        self.peer_writes(ALERT)
        r = self.run_pull(FAKE_PAGE_EXIT="1")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(len(self.pages()), 1)
        self.assertEqual(len(self.pointers()), 1)
        self.assertEqual(len(self.alarms()), 1)
        status = json.loads((self.state / "last-run.json").read_text())
        self.assertFalse(status["ok"])
        r = self.run_pull()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.pages()), 2)
        self.assertEqual(len(self.pointers()), 1, "the retry wrote a second pointer")
        self.assertEqual(self.run_pull().returncode, 0)
        self.assertEqual(len(self.pages()), 2)

    def test_a_bad_glob_is_refused(self):
        for env in ({"EXCHANGE_PULL_PAGE_CMD": None}, {"EXCHANGE_PULL_ALERT_GLOB": ""},
                    {"EXCHANGE_PULL_ALERT_GLOB": "*.md::*.txt"},
                    {"EXCHANGE_PULL_ALERT_GLOB": "to-hl/*.md"}):
            with self.subTest(env=env):
                self.peer_writes(ALERT)
                r = self.run_pull(**env)
                self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
                self.assertIn("exchange-pull: ", r.stderr)
                self.assertFalse(self.pull_log.exists())
                self.assertEqual(self.pages(), [])


class TestHeartbeatConfig(HeartbeatBase):
    def assertRefused(self, r):
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertIn("exchange-pull: ", r.stderr)
        self.assertFalse(self.pull_log.exists(), "the pull ran on a refused config")
        self.assertEqual(self.pages(), [])

    def test_heartbeat_without_page_cmd_is_refused(self):
        self.assertRefused(self.run_pull(EXCHANGE_PULL_PAGE_CMD=None))

    def test_a_bad_page_cmd_is_refused(self):
        link = self.tmp / "page-link"
        link.symlink_to(self.page_cmd)
        for value in ("page", "~/page", str(link), str(self.tmp)):
            with self.subTest(value=value):
                self.assertRefused(self.run_pull(EXCHANGE_PULL_PAGE_CMD=value))
        os.chmod(self.page_cmd, 0o644)
        self.assertRefused(self.run_pull())

    def test_a_bad_heartbeat_path_is_refused(self):
        for value in (str(self.tree / HEARTBEAT), "~/x.json", "to-hl/../to-lmf/x.json",
                      "to-lmf/data/x.json", "to-hl", "to-hl/gates//x.json", ""):
            with self.subTest(value=value):
                self.assertRefused(self.run_pull(EXCHANGE_PULL_HEARTBEAT=value))


if __name__ == "__main__":
    unittest.main()
