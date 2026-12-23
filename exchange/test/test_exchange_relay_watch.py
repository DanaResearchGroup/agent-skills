"""Tests for exchange/bin/exchange-relay-watch: the check, outside the pull timer, that the relay
still runs. Run via exchange/test/ci.sh.

The watch reads two times, the stamp's text and `at` in `last-run.json`, so each case sets the
clock by writing those times relative to now. The page command is a fake that records its calls.
Peer and plane names are synthetic.
"""

import contextlib
import importlib.machinery
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

from readrace import rewritten_during_read

HERE = Path(__file__).resolve().parent
BIN = HERE.parent / "bin"
TOOL = BIN / "exchange-relay-watch"
INIT = BIN / "exchange-init"
FIXTURES = HERE / "fixtures"

PEER = "lmf"
PLANES = "alpha example/alpha engineer any\n"
STATE_FILE = "relay-watch.json"
NOTE_RE = re.compile(rf"^\d{{4}}-\d\d-\d\d-\d{{4}}-from-exchange-relay-watch-{PEER}(-\d+)?\.md$")
CLEARED_RE = re.compile(rf"^\d{{4}}-\d\d-\d\d-\d{{4}}-from-exchange-relay-watch-{PEER}"
                        r"-cleared(-\d+)?\.md$")
TEST_RE = re.compile(rf"^\d{{4}}-\d\d-\d\d-\d{{4}}-from-exchange-relay-watch-{PEER}"
                     r"-test(-\d+)?\.md$")


def iso(age: float) -> str:
    return datetime.fromtimestamp(time.time() - age, timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ")


class WatchBase(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="exchange-watch-test-")).resolve()
        self.addCleanup(shutil.rmtree, self.tmp)
        planes = self.tmp / "planes"
        planes.write_text(PLANES)
        self.tree = self.tmp / PEER
        r = subprocess.run([sys.executable, str(INIT), str(self.tree), "--side", "hl", "--peer",
                            PEER, "--planes", str(planes)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        tools = self.tmp / "tools"
        tools.mkdir()
        for src, name in (("fake-pull", "pull"), ("fake-pre-push", "pre-push"),
                          ("fake-page", "page")):
            shutil.copyfile(FIXTURES / src, tools / name)
            os.chmod(tools / name, 0o755)
        self.page_cmd = tools / "page"
        self.inbox = self.tmp / "inbox"
        self.inbox.mkdir()
        self.state = self.tmp / "state"
        self.state.mkdir()
        self.page_log = self.tmp / "page.log"
        self.env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(self.tmp),
            "PYTHONDONTWRITEBYTECODE": "1",
            # exchange-screen reads the fake's terms, never the real patterns file.
            "PUSH_GUARD_PATTERNS": str(Path(__file__).resolve().parent / "fixtures"
                                       / "fake-patterns.conf"),
            "EXCHANGE_PULL_TREE": str(self.tree),
            "EXCHANGE_PULL_CMD": str(tools / "pull"),
            "EXCHANGE_PULL_PRE_PUSH": str(tools / "pre-push"),
            "EXCHANGE_PULL_INBOX": str(self.inbox),
            "EXCHANGE_PULL_STATE": str(self.state),
            "EXCHANGE_PULL_PEER": PEER,
            "EXCHANGE_PULL_PAGE_CMD": str(self.page_cmd),
            "FAKE_PAGE_LOG": str(self.page_log),
        }
        self.fresh()

    def stamp(self, age: float | None = 60, text: str | None = None):
        path = self.tree / ".last-transfer"
        if age is None and text is None:
            path.unlink(missing_ok=True)
        else:
            path.write_text((text if text is not None else iso(age)) + "\n")

    def last_run(self, age: float | None = 60, ok: bool = True, step=None, code: int = 0,
                 text: str | None = None):
        path = self.state / "last-run.json"
        if age is None and text is None:
            path.unlink(missing_ok=True)
        else:
            path.write_text(text if text is not None else json.dumps(
                {"at": iso(age), "ok": ok, "step": step, "exit": code}))

    def fresh(self):
        self.stamp(60)
        self.last_run(60)

    def watch(self, *args, **env):
        full = {**self.env}
        for key, value in env.items():
            if value is None:
                full.pop(key, None)
            else:
                full[key] = value
        return subprocess.run([sys.executable, str(TOOL), *args], env=full,
                              capture_output=True, text=True, timeout=60)

    def pages(self) -> list[str]:
        if not self.page_log.exists():
            return []
        out = []
        for line in self.page_log.read_text().splitlines():
            argc, msg = line.split("\t", 1)
            self.assertEqual(argc, "1")
            out.append(msg)
        return out

    def notes(self, pattern=NOTE_RE) -> list[str]:
        return sorted(n for n in os.listdir(self.inbox) if pattern.match(n))

    def assertPagedOnce(self, *words):
        r = self.watch()
        self.assertEqual(len(self.pages()), 1, r.stdout + r.stderr)
        for word in (PEER, *words):
            self.assertIn(word, self.pages()[0])
        self.assertEqual(len(self.notes()), 1)
        return r


class TestDeadRelay(WatchBase):
    def test_a_stale_stamp_pages_once_per_episode(self):
        self.stamp(31 * 60)
        self.assertPagedOnce("stamp", "stale", "31 min")
        self.watch()
        self.assertEqual(len(self.pages()), 1)
        self.assertEqual(len(self.notes()), 1)

    def test_a_failed_last_pull_pages_and_names_the_step(self):
        self.last_run(60, ok=False, step="check", code=1)
        self.assertPagedOnce("failed", "check")

    def test_a_missing_status_pages(self):
        self.last_run(None)
        self.assertPagedOnce("missing")

    def test_a_malformed_status_pages(self):
        for text in ("{not json", json.dumps({"at": iso(60), "ok": "yes", "step": None,
                                               "exit": 0}),
                     json.dumps({"at": "2026-12-01T00:00:00", "ok": True, "step": None,
                                 "exit": 0})):
            with self.subTest(text=text):
                self.page_log.unlink(missing_ok=True)
                (self.state / STATE_FILE).unlink(missing_ok=True)
                for n in self.notes():
                    (self.inbox / n).unlink()
                self.last_run(text=text)
                self.assertPagedOnce("malformed")

    def test_a_stale_status_pages(self):
        self.last_run(31 * 60)
        self.assertPagedOnce("stale")

    def test_a_missing_or_malformed_stamp_pages(self):
        for kind, kw in (("missing", {"age": None}), ("malformed", {"text": "yesterday"}),
                         ("malformed", {"text": "2026-12-01T00:00:00"})):
            with self.subTest(kind=kind, kw=kw):
                self.page_log.unlink(missing_ok=True)
                (self.state / STATE_FILE).unlink(missing_ok=True)
                for n in self.notes():
                    (self.inbox / n).unlink()
                self.stamp(**kw)
                self.assertPagedOnce("stamp", kind)

    def test_a_reminder_every_six_hours(self):
        self.stamp(31 * 60)
        self.watch()
        st = json.loads((self.state / STATE_FILE).read_text())
        st["episode"]["last_page"] -= 6 * 3600 + 1
        (self.state / STATE_FILE).write_text(json.dumps(st))
        self.watch()
        self.assertEqual(len(self.pages()), 2)

    def test_a_failing_page_command_fails_the_run_and_stays_owed(self):
        self.stamp(31 * 60)
        r = self.watch(FAKE_PAGE_EXIT="4")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        r = self.watch()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.pages()), 2)


class TestReadRace(WatchBase):
    """The stamp and the run status count only when the file is unchanged across the read: a
    fresh time written in place during the read does not clear a dead-relay episode."""

    def watch_in_process(self, path: Path, text: str) -> int:
        sys.dont_write_bytecode = True
        loader = importlib.machinery.SourceFileLoader("exchange_relay_watch_tool", str(TOOL))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        tool = importlib.util.module_from_spec(spec)
        loader.exec_module(tool)
        # A real file: the page command writes to this process's stderr by its fd.
        with open(self.tmp / "watch.out", "w") as out, \
                mock.patch.dict(os.environ, self.env, clear=True), \
                rewritten_during_read(path, text) as done, \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            rc = tool.main([])
        self.assertEqual(done, [True], "the rewrite never ran")
        return rc

    def assertNotCleared(self):
        self.assertEqual(self.notes(CLEARED_RE), [])
        self.assertFalse(any("cleared" in p for p in self.pages()))
        self.assertIsNotNone(json.loads((self.state / STATE_FILE).read_text())["episode"])

    def test_a_stamp_rewritten_during_its_read_is_malformed(self):
        self.stamp(31 * 60)
        self.assertPagedOnce("stamp", "stale")
        path = self.tree / ".last-transfer"
        fresh = iso(60) + "\n"
        self.assertEqual(len(fresh), path.stat().st_size)  # same size
        self.watch_in_process(path, fresh)
        self.assertNotCleared()
        self.assertIn("malformed", self.pages()[-1])

    def test_a_status_rewritten_during_its_read_is_malformed(self):
        self.last_run(60, ok=False, step="check", code=1)
        self.assertPagedOnce("failed", "check")
        path = self.state / "last-run.json"
        fresh = json.dumps({"at": iso(60), "ok": True, "step": None, "exit": 0})
        fresh = fresh.ljust(path.stat().st_size)  # the same size, as JSON allows
        self.watch_in_process(path, fresh)
        self.assertNotCleared()
        self.assertIn("malformed", self.pages()[-1])


class TestAlive(WatchBase):
    def test_all_fresh_and_ok_is_silent(self):
        r = self.watch()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.pages(), [])
        self.assertEqual(os.listdir(self.inbox), [])

    def test_fresh_after_an_alarm_sends_the_cleared_line(self):
        self.stamp(31 * 60)
        self.watch()
        self.fresh()
        r = self.watch()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.pages()), 2)
        self.assertIn("cleared", self.pages()[1])
        self.assertEqual(len(self.notes(CLEARED_RE)), 1)
        self.watch()
        self.assertEqual(len(self.pages()), 2)

    def test_the_watch_changes_nothing_in_the_tree(self):
        self.stamp(31 * 60)

        def snap():
            return sorted((str(p), p.lstat().st_mtime_ns, p.lstat().st_size)
                          for p in [self.tree, *self.tree.rglob("*")])
        before = snap()
        self.watch()
        self.assertEqual(len(self.pages()), 1)
        self.assertEqual(snap(), before)


class TestTestPage(WatchBase):
    def test_test_page_sends_one_page_and_one_file_and_keeps_the_state(self):
        self.stamp(31 * 60)
        self.watch()
        before = (self.state / STATE_FILE).read_bytes()
        r = self.watch("--test-page")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.pages()), 2)
        self.assertIn("test", self.pages()[1])
        self.assertEqual(len(self.notes(TEST_RE)), 1)
        self.assertEqual((self.state / STATE_FILE).read_bytes(), before)

    def test_test_page_writes_no_state_when_there_is_none(self):
        self.assertEqual(self.watch("--test-page").returncode, 0)
        self.assertFalse((self.state / STATE_FILE).exists())
        self.assertEqual(len(self.pages()), 1)

    def test_a_failing_test_page_exits_nonzero(self):
        r = self.watch("--test-page", FAKE_PAGE_EXIT="4")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("exchange-relay-watch: ", r.stderr)
        self.assertEqual(len(self.pages()), 1)


class TestWatchConfig(WatchBase):
    def assertRefused(self, r):
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertIn("exchange-relay-watch: ", r.stderr)
        self.assertEqual(self.pages(), [])

    def test_no_page_cmd_is_refused(self):
        self.stamp(31 * 60)
        self.assertRefused(self.watch(EXCHANGE_PULL_PAGE_CMD=None))

    def test_the_pull_refusals_hold(self):
        self.stamp(31 * 60)
        link = self.tmp / "inbox-link"
        link.symlink_to(self.inbox)
        for env in ({"EXCHANGE_PULL_TREE": PEER}, {"EXCHANGE_PULL_STATE": "~/state"},
                    {"EXCHANGE_PULL_INBOX": str(link)}, {"EXCHANGE_PULL_PEER": None},
                    {"EXCHANGE_PULL_PAGE_CMD": "page"}):
            with self.subTest(env=env):
                self.assertRefused(self.watch(**env))


REFUSED_RE = re.compile(rf"^\d{{4}}-\d\d-\d\d-\d{{4}}-from-exchange-relay-watch-{PEER}"
                        r"-refused(-\d+)?\.md$")


class TestWatchOwnSettings(WatchBase):
    """The watch reads only the settings it uses, so a broken pull program cannot silence it."""

    def no_exec_cmd(self) -> str:
        path = self.tmp / "tools" / "pull-0644"
        shutil.copyfile(self.tmp / "tools" / "pull", path)
        os.chmod(path, 0o644)
        return str(path)

    def bad_programs(self) -> list[dict]:
        return [{"EXCHANGE_PULL_PRE_PUSH": str(self.tmp / "tools" / "no-such-pre-push")},
                {"EXCHANGE_PULL_CMD": self.no_exec_cmd()}]

    def test_a_missing_or_unusable_pull_program_still_pages_the_staleness(self):
        self.stamp(31 * 60)
        for bad, name in zip(self.bad_programs(),
                             ("EXCHANGE_PULL_PRE_PUSH", "EXCHANGE_PULL_CMD")):
            with self.subTest(bad=name):
                self.page_log.unlink(missing_ok=True)
                (self.state / STATE_FILE).unlink(missing_ok=True)
                for n in self.notes():
                    (self.inbox / n).unlink()
                r = self.watch(**bad)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertEqual(len(self.pages()), 1, r.stdout + r.stderr)
                for word in (PEER, "stamp", "stale", "31 min", name):
                    self.assertIn(word, self.pages()[0])
                self.assertEqual(len(self.notes()), 1)
                self.watch(**bad)
                self.assertEqual(len(self.pages()), 1, "paged twice in one episode")

    def test_the_pull_still_refuses_those_settings(self):
        pull = BIN / "exchange-pull"
        for bad in self.bad_programs():
            with self.subTest(bad=sorted(bad)):
                r = subprocess.run([sys.executable, str(pull)], env={**self.env, **bad},
                                   capture_output=True, text=True, timeout=60)
                self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
                self.assertIn("refused to start", r.stderr)

    def test_a_bad_pull_setting_alone_pages_as_its_own_cause_then_clears(self):
        r = self.watch(EXCHANGE_PULL_PRE_PUSH=str(self.tmp / "nothing"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.pages()), 1)
        self.assertIn("EXCHANGE_PULL_PRE_PUSH", self.pages()[0])
        self.assertNotIn(str(self.tmp), self.pages()[0])  # names the setting, not its value
        r = self.watch()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.pages()), 2)
        self.assertIn("cleared", self.pages()[1])

    def test_bad_pull_only_values_do_not_stop_the_watch(self):
        self.stamp(31 * 60)
        for bad in ({"EXCHANGE_PULL_TIMEOUT": "soon"}, {"EXCHANGE_PULL_CMD": None},
                    {"EXCHANGE_PULL_HEARTBEAT": "/abs"}, {"EXCHANGE_PULL_ALERT_GLOB": ""}):
            with self.subTest(bad=bad):
                self.page_log.unlink(missing_ok=True)
                (self.state / STATE_FILE).unlink(missing_ok=True)
                r = self.watch(**bad)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertEqual(len(self.pages()), 1)
                self.assertIn("stale", self.pages()[0])
                self.assertIn(next(iter(bad)), self.pages()[0])


class TestWatchRefusalNotice(WatchBase):
    """A watch that cannot start says so in the inbox, within the budget."""

    def test_a_refusal_writes_one_notice_then_clears(self):
        for _ in range(3):
            r = self.watch(EXCHANGE_PULL_PAGE_CMD=None)
            self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
            self.assertIn("exchange-relay-watch: refused to start", r.stderr)
        self.assertEqual(len(self.notes(REFUSED_RE)), 1)
        text = (self.inbox / self.notes(REFUSED_RE)[0]).read_text()
        self.assertIn("EXCHANGE_PULL_PAGE_CMD", text)
        self.assertEqual(self.pages(), [])
        r = self.watch()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.notes(CLEARED_RE)), 1)

    def test_a_changed_refusal_writes_another(self):
        self.watch(EXCHANGE_PULL_PAGE_CMD=None)
        self.watch(EXCHANGE_PULL_PAGE_CMD="page")
        self.assertEqual(len(self.notes(REFUSED_RE)), 2)

    def test_without_a_usable_state_folder_one_notice_per_six_hours(self):
        for _ in range(2):
            r = self.watch(EXCHANGE_PULL_PAGE_CMD=None, EXCHANGE_PULL_STATE="state")
            self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertEqual(len(self.notes(REFUSED_RE)), 1)

    def test_an_unusable_inbox_writes_nothing(self):
        link = self.tmp / "inbox-link"
        link.symlink_to(self.inbox)
        r = self.watch(EXCHANGE_PULL_PAGE_CMD=None, EXCHANGE_PULL_INBOX=str(link))
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertEqual(os.listdir(self.inbox), [])

    def test_a_refused_test_page_writes_no_notice(self):
        r = self.watch("--test-page", EXCHANGE_PULL_PAGE_CMD=None)
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertEqual(os.listdir(self.inbox), [])


if __name__ == "__main__":
    unittest.main()
