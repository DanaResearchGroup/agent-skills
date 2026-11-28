"""Tests for factory-machine/bin/seat.

Every test uses a temp SEAT_ROOT, a temp HOME and a fake herdr (SEAT_HERDR), so
no test touches a real config folder or a real herdr server. Account fixtures
are synthetic.
"""

from __future__ import annotations

import fcntl
import json
import os
import re
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SEAT = REPO / "factory-machine" / "bin" / "seat"
TEMPLATE = REPO / "factory-machine" / "seat" / "settings.template.json"

# A fake herdr. `server` records the NAMES of its environment and the value of
# CLAUDE_CONFIG_DIR (a path, not a secret), then marks the session running.
FAKE_HERDR = r"""#!/usr/bin/env bash
F="$FAKE_DIR"
printf '%s\n' "$*" >> "$F/calls"
case "$*" in
  "session list --json")
    if [ -f "$F/running" ]; then r=true; else r=false; fi
    if [ -f "$F/exists" ] || [ "$r" = true ]; then
      printf '{"sessions":[{"default":true,"name":"default","running":true},{"default":false,"name":"%s","running":%s}]}\n' "$(cat "$F/name")" "$r"
    else printf '{"sessions":[{"default":true,"name":"default","running":true}]}\n'; fi ;;
  "--session "*" server")
    [ -n "${FAKE_SERVER_FAILS:-}" ] && exit 1
    ls /proc/$$/fd > "$F/server-fds"
    compgen -e | sort > "$F/server-env-names"
    printf '%s\n' "${CLAUDE_CONFIG_DIR:-}" > "$F/server-config-dir"
    : > "$F/running"; : > "$F/exists"
    printf '%s\n' x >> "$F/server-starts" ;;
  "--session "*" workspace list")
    [ -n "${FAKE_LIST_FAILS:-}" ] && exit 1
    n=0; [ -f "$F/workspaces" ] && n=$(wc -l < "$F/workspaces")
    jq -nc --argjson n "$n" '{result:{workspaces:[range($n) | {workspace_id:"w\(. + 1)"}]}}' ;;
  "--session "*" workspace create "*)
    [ -n "${FAKE_CREATE_FAILS:-}" ] && exit 1
    printf '%s\n' x >> "$F/workspaces"
    printf '{"result":{}}\n' ;;
  *) exit 1 ;;
esac
"""

TOKENISH = re.compile(r"[A-Za-z0-9_+/=-]{32,}")


class Seats:
    def __init__(self, tmp: Path, name: str = "demo-a") -> None:
        self.tmp = tmp
        self.root = tmp / "seats"
        self.home = tmp / "home"
        self.home.mkdir()
        self.fake = tmp / "fake"
        self.fake.mkdir()
        (self.fake / "name").write_text(name + "\n")
        herdr = tmp / "herdr"
        herdr.write_text(FAKE_HERDR)
        herdr.chmod(0o755)
        self.herdr = herdr

    def env(self, **extra: str) -> dict[str, str]:
        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.home),
            "SEAT_ROOT": str(self.root),
            "SEAT_HERDR": str(self.herdr),
            "SEAT_WAIT": "3",
            "FAKE_DIR": str(self.fake),
        }
        env.update(extra)
        return env

    def run(self, *args: str, **extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(SEAT), *args], env=self.env(**extra), capture_output=True,
            text=True, stdin=subprocess.DEVNULL, timeout=30,
        )

    def calls(self) -> str:
        p = self.fake / "calls"
        return p.read_text() if p.exists() else ""


def skills_scripts() -> list[str]:
    """The scripts under the skills link that the template's commands call."""
    return sorted(set(re.findall(r"@SEAT_DIR@/skills/([^\s'\";|&)]+)", TEMPLATE.read_text())))


def make_checkout(path: Path, omit: str = "") -> Path:
    """A fake skills checkout holding every script the template calls."""
    for rel in skills_scripts():
        if rel == omit:
            continue
        f = path / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text("#!/bin/sh\n")
        f.chmod(0o755)
    path.mkdir(parents=True, exist_ok=True)
    return path


def command_paths(settings: dict) -> list[str]:
    """Every absolute path named in a hook or status-line command."""
    cmds = [settings["statusLine"]["command"]]
    for entries in settings["hooks"].values():
        for entry in entries:
            cmds += [h["command"] for h in entry["hooks"]]
    paths = []
    for c in cmds:
        # A path starts with "/" and a name character, so jq's "//" is no path.
        paths += re.findall(r"(?:^|[\s'\"=])(/[A-Za-z0-9._-][^\s'\";|&)]*)", c)
    return paths


class TestRender(unittest.TestCase):
    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory()
        self.s = Seats(Path(self._td.name))

    def tearDown(self) -> None:
        self._td.cleanup()

    def init(self, name: str) -> Path:
        r = self.s.run("--init", name)
        self.assertEqual(r.returncode, 0, r.stderr)
        d = self.s.root / name
        self.assertEqual(r.stdout.strip(), str(d))
        return d

    def test_rendered_settings_name_only_paths_under_the_seat(self) -> None:
        d = self.init("demo-a")
        text = (d / "settings.json").read_text()
        settings = json.loads(text)
        paths = command_paths(settings)
        self.assertGreaterEqual(len(paths), 7)
        for p in paths:
            self.assertTrue(p.startswith(str(d) + "/"), p)
            self.assertTrue(os.access(p, os.X_OK), f"template names a missing script: {p}")
        self.assertNotIn("@SEAT_DIR@", text)
        self.assertNotIn("~/", text)
        self.assertNotIn("$HOME", text)
        self.assertNotIn("/.claude/", text)

    def test_template_carries_no_proxy_and_no_env(self) -> None:
        t = json.loads(TEMPLATE.read_text())
        self.assertNotIn("env", t)
        self.assertNotIn("ANTHROPIC", TEMPLATE.read_text())

    def test_two_seats_differ_only_in_their_folder(self) -> None:
        a, b = self.init("demo-a"), self.init("demo-b")
        ta = (a / "settings.json").read_text().replace(str(a), "@D@")
        tb = (b / "settings.json").read_text().replace(str(b), "@D@")
        self.assertEqual(ta, tb)
        self.assertNotEqual((a / "settings.json").read_text(), (b / "settings.json").read_text())

    def test_folder_holds_settings_and_a_skills_link_only(self) -> None:
        d = self.init("demo-a")
        self.assertEqual(sorted(p.name for p in d.iterdir()), [".seat.lock", "settings.json", "skills"])
        self.assertTrue((d / "skills").is_symlink())
        self.assertEqual((d / "skills").resolve(), REPO.resolve())
        self.assertEqual(d.stat().st_mode & 0o777, 0o700)

    def test_seat_skills_override(self) -> None:
        other = make_checkout(self.s.tmp / "checkout")
        r = self.s.run("--init", "demo-a", SEAT_SKILLS=str(other))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(os.readlink(self.s.root / "demo-a" / "skills"), str(other))

    def test_skills_target_must_hold_the_hook_scripts(self) -> None:
        """A SEAT_SKILLS path that is missing, or lacks a script a rendered hook
        calls, is refused before any link is made."""
        missing = self.s.tmp / "no-such-checkout"
        partial = make_checkout(self.s.tmp / "partial", omit="autodev/bin/cc-stop-hook.sh")
        for target in (missing, partial):
            r = self.s.run("--init", "demo-a", SEAT_SKILLS=str(target))
            self.assertEqual(r.returncode, 1, r.stderr)
            self.assertIn("SEAT_SKILLS", r.stderr)
            self.assertFalse((self.s.root / "demo-a" / "skills").is_symlink(), target)
        self.assertIn("autodev/bin/cc-stop-hook.sh", r.stderr)

    def test_broken_existing_link_is_reported(self) -> None:
        other = make_checkout(self.s.tmp / "checkout")
        self.assertEqual(self.s.run("--init", "demo-a", SEAT_SKILLS=str(other)).returncode, 0)
        (other / "autodev").rename(self.s.tmp / "moved")
        r = self.s.run("--init", "demo-a", SEAT_SKILLS=str(other))
        self.assertEqual(r.returncode, 1)
        self.assertIn("autodev/bin/", r.stderr)
        for f in other.iterdir():
            f.rename(self.s.tmp / f.name)
        other.rmdir()
        r = self.s.run("--init", "demo-a")
        self.assertEqual(r.returncode, 1)
        self.assertIn("is broken", r.stderr)
        self.assertIn(str(other), r.stderr)
        self.assertTrue((self.s.root / "demo-a" / "skills").is_symlink(), "the link is left for the owner")

    def test_existing_settings_are_kept(self) -> None:
        d = self.init("demo-a")
        (d / "settings.json").write_text('{"owner":"edit"}\n')
        self.init("demo-a")
        self.assertEqual((d / "settings.json").read_text(), '{"owner":"edit"}\n')

    def test_refusals(self) -> None:
        for bad in ("Demo", "default", "a b", ".hidden", "a/b", "x" * 33, ""):
            r = self.s.run("--init", bad)
            self.assertEqual(r.returncode, 2, bad)
        r = self.s.run("--init", "demo-a", SEAT_ROOT="relative/root")
        self.assertEqual(r.returncode, 2)
        r = self.s.run("--init", "demo-a", SEAT_ROOT=str(self.s.tmp / "has space"))
        self.assertEqual(r.returncode, 2)
        self.assertFalse((self.s.tmp / "has space").exists())

    def test_root_is_a_variable_with_a_home_default(self) -> None:
        env = self.s.env()
        del env["SEAT_ROOT"]
        r = subprocess.run([str(SEAT), "--init", "demo-a"], env=env, capture_output=True,
                           text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), str(self.s.home / ".claude-seats" / "demo-a"))


class TestList(unittest.TestCase):
    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory()
        self.s = Seats(Path(self._td.name))

    def tearDown(self) -> None:
        self._td.cleanup()

    def test_list_shows_the_domain_only(self) -> None:
        for n in ("demo-a", "demo-b"):
            self.assertEqual(self.s.run("--init", n).returncode, 0)
        (self.s.root / "demo-a" / ".claude.json").write_text(json.dumps({
            "oauthAccount": {"emailAddress": "first.last@example.org",
                             "accountUuid": "00000000-1111-2222-3333-444444444444"},
            # Synthetic, and split so a secret scanner never sees a key shape.
            "primaryApiKey": "sk-" + "ant-" + "api03-" + "Q" * 80,
            "userID": "f" * 64,
        }))
        r = self.s.run("--list")
        self.assertEqual(r.returncode, 0, r.stderr)
        out = r.stdout
        rows = {line.split()[0]: line.split() for line in out.splitlines()[1:]}
        self.assertEqual(rows["demo-a"][1:3], ["example.org", "signed-in"])
        self.assertEqual(rows["demo-b"][1:3], ["-", "signed-out"])
        self.assertEqual(rows["demo-a"][3], "none")
        self.assertNotIn("@", out)
        self.assertNotIn("first.last", out)
        self.assertNotIn("sk-ant", out)
        self.assertIsNone(TOKENISH.search(out), out)

    def test_list_without_herdr_says_unknown(self) -> None:
        self.assertEqual(self.s.run("--init", "demo-a").returncode, 0)
        r = self.s.run("--list", SEAT_HERDR=str(self.s.tmp / "no-such-herdr"))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.splitlines()[1].split()[3], "unknown")

    def test_hostile_email_is_not_echoed(self) -> None:
        self.assertEqual(self.s.run("--init", "demo-a").returncode, 0)
        (self.s.root / "demo-a" / ".claude.json").write_text(json.dumps(
            {"oauthAccount": {"emailAddress": "a@b@c.example"}}))
        out = self.s.run("--list").stdout
        self.assertNotIn("@", out)
        self.assertIn("signed-out", out)


class TestSession(unittest.TestCase):
    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory()
        self.s = Seats(Path(self._td.name))
        self.dir = self.s.root / "demo-a"

    def tearDown(self) -> None:
        self._td.cleanup()

    def test_server_gets_the_seat_folder_and_a_clean_env(self) -> None:
        r = self.s.run("demo-a", ANTHROPIC_API_KEY="synthetic", ANTHROPIC_BASE_URL="http://proxy.invalid",
                       CLAUDE_CODE_SESSION_ID="parent", CLAUDECODE="1", HERDR_PANE_ID="w9:p9",
                       HERDR_ENV="1", CLAUDE_CONFIG_DIR=str(self.s.tmp / "other"))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.s.fake / "server-config-dir").read_text().strip(), str(self.dir))
        names = (self.s.fake / "server-env-names").read_text().split()
        for n in ("ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_SESSION_ID",
                  "CLAUDECODE", "HERDR_PANE_ID", "HERDR_ENV"):
            self.assertNotIn(n, names)
        self.assertIn("CLAUDE_CONFIG_DIR", names)
        self.assertIn(f"--session demo-a workspace create --cwd {self.s.home} --label demo-a "
                      f"--env CLAUDE_CONFIG_DIR={self.dir} --no-focus", self.s.calls())
        self.assertIn("herdr session attach demo-a", r.stdout)

    def test_server_does_not_inherit_the_seat_lock(self) -> None:
        self.assertEqual(self.s.run("demo-a").returncode, 0)
        fds = (self.s.fake / "server-fds").read_text().split()
        self.assertIn("0", fds)  # the listing itself worked
        self.assertNotIn("9", fds)

    def test_running_session_is_not_started_twice(self) -> None:
        self.assertEqual(self.s.run("demo-a").returncode, 0)
        self.assertEqual(self.s.run("demo-a").returncode, 0)
        self.assertEqual((self.s.fake / "server-starts").read_text().count("x"), 1)

    def test_session_rechecked_after_the_lock(self) -> None:
        """A run that waits on the seat lock must re-check the session after it
        gets the lock: here the session comes up while it waits."""
        self.assertEqual(self.s.run("--init", "demo-a").returncode, 0)
        with open(self.dir / ".seat.lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            p = subprocess.Popen([str(SEAT), "demo-a"], env=self.s.env(),
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 stdin=subprocess.DEVNULL, text=True)
            time.sleep(0.5)
            self.assertIsNone(p.poll(), "seat did not wait for the lock")
            self.assertNotIn("session list", self.s.calls(), "seat checked before taking the lock")
            (self.s.fake / "running").touch()
            (self.s.fake / "exists").touch()
            fcntl.flock(lock, fcntl.LOCK_UN)
        out, err = p.communicate(timeout=20)
        self.assertEqual(p.returncode, 0, err)
        self.assertFalse((self.s.fake / "server-starts").exists(), "a second server was started")
        self.assertIn("session list", self.s.calls())

    def test_workspaces_rechecked_after_the_lock(self) -> None:
        """The session and its first workspace come up while a run waits on the
        seat lock: the run must make no second workspace."""
        self.assertEqual(self.s.run("--init", "demo-a").returncode, 0)
        with open(self.dir / ".seat.lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            p = subprocess.Popen([str(SEAT), "demo-a"], env=self.s.env(),
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 stdin=subprocess.DEVNULL, text=True)
            time.sleep(0.5)
            self.assertIsNone(p.poll(), "seat did not wait for the lock")
            for f in ("running", "exists"):
                (self.s.fake / f).touch()
            (self.s.fake / "workspaces").write_text("x\n")
            fcntl.flock(lock, fcntl.LOCK_UN)
        _, err = p.communicate(timeout=20)
        self.assertEqual(p.returncode, 0, err)
        self.assertIn("workspace list", self.s.calls())
        self.assertNotIn("workspace create", self.s.calls())

    def test_server_that_never_comes_up_fails(self) -> None:
        r = self.s.run("demo-a", FAKE_SERVER_FAILS="1", SEAT_WAIT="1")
        self.assertEqual(r.returncode, 1)
        self.assertIn("did not come up", r.stderr)
        self.assertNotIn("workspace create", self.s.calls())

    def test_retry_after_a_failed_workspace_create_finishes_setup(self) -> None:
        r = self.s.run("demo-a", FAKE_CREATE_FAILS="1")
        self.assertEqual(r.returncode, 1)
        self.assertIn("first workspace could not be created", r.stderr)
        r = self.s.run("demo-a")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.s.fake / "workspaces").read_text().count("x"), 1)
        self.assertEqual((self.s.fake / "server-starts").read_text().count("x"), 1)

    def test_running_session_with_a_workspace_gets_no_second(self) -> None:
        self.assertEqual(self.s.run("demo-a").returncode, 0)
        self.assertEqual(self.s.run("demo-a").returncode, 0)
        self.assertEqual((self.s.fake / "workspaces").read_text().count("x"), 1)

    def test_unlistable_workspaces_fail_without_a_create(self) -> None:
        self.assertEqual(self.s.run("demo-a", FAKE_CREATE_FAILS="1").returncode, 1)
        r = self.s.run("demo-a", FAKE_LIST_FAILS="1")
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not list", r.stderr)
        self.assertFalse((self.s.fake / "workspaces").exists())

    def test_unreachable_herdr_fails(self) -> None:
        r = self.s.run("demo-a", SEAT_HERDR=str(self.s.tmp / "no-such-herdr"))
        self.assertEqual(r.returncode, 1)
        self.assertIn("cannot reach herdr", r.stderr)


class TestNoHardcodedConfigHome(unittest.TestCase):
    """Gate: no script this change touched, nor the template, names the default
    config home outside its documented default."""

    FILES = [
        "factory-machine/bin/seat",
        "factory-machine/seat/settings.template.json",
        "autodev/bin/cc-statusline.sh",
        "autodev/bin/alert-lib.sh",
        "autodev/bin/codex-spar-ctx.sh",
        "autodev/bin/install.sh",
    ]
    HOME_PATH = re.compile(r"(~|\$HOME|\$\{HOME\})/\.claude(?![A-Za-z0-9_-])")
    DEFAULTS = ("${CLAUDE_CONFIG_DIR:-$HOME/.claude}", "(default ~/.claude)")

    def test_grep_is_clean(self) -> None:
        hits = []
        for rel in self.FILES:
            for n, line in enumerate((REPO / rel).read_text().splitlines(), 1):
                for d in self.DEFAULTS:
                    line = line.replace(d, "")
                if self.HOME_PATH.search(line):
                    hits.append(f"{rel}:{n}: {line.strip()}")
        self.assertEqual(hits, [])

    def test_the_pattern_catches_a_hardcoded_home(self) -> None:
        for s in ("$HOME/.claude/skills", "~/.claude/x", "${HOME}/.claude", "$HOME/.claude"):
            self.assertTrue(self.HOME_PATH.search(s), s)
        self.assertIsNone(self.HOME_PATH.search("$HOME/.claude-seats"))


if __name__ == "__main__":
    unittest.main()
