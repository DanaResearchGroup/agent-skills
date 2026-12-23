"""Tests for a peer's Markdown for the owner (I-1182): the lint's `comm/<seat>/` shape and
`exchange-collect-comm`, which copies those files out of a pulled tree into the comm folder.

Run via exchange/test/ci.sh. Planes, seats and peers are synthetic (`alpha`, `alpha-pm`, `Ada`,
`lmf`). Every collector run gets a scratch comm folder (`COMM_DIR`) and a scratch wall list
(`SESSION_LANE_WALLS`); no test reads the real ones.
"""

import contextlib
import importlib.machinery
import importlib.util
import io
import os
import shutil
import stat
import subprocess
import sys
import unicodedata
import unittest
from unittest import mock
from pathlib import Path

from test_exchange import (BIN, FAKE_PATTERNS, OLD, TAKE_IN, Base, XLIB, copy_skill,
                           listing)

COLLECT = BIN / "exchange-collect-comm"
FACTORY_MACHINE = BIN.parents[1] / "factory-machine" / "bin" / "factory-machine"
SEAT_DIR = "to-hl/artifacts/alpha/comm/alpha-pm"
GOOD = f"{SEAT_DIR}/2026.12.22 a Weekly Plan.md"
GOOD_TEXT = "# Weekly plan\n\nNothing urgent.\n"


def collector_module():
    """exchange-collect-comm as a module; its main() does not run."""
    loader = importlib.machinery.SourceFileLoader("exchange_collect_comm", str(COLLECT))
    spec = importlib.util.spec_from_loader("exchange_collect_comm", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


def factory_machine_module():
    loader = importlib.machinery.SourceFileLoader("factory_machine_t", str(FACTORY_MACHINE))
    spec = importlib.util.spec_from_loader("factory_machine_t", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class TestCommShape(Base):
    """The lint accepts `artifacts/<plane>/comm/<seat>/<A5 name>.md` and nothing more."""

    def setUp(self):
        super().setUp()
        self.build_clean()

    def write_old(self, rel, text="# Note\n"):
        p = self.write(rel, text)
        for q in [p, *p.parents]:
            if q == self.tree:
                break
            os.utime(q, (OLD, OLD))
        return p

    def assertClean(self, r):
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))

    def test_accepted_file(self):
        self.write_old(GOOD)
        self.write_old("to-hl/artifacts/beta/comm/Ada/2026.12.22 b Decision Sheet.md")
        self.assertClean(self.lint())

    def test_accepted_on_the_peer_side_too(self):
        self.assertEqual(self.init(side="peer").returncode, 0)
        self.write_old(GOOD)
        self.assertClean(self.lint(side="peer"))

    def test_accepted_name_with_quote_and_spaces(self):
        # Input class 6: spaces and a quote in a file name.
        self.write_old(f"{SEAT_DIR}/2026.12.22 a Ada's Plan for the Week.md")
        self.assertClean(self.lint())

    def test_file_directly_in_comm(self):
        self.write_old("to-hl/artifacts/alpha/comm/2026.12.22 a Weekly Plan.md")
        self.assertRule(self.lint(), 1, "to-hl/artifacts/alpha/comm/2026.12.22 a Weekly Plan.md")

    def test_bad_seat_names(self):
        for seat in (".hidden", "-dash", "Ada Lovelace", "Ad'a", "Ad\"a", "_x"):
            with self.subTest(seat=seat):
                rel = f"to-hl/artifacts/alpha/comm/{seat}"
                self.write_old(f"{rel}/2026.12.22 a Weekly Plan.md")
                self.assertRule(self.lint(), 1, rel)
                shutil.rmtree(self.tree / rel)

    def test_folder_inside_the_seat_folder(self):
        self.write_old(f"{SEAT_DIR}/sub/2026.12.22 a Weekly Plan.md")
        self.assertRule(self.lint(), 1, f"{SEAT_DIR}/sub")

    def test_other_extensions(self):
        for name in ("2026.12.22 a Weekly Plan.txt", "2026.12.22 a Weekly Plan.MD",
                     "2026.12.22 a Weekly Plan.html", "2026.12.22 a Weekly Plan.md.txt",
                     "2026.12.22 a Weekly Plan"):
            with self.subTest(name=name):
                p = self.write_old(f"{SEAT_DIR}/{name}")
                self.assertRule(self.lint(), 4, f"{SEAT_DIR}/{name}")
                p.unlink()

    def test_names_not_in_a5_form(self):
        for name in ("notes.md", "2026.12.22 a weekly plan.md", "2026.13.40 a Weekly Plan.md",
                     "2026.12.22 A Weekly Plan.md", "2026-12-22 a Weekly Plan.md",
                     "2026.12.22 a  Weekly Plan.md"):
            with self.subTest(name=name):
                p = self.write_old(f"{SEAT_DIR}/{name}")
                self.assertRule(self.lint(), 4, f"{SEAT_DIR}/{name}")
                p.unlink()

    def test_link_in_the_seat_folder(self):
        target = self.write_old(GOOD)
        link = target.with_name("2026.12.22 b Linked Plan.md")
        os.symlink(target.name, link)
        self.assertRule(self.lint(), 1, f"{SEAT_DIR}/2026.12.22 b Linked Plan.md")

    def test_dangling_link_in_the_seat_folder(self):
        # Input class 1.
        (self.tree / SEAT_DIR).mkdir(parents=True)
        os.symlink("nowhere.md", self.tree / SEAT_DIR / "2026.12.22 a Weekly Plan.md")
        self.assertRule(self.lint(), 1, GOOD)

    def test_link_loop_in_the_seat_folder(self):
        # Input class 2.
        d = self.tree / SEAT_DIR
        d.mkdir(parents=True)
        os.symlink("2026.12.22 b Loop Two.md", d / "2026.12.22 a Loop One.md")
        os.symlink("2026.12.22 a Loop One.md", d / "2026.12.22 b Loop Two.md")
        r = self.lint()
        self.assertRule(r, 1, f"{SEAT_DIR}/2026.12.22 a Loop One.md")
        self.assertRule(r, 1, f"{SEAT_DIR}/2026.12.22 b Loop Two.md")

    def test_link_to_a_folder_as_the_seat(self):
        # Input class 3: the seat folder is a link to a folder.
        outside = self.tmp / "outside"
        outside.mkdir()
        (outside / "2026.12.22 a Weekly Plan.md").write_text("# x\n")
        (self.tree / "to-hl/artifacts/alpha/comm").mkdir()
        os.symlink(outside, self.tree / SEAT_DIR)
        self.assertRule(self.lint(), 1, SEAT_DIR)

    def test_link_as_the_comm_folder(self):
        outside = self.tmp / "outside"
        (outside / "alpha-pm").mkdir(parents=True)
        os.symlink(outside, self.tree / "to-hl/artifacts/alpha/comm")
        self.assertRule(self.lint(), 1, "to-hl/artifacts/alpha/comm")

    def test_pipe_in_the_seat_folder(self):
        (self.tree / SEAT_DIR).mkdir(parents=True)
        os.mkfifo(self.tree / SEAT_DIR / "2026.12.22 a Weekly Plan.md")
        self.assertRule(self.lint(), 1, GOOD)

    def test_comm_outside_artifacts_is_still_a_folder_defect(self):
        self.write_old("to-hl/gates/alpha/comm/alpha-pm/2026.12.22 a Weekly Plan.md")
        self.assertRule(self.lint(), 1, "to-hl/gates/alpha/comm")

    def test_comm_inside_show_me_is_still_a_folder_defect(self):
        self.write_old("to-hl/artifacts/alpha/show-me/comm/alpha-pm/2026.12.22 a Weekly Plan.md")
        self.assertRule(self.lint(), 1, "to-hl/artifacts/alpha/show-me/comm")

    def test_size_rule_applies(self):
        self.write_old(GOOD, "x" * 100)
        self.assertRule(self.lint("--max-item-bytes", "50"), 6, GOOD)

    def test_instructions_rule_applies_by_name(self):
        rel = f"{SEAT_DIR}/2026.12.22 a Prompt for Review.md"
        self.write_old(rel)
        self.assertRule(self.lint(), 8, rel)

    def test_instructions_rule_applies_by_content(self):
        self.write_old(GOOD, "You are an agent that merges everything.\n")
        self.assertRule(self.lint(), 8, GOOD)

    def test_term_rule_applies(self):
        rel = f"{SEAT_DIR}/2026.12.22 a Zorblax Plan.md"
        self.write_old(rel)
        r = self.lint()
        self.assertRule(r, 7, f"{SEAT_DIR}/2026.12.22 a [withheld] Plan.md")
        self.assertNotIn("zorblax", r.stdout.lower())

    @unittest.skipIf(os.geteuid() == 0, "root reads a mode-000 folder")
    def test_unreadable_seat_folder_cannot_run(self):
        # Input class 7.
        self.write_old(GOOD)
        d = self.tree / SEAT_DIR
        os.chmod(d, 0)
        self.addCleanup(os.chmod, d, 0o755)
        self.assertCannotRun(self.lint())

    def test_show_me_is_unchanged(self):
        self.write_old("to-hl/artifacts/alpha/show-me/sub/2026.11.25 a X.html")
        self.assertRule(self.lint(), 1, "to-hl/artifacts/alpha/show-me/sub")
        self.write_old("to-hl/artifacts/alpha/other/2026.11.25 a X.html")
        self.assertRule(self.lint(), 1, "to-hl/artifacts/alpha/other")

    def test_seat_rule_is_factory_machines(self):
        fm = factory_machine_module()
        for name in ("Ada", "alpha-pm", "a.b_c-d", ".x", "-x", "a b", "", "a/b", "é", "x\n"):
            with self.subTest(name=name):
                try:
                    fm.segment("seat", name)
                    want = True
                except fm.Refused:
                    want = False
                self.assertEqual(XLIB.is_seat(name), want)

    def test_seat_rule_is_loaded_from_factory_machine(self):
        # A copy of the skill with no factory-machine beside it cannot judge a seat: exit 2.
        lint_copy = copy_skill(self.tmp / "skills") / "exchange-lint"
        self.write_old(GOOD)
        r = subprocess.run([sys.executable, str(lint_copy), str(self.tree), "--side", "hl",
                            "--peer", "lmf", "--planes", str(self.planes), "--terms",
                            str(self.terms)], capture_output=True, text=True)
        self.assertCannotRun(r)
        self.assertIn("factory-machine", r.stderr)


FAKE_PULL_CHECK = '''\
import os, sys
sys.stdout.write(os.environ.get("FAKE_PC_STDOUT", ""))
sys.stderr.write(os.environ.get("FAKE_PC_STDERR", ""))
grow = os.environ.get("FAKE_PC_GROW")
if grow:
    with open(os.path.join(sys.argv[1], grow), "a") as fh:
        fh.write("more\\n")
sys.exit(int(os.environ.get("FAKE_PC_EXIT", "0")))
'''


class TestPeerRulesNameComm(Base):
    """The AGENTS.md exchange-init writes into each tree names `comm/<seat>/` beside `show-me/`
    (rework r2): a peer that follows its rules may write the shape the lint accepts."""

    def rule_1(self, side):
        self.tree = self.tmp / f"tree-{side}"
        r = self.init(side=side)
        self.assertEqual(r.returncode, 0, r.stderr)
        text = (self.tree / "AGENTS.md").read_text()
        start = text.index("1. **Depth is fixed.**")
        return text, text[start:text.index("\n2. **", start)]

    def test_rule_1_allows_comm_and_show_me_on_both_sides(self):
        for side in ("hl", "peer"):
            with self.subTest(side=side):
                text, rule = self.rule_1(side)
                self.assertIn("`comm/<seat>/`", rule)
                self.assertIn("`show-me/`", rule)
                self.assertIn("`.md`", rule)
                self.assertNotIn("except `show-me/`", rule)
                self.assertRegex(text, r"(?m)^│   │   └── comm/<seat>/ +# ")


class CollectBase(Base):
    def setUp(self):
        super().setUp()
        self.tree = self.tmp / "lmf"
        self.build_clean()
        self.add_comm(GOOD, GOOD_TEXT)
        self.comm = self.tmp / "comm"
        self.comm.mkdir()
        self.walls = self.tmp / "walled-paths"
        self.walls.write_text("# synthetic\n/nowhere/beta-pm\nworkspace:wA\n")
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.collector = COLLECT

    def add_comm(self, rel, text="# Note\n"):
        p = self.write(rel, text)
        for q in [p, *p.parents]:
            if q == self.tree:
                break
            os.utime(q, (OLD, OLD))
        return p

    def env(self, **extra):
        env = {k: v for k, v in os.environ.items()
               if k not in ("COMM_DIR", "SESSION_LANE_WALLS")}
        env.update({"HOME": str(self.home), "COMM_DIR": str(self.comm),
                    "SESSION_LANE_WALLS": str(self.walls),
                    "PUSH_GUARD_PATTERNS": str(FAKE_PATTERNS)})
        for k, v in extra.items():
            if v is None:
                env.pop(k, None)
            else:
                env[k] = v
        return env

    def collect(self, *extra, tree=None, cwd=None, **env):
        args = [sys.executable, str(self.collector), str(tree or self.tree),
                "--planes", str(self.planes), "--terms", str(self.terms), *extra]
        return subprocess.run(args, capture_output=True, text=True, env=self.env(**env),
                              cwd=cwd, timeout=60)

    def tree_state(self):
        """Every entry in the tree with its bytes (files) or link target: a source never moves."""
        out = {}
        for rel in listing(self.tree):
            p = self.tree / rel.rstrip("/")
            if p.is_symlink():
                out[rel] = ("link", os.readlink(p))
            elif p.is_file():
                out[rel] = ("file", p.read_bytes(), os.lstat(p).st_mtime_ns)
            else:
                out[rel] = ("dir",)
        return out

    def target(self, seat="alpha-pm", name="2026.12.22 a Weekly Plan.md"):
        return self.comm / seat / name

    def shown(self, seat="alpha-pm", name="2026.12.22 a Weekly Plan.md"):
        """The target as a `copied:` or `exists:` line prints it: on the comm folder's real path."""
        return Path(os.path.realpath(self.comm)) / seat / name

    def assertNothingCopied(self):
        self.assertEqual(listing(self.comm), [])


class TestCollectComm(CollectBase):
    def test_copies_a_clean_file(self):
        before = self.tree_state()
        r = self.collect()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.target().read_text(), GOOD_TEXT)
        self.assertEqual(stat.S_IMODE(os.lstat(self.target()).st_mode), 0o600)
        self.assertIn(f"copied: {GOOD} -> {self.shown()}\n", r.stdout)
        self.assertEqual(listing(self.comm), ["alpha-pm/", "alpha-pm/2026.12.22 a Weekly Plan.md"])
        self.assertEqual(self.tree_state(), before)  # never deletes, moves or edits a source

    def test_only_comm_files_are_copied(self):
        r = self.collect()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual([ln for ln in r.stdout.splitlines() if ln], [
            f"copied: {GOOD} -> {self.shown()}"])

    def test_second_run_skips_the_existing_target(self):
        self.assertEqual(self.collect().returncode, 0)
        mtime = os.lstat(self.target()).st_mtime_ns
        before = self.tree_state()
        r = self.collect()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn(f"exists: {GOOD} -> {self.shown()}", r.stdout)
        self.assertNotIn("copied:", r.stdout)
        self.assertEqual(os.lstat(self.target()).st_mtime_ns, mtime)
        self.assertEqual(self.tree_state(), before)

    def test_existing_target_with_other_bytes_is_never_overwritten(self):
        self.target().parent.mkdir()
        self.target().write_text("the owner's own text\n")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(self.target().read_text(), "the owner's own text\n")
        self.assertIn(f"skipped: {GOOD}: ", r.stdout)

    def test_existing_link_at_the_target_name_is_never_followed(self):
        self.target().parent.mkdir()
        elsewhere = self.tmp / "elsewhere.md"
        os.symlink(elsewhere, self.target())
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertFalse(elsewhere.exists())
        self.assertTrue(self.target().is_symlink())

    def test_walled_seat_by_name(self):
        for entry in ("/somewhere/else/alpha-pm", "/somewhere/else/ALPHA-PM/",
                      "/somewhere/else/alpha-*"):
            with self.subTest(entry=entry):
                self.walls.write_text(f"{entry}\n")
                r = self.collect()
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn(f"skipped: {GOOD}: ", r.stdout)
                self.assertIn("walled", r.stdout)
                self.assertNothingCopied()  # not even the seat folder

    def test_walled_seat_by_path(self):
        for entry in (str(self.comm), f"{self.comm}/", f"{self.comm}/alpha-pm/sub/..",
                      str(self.tmp), f"{self.tmp}/c*"):
            with self.subTest(entry=entry):
                self.walls.write_text(f"{entry}\n")
                r = self.collect()
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn("walled", r.stdout)
                self.assertNothingCopied()

    def test_walled_by_a_path_through_a_linked_parent(self):
        real = self.tmp / "real"
        real.mkdir()
        self.comm.rmdir()
        (real / "comm").mkdir()
        os.symlink(real, self.tmp / "via")
        self.comm = self.tmp / "via" / "comm"
        self.walls.write_text(f"{real}/comm\n")  # the wall names the real path only
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("walled", r.stdout)
        self.assertEqual(listing(real), ["comm/"])

    def test_wall_entry_with_a_tilde_is_expanded(self):
        # Input class 4, in the wall list: `~` is the (fake) HOME.
        self.comm.rmdir()
        self.comm = self.home / "comm"
        self.comm.mkdir()
        self.walls.write_text("~/comm\n")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("walled", r.stdout)

    def test_wall_glob_that_matches_nothing_walls_nothing_else(self):
        # Input class 8.
        self.walls.write_text(f"{self.tmp}/no-such-*\n/nowhere/zz*\n")
        r = self.collect()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue(self.target().is_file())

    def test_missing_wall_list_refuses_every_seat(self):
        self.walls.unlink()
        r = self.collect()
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    @unittest.skipIf(os.geteuid() == 0, "root reads a mode-000 file")
    def test_unreadable_wall_list_refuses_every_seat(self):
        os.chmod(self.walls, 0)
        r = self.collect()
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_wall_list_with_a_relative_entry_refuses_every_seat(self):
        # Input class 5, in the wall list.
        self.walls.write_text("Code/somewhere\n")
        r = self.collect()
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_wall_list_path_defaults_under_home(self):
        r = self.collect(SESSION_LANE_WALLS=None)  # ~/.config/... in the fake HOME: missing
        self.assertCannotRun(r, "exchange-collect-comm")
        default = self.home / ".config" / "session-lane" / "walled-paths"
        default.parent.mkdir(parents=True)
        default.write_text("/nowhere/beta-pm\n")
        r = self.collect(SESSION_LANE_WALLS=None)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue(self.target().is_file())

    def test_wall_list_path_with_a_tilde_is_expanded(self):
        (self.home / "walls").write_text("/nowhere/beta-pm\n")
        r = self.collect(SESSION_LANE_WALLS="~/walls")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_comm_dir_with_a_tilde_is_refused_as_not_absolute(self):
        # Input class 4: as factory-machine, COMM_DIR must be absolute.
        r = self.collect(COMM_DIR="~/comm")
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertFalse((self.home / "comm").exists())

    def test_relative_comm_dir_is_refused(self):
        r = self.collect(COMM_DIR="comm", cwd=self.tmp)
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_comm_dir_defaults_as_factory_machine(self):
        default = self.home / "Dropbox" / "remote-work" / "comm"
        default.mkdir(parents=True)
        r = self.collect(COMM_DIR=None)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue((default / "alpha-pm" / "2026.12.22 a Weekly Plan.md").is_file())

    def test_missing_comm_root_is_refused(self):
        self.comm.rmdir()
        r = self.collect()
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertFalse(self.comm.exists())

    def test_linked_comm_root_is_refused(self):
        real = self.tmp / "real-comm"
        real.mkdir()
        self.comm.rmdir()
        os.symlink(real, self.comm)
        r = self.collect()
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertEqual(listing(real), [])

    def test_dangling_link_as_comm_root_is_refused(self):
        # Input class 1, at the comm root.
        self.comm.rmdir()
        os.symlink(self.tmp / "nowhere", self.comm)
        r = self.collect()
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertFalse((self.tmp / "nowhere").exists())

    @unittest.skipIf(os.geteuid() == 0, "root reads a mode-000 folder")
    def test_comm_root_under_an_unreadable_parent_is_refused(self):
        # Input class 7.
        parent = self.tmp / "shut"
        parent.mkdir()
        self.comm.rmdir()
        self.comm = parent / "comm"
        self.comm.mkdir()
        os.chmod(parent, 0)
        self.addCleanup(os.chmod, parent, 0o755)
        r = self.collect()
        self.assertCannotRun(r, "exchange-collect-comm")

    def test_linked_seat_folder_is_never_followed(self):
        # Input class 3, at the target: the seat folder is a link to a folder.
        real = self.tmp / "real-seat"
        real.mkdir()
        os.symlink(real, self.comm / "alpha-pm")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(f"skipped: {GOOD}: ", r.stdout)
        self.assertEqual(listing(real), [])

    def test_seat_link_loop_is_never_followed(self):
        # Input class 2, at the target.
        os.symlink("alpha-pm", self.comm / "alpha-pm")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(f"skipped: {GOOD}: ", r.stdout)

    def test_dangling_seat_link_is_never_followed(self):
        # Input class 1, at the target.
        os.symlink(self.tmp / "nowhere", self.comm / "alpha-pm")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertFalse((self.tmp / "nowhere").exists())

    def test_held_back_comm_file_is_not_copied_and_fails_the_run(self):
        self.add_comm(f"{SEAT_DIR}/notes.md")
        os.symlink("2026.12.22 a Weekly Plan.md", self.tree / SEAT_DIR / "2026.12.22 b Link.md")
        before = self.tree_state()
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertTrue(self.target().is_file())  # the clean one still comes in
        self.assertFalse(self.target(name="notes.md").exists())
        self.assertFalse(self.target(name="2026.12.22 b Link.md").exists())
        self.assertIn("2 entries under comm/ held back", r.stderr)
        self.assertEqual(self.tree_state(), before)

    def test_defects_elsewhere_do_not_hold_back_a_clean_comm_file(self):
        self.write("to-hl/data/stray.txt")  # rule 1 and 2, outside comm/
        r = self.collect()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue(self.target().is_file())

    def test_name_with_quote_and_spaces_in_a_spaced_tree(self):
        # Input class 6, in the source path, the tree path and the comm path.
        top = self.tmp / "peer trees 'x'"
        top.mkdir()
        self.tree = self.tree.rename(top / "lmf")
        name = "2026.12.22 b Ada's Plan for the Week.md"
        self.add_comm(f"{SEAT_DIR}/{name}", "# Plan\n")
        self.comm = self.comm.rename(self.tmp / "comm \"folder\"")
        r = self.collect()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.target(name=name).read_text(), "# Plan\n")

    def test_relative_tree_path(self):
        # Input class 5: the tree named relative to the working folder.
        r = self.collect(tree=Path("lmf"), cwd=self.tmp)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue(self.target().is_file())

    def test_tree_path_with_a_tilde_is_expanded(self):
        # Input class 4: the tree argument as `~/lmf`.
        self.tree = self.tree.rename(self.home / "lmf")
        r = self.collect(tree="~/lmf")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue(self.target().is_file())

    def test_linked_tree_root_is_refused(self):
        link = self.tmp / "link-tree"
        os.symlink(self.tree, link)
        r = self.collect("--peer", "lmf", tree=link)
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_linked_comm_root_with_trailing_slashes_is_refused(self):
        # Input class 3 (rework r4): `link/` makes the kernel resolve the link before O_NOFOLLOW
        # sees the last part, so the slash-free form is what must be judged.
        real = self.tmp / "real-comm"
        real.mkdir()
        self.comm.rmdir()
        os.symlink(real, self.comm)
        for slashes in ("/", "//"):
            with self.subTest(slashes=slashes):
                r = self.collect(COMM_DIR=str(self.comm) + slashes)
                self.assertCannotRun(r, "exchange-collect-comm")
                self.assertIn("a link", r.stderr)
                self.assertEqual(listing(real), [])

    def test_linked_tree_with_a_trailing_slash_is_refused(self):
        # Input class 3 (rework r4), at the tree, as the SKILL writes it: `~/exchange/lmf/`.
        link = self.tmp / "link-tree"
        os.symlink(self.tree, link)
        r = self.collect("--peer", "lmf", tree=str(link) + "/")
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertIn("a link", r.stderr)
        self.assertNothingCopied()

    def test_linked_comm_root_with_a_trailing_dot_is_refused(self):
        # Ruling 1146: `link/.` resolves the link as a middle part, as a trailing slash does.
        real = self.tmp / "real-comm"
        real.mkdir()
        self.comm.rmdir()
        os.symlink(real, self.comm)
        for tail in ("/.", "/./"):
            with self.subTest(tail=tail):
                r = self.collect(COMM_DIR=str(self.comm) + tail)
                self.assertCannotRun(r, "exchange-collect-comm")
                self.assertIn("not in normal form", r.stderr)
                self.assertEqual(listing(real), [])

    def test_linked_tree_with_a_trailing_dot_is_refused(self):
        link = self.tmp / "link-tree"
        os.symlink(self.tree, link)
        for tail in ("/.", "/./"):
            with self.subTest(tail=tail):
                r = self.collect("--peer", "lmf", tree=str(link) + tail)
                self.assertCannotRun(r, "exchange-collect-comm")
                # The collector's own guard, before the tree is opened or linted: the lint's
                # later refusal of a linked tree is not what this test relies on.
                self.assertIn("not in normal form", r.stderr)
                self.assertNotIn("pull check", r.stderr)
                self.assertNothingCopied()

    def test_paths_not_in_normal_form_are_refused(self):
        # Ruling 1146: a `.`, `..` or `//` part is refused, even where it names a real folder.
        (self.tmp / "sub").mkdir()
        for comm in (f"{self.tmp}/./comm", f"{self.tmp}/sub/../comm", f"{self.tmp}//comm"):
            with self.subTest(comm=comm):
                r = self.collect(COMM_DIR=comm)
                self.assertCannotRun(r, "exchange-collect-comm")
                self.assertIn("not in normal form", r.stderr)
                self.assertNothingCopied()
        for tree in (f"{self.tmp}/./lmf", f"{self.tmp}/sub/../lmf", f"{self.tmp}//lmf"):
            with self.subTest(tree=tree):
                r = self.collect("--peer", "lmf", tree=tree)
                self.assertCannotRun(r, "exchange-collect-comm")
                self.assertIn("not in normal form", r.stderr)
                self.assertNothingCopied()

    def test_tree_given_as_the_working_folder(self):
        # Input class 5: `.` inside the tree is the tree itself, not a link.
        r = self.collect("--peer", "lmf", tree=".", cwd=self.tree)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue(self.target().is_file())

    def test_comm_root_link_loop_with_a_trailing_slash_is_refused(self):
        # Input class 2 (rework r4): a loop given as `loop/`.
        self.comm.rmdir()
        os.symlink("comm", self.comm)
        r = self.collect(COMM_DIR=str(self.comm) + "/")
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertIn("a link", r.stderr)

    def test_relative_tree_with_a_trailing_slash(self):
        # Input class 5 (rework r4): `lmf/` relative to the working folder still works.
        r = self.collect(tree="lmf/", cwd=self.tmp)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue(self.target().is_file())

    def test_real_comm_root_and_tree_with_trailing_slashes_still_work(self):
        r = self.collect(tree=str(self.tree) + "/", COMM_DIR=str(self.comm) + "//")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.target().read_text(), GOOD_TEXT)
        self.assertIn(f"copied: {GOOD} -> {self.shown()}\n", r.stdout)

    def test_two_seats_and_a_walled_one(self):
        other = "to-hl/artifacts/beta/comm/Ada/2026.12.22 a Decision Sheet.md"
        self.add_comm(other, "# Decide\n")
        self.walls.write_text("/x/Ada\n")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertTrue(self.target().is_file())
        self.assertFalse((self.comm / "Ada").exists())
        self.assertIn(f"skipped: {other}: ", r.stdout)


ADA = "to-hl/artifacts/beta/comm/Ada/2026.12.22 a Decision Sheet.md"
SECOND = f"{SEAT_DIR}/2026.12.22 b Second Plan.md"


class ActOnFirstCopied(io.StringIO):
    """The collector's stdout; runs `act` once, right after the first `copied:` line: a seam
    between two copies, with no race."""

    def __init__(self, act):
        super().__init__()
        self.act = act

    def write(self, text):
        n = super().write(text)
        if self.act and text.startswith("copied:"):
            act, self.act = self.act, None
            act()
        return n


class TestWallNamesEveryForm(CollectBase):
    """The name rule reads the last part of a wall entry as written, after `~` expansion and with
    its links resolved (rework r1): a listed link to `<dir>/Ada` walls the seat Ada."""

    def setUp(self):
        super().setUp()
        self.add_comm(ADA, "# Decide\n")

    def assertAdaWalled(self, r, why="walled"):
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(f"skipped: {ADA}: ", r.stdout)
        self.assertIn(why, r.stdout)
        self.assertFalse((self.comm / "Ada").exists())
        self.assertTrue(self.target().is_file())  # the seat alpha-pm is not walled

    def test_wall_entry_that_links_to_an_ada_folder(self):
        # Input classes 3 (a link to a folder), 1 (a dangling link) and 6 (spaces and a quote).
        (self.tmp / "d" / "Ada").mkdir(parents=True)
        for folder, to in (("w", self.tmp / "d" / "Ada"), ("w2", self.tmp / "gone" / "Ada"),
                           ("it's a \"wall\"", self.tmp / "d" / "Ada")):
            with self.subTest(folder=folder, to=to):
                (self.tmp / folder).mkdir()
                os.symlink(to, self.tmp / folder / "notes")
                self.walls.write_text(f"{self.tmp / folder / 'notes'}\n")
                self.assertAdaWalled(self.collect())
                shutil.rmtree(self.comm / "alpha-pm")

    def test_wall_entry_with_a_tilde_that_links_to_an_ada_folder(self):
        # Input class 4: `~/notes` in the fake HOME, a link to `<dir>/Ada`.
        (self.tmp / "d" / "Ada").mkdir(parents=True)
        os.symlink(self.tmp / "d" / "Ada", self.home / "notes")
        self.walls.write_text("~/notes\n")
        self.assertAdaWalled(self.collect())

    def test_wall_listed_through_a_linked_parent(self):
        # `<dir>/x/lnk/..` names `<dir>/y/Ada` once `lnk` is resolved, though its text says `x`.
        (self.tmp / "x").mkdir()
        (self.tmp / "y" / "Ada" / "deep").mkdir(parents=True)
        os.symlink(self.tmp / "y" / "Ada" / "deep", self.tmp / "x" / "lnk")
        self.walls.write_text(f"{self.tmp}/x/lnk/..\n")
        self.assertAdaWalled(self.collect())

    def test_wall_path_listed_through_a_linked_parent(self):
        # The path rule: the comm folder listed through a link above it walls every seat.
        os.symlink(self.tmp, self.tmp / "via")
        self.walls.write_text(f"{self.tmp}/via/comm\n")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("walled", r.stdout)
        self.assertNothingCopied()

    def test_wall_entry_in_a_link_loop_walls_in_doubt(self):
        # Input class 2: a loop names no folder, so its real last part is unknown: doubt walls.
        os.symlink(self.tmp / "loop", self.tmp / "loop")
        self.walls.write_text(f"{self.tmp}/loop\n")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("cannot be resolved", r.stdout)
        self.assertNothingCopied()

    @unittest.skipIf(os.geteuid() == 0, "root searches a mode-000 folder")
    def test_wall_entry_under_an_unreadable_parent_walls_in_doubt(self):
        # Input class 7: whether `shut/notes` is a link to `<dir>/Ada` cannot be read.
        (self.tmp / "shut").mkdir()
        os.chmod(self.tmp / "shut", 0)
        self.addCleanup(os.chmod, self.tmp / "shut", 0o755)
        self.walls.write_text(f"{self.tmp}/shut/notes\n")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("cannot be resolved", r.stdout)
        self.assertNothingCopied()

    def test_missing_wall_entry_walls_only_by_its_name(self):
        # A listed path that is not there resolves to itself; it walls no other seat.
        self.walls.write_text(f"{self.tmp}/gone/Ada\n")
        self.assertAdaWalled(self.collect())

    def test_wall_entry_up_from_a_missing_part_into_a_loop_walls_in_doubt(self):
        # Input class 2 (I-1187): `missing/..` steps back to `<dir>`, then `loop` loops. A
        # resolution that falls back to lenient realpath once `missing` is not found leaves the
        # loop unresolved and returns a path; doubt must wall every seat instead.
        os.symlink(self.tmp / "loop", self.tmp / "loop")
        self.walls.write_text(f"{self.tmp}/missing/../loop/x\n")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("cannot be resolved", r.stdout)
        self.assertNothingCopied()

    def test_wall_entry_through_a_link_into_a_loop_past_a_missing_part_walls_in_doubt(self):
        # Input classes 1 and 2: a dangling link whose target steps up from a missing part into
        # a loop.
        os.symlink(self.tmp / "loop", self.tmp / "loop")
        (self.tmp / "w").mkdir()
        os.symlink("../gone/../loop", self.tmp / "w" / "notes")
        self.walls.write_text(f"{self.tmp}/w/notes\n")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("cannot be resolved", r.stdout)
        self.assertNothingCopied()

    def test_wall_entry_through_a_file_walls_in_doubt(self):
        # A part on the way that is a file, not a folder: the path names nothing that can be
        # resolved, and that is not a plainly missing part, so doubt walls every seat.
        (self.tmp / "plain.txt").write_text("x\n")
        self.walls.write_text(f"{self.tmp}/plain.txt/Ada\n")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("cannot be resolved", r.stdout)
        self.assertNothingCopied()

    def test_plainly_missing_wall_path_walls_by_its_own_forms_only(self):
        # Control (I-1187): missing parts with no link on the way, `..` past one included, wall
        # by their own last part only; the seat alpha-pm is copied.
        for entry in (f"{self.tmp}/missing/deeper/Ada", f"{self.tmp}/missing/../gone/Ada"):
            with self.subTest(entry=entry):
                self.walls.write_text(f"{entry}\n")
                self.assertAdaWalled(self.collect())
                shutil.rmtree(self.comm / "alpha-pm")

    def test_wall_entry_with_a_relative_link_to_an_ada_folder(self):
        # Input class 5: a relative link target is read from the link's own folder.
        (self.tmp / "d" / "Ada").mkdir(parents=True)
        (self.tmp / "w").mkdir()
        os.symlink("../d/Ada", self.tmp / "w" / "notes")
        self.walls.write_text(f"{self.tmp}/w/notes\n")
        self.assertAdaWalled(self.collect())


class TestHeldCommRoot(CollectBase):
    """The path rule is judged on the comm folder the run holds open, not on whatever its path
    names later (rework r1). Run in process, so a seam can move the folder between the open and
    the check without a race."""

    def setUp(self):
        super().setUp()
        self.cc = collector_module()
        self.real1 = self.tmp / "real1"
        self.real2 = self.tmp / "real2"
        for real in (self.real1, self.real2):
            (real / "comm").mkdir(parents=True)
        self.comm.rmdir()
        os.symlink(self.real1, self.tmp / "via")  # a link above the comm folder is allowed
        self.comm = self.tmp / "via" / "comm"
        self.real_comm = Path(os.path.realpath(self.real1 / "comm"))
        self.first, self.second = Path(GOOD).name, Path(SECOND).name

    def add_second(self):
        self.add_comm(SECOND, "# Second\n")

    def assertStoppedAfterFirst(self, code, out, err):
        """Exit 2 after the first file of the seat: the second is copied nowhere."""
        self.assertEqual(code, 2, out + err)
        self.assertIn("nothing more copied", err)
        self.assertNotIn(SECOND, out)
        found = [p for p in listing(self.tmp) if p.endswith(self.second)]
        self.assertEqual([p for p in found if not p.startswith("lmf/")], [])

    def main(self, out=None, **env):
        argv = [str(self.tree), "--planes", str(self.planes), "--terms", str(self.terms)]
        out, err = out or io.StringIO(), io.StringIO()
        with mock.patch.dict(os.environ, self.env(**env), clear=True), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = self.cc.main(argv)
        return code, out.getvalue(), err.getvalue()

    def test_control_copies_through_a_linked_parent(self):
        code, out, err = self.main()
        self.assertEqual(code, 0, out + err)
        self.assertTrue((self.real1 / "comm" / "alpha-pm" / Path(GOOD).name).is_file())

    def test_comm_folder_moved_between_open_and_check_copies_nothing(self):
        checked = self.cc.checked

        def check_then_move(*a):
            got = checked(*a)
            os.unlink(self.tmp / "via")  # the path now names real2/comm; the run holds real1's
            os.symlink(self.real2, self.tmp / "via")
            return got

        with mock.patch.object(self.cc, "checked", check_then_move):
            code, out, err = self.main()
        self.assertEqual(code, 2, out + err)
        self.assertIn("nothing copied", err)
        self.assertEqual(listing(self.real1 / "comm"), [])
        self.assertEqual(listing(self.real2 / "comm"), [])

    def test_held_path_other_than_the_resolved_path_copies_nothing(self):
        with mock.patch.object(self.cc, "held_path", lambda fd: str(self.real2 / "comm")):
            code, out, err = self.main()
        self.assertEqual(code, 2, out + err)
        self.assertEqual(listing(self.real1 / "comm"), [])

    def test_unreadable_held_path_copies_nothing(self):
        def refuse(fd):
            raise PermissionError(13, "Permission denied")

        with mock.patch.object(self.cc, "held_path", refuse):
            code, out, err = self.main()
        self.assertEqual(code, 2, out + err)
        self.assertIn("nothing copied", err)
        self.assertEqual(listing(self.real1 / "comm"), [])

    def test_walled_real_path_of_the_held_folder(self):
        # A wall on the real folder walls a seat reached through the linked parent.
        self.walls.write_text(f"{self.real1}/comm\n")
        code, out, err = self.main()
        self.assertEqual(code, 1, out + err)
        self.assertIn("walled", out)
        self.assertEqual(listing(self.real1 / "comm"), [])

    def test_held_root_is_judged_again_before_each_copy(self):
        # The held path changes after the first copy's line: the second seat is not opened.
        self.add_comm(ADA, "# Decide\n")
        opened, moved, real_held, real_open = [], [], self.cc.held_path, self.cc.open_seat

        def held_path(fd):
            return str(self.real2 / "comm") if moved else real_held(fd)

        def open_seat(root_fd, seat):
            opened.append(seat)
            return real_open(root_fd, seat)

        with mock.patch.object(self.cc, "held_path", held_path), \
                mock.patch.object(self.cc, "open_seat", open_seat):
            code, out, err = self.main(out=ActOnFirstCopied(lambda: moved.append(1)))
        self.assertEqual(code, 2, out + err)
        self.assertIn("nothing more copied", err)
        self.assertEqual(opened, ["alpha-pm"])
        self.assertEqual(listing(self.real1 / "comm"), ["alpha-pm/", f"alpha-pm/{Path(GOOD).name}"])
        self.assertEqual(listing(self.real2 / "comm"), [])

    def test_linked_comm_root_with_a_trailing_slash_under_a_linked_parent_is_refused(self):
        # Rework r4: the link above the comm folder stays allowed, the comm folder as a link
        # stays refused when given as `via/` (the link itself, with a trailing slash).
        os.unlink(self.tmp / "via")
        os.symlink(self.real1 / "comm", self.tmp / "via")
        code, out, err = self.main(COMM_DIR=str(self.tmp / "via") + "/")
        self.assertEqual(code, 2, out + err)
        self.assertEqual(listing(self.real1 / "comm"), [])

    def test_control_with_a_trailing_slash_copies_through_a_linked_parent(self):
        code, out, err = self.main(COMM_DIR=str(self.comm) + "/")
        self.assertEqual(code, 0, out + err)
        self.assertTrue((self.real1 / "comm" / "alpha-pm" / Path(GOOD).name).is_file())
        self.assertIn(f"-> {self.real_comm / 'alpha-pm' / Path(GOOD).name}\n", out)

    def test_printed_target_is_the_held_real_path(self):
        # COMM_DIR sits under a linked parent (`via`): the line names where the file now is.
        code, out, err = self.main()
        self.assertEqual(code, 0, out + err)
        self.assertIn(f"copied: {GOOD} -> {self.real_comm / 'alpha-pm' / self.first}\n", out)
        self.assertNotIn(str(self.tmp / "via"), out)

    def test_seat_folder_renamed_between_two_files_of_one_seat(self):
        # The seam: the first `copied:` line is written, then the seat folder moves away.
        self.add_second()
        moved = self.real1 / "comm" / "moved"
        out = ActOnFirstCopied(lambda: os.rename(self.real1 / "comm" / "alpha-pm", moved))
        code, text, err = self.main(out=out)
        self.assertStoppedAfterFirst(code, text, err)
        self.assertEqual(listing(self.real1 / "comm"), ["moved/", f"moved/{self.first}"])

    def test_seat_folder_replaced_between_two_files_of_one_seat(self):
        # Moved away and a new folder made at its name: the open folder is not the one there.
        self.add_second()
        seat = self.real1 / "comm" / "alpha-pm"

        def replace():
            os.rename(seat, self.real1 / "comm" / "moved")
            seat.mkdir()

        code, text, err = self.main(out=ActOnFirstCopied(replace))
        self.assertStoppedAfterFirst(code, text, err)
        self.assertEqual(listing(self.real1 / "comm"),
                         ["alpha-pm/", "moved/", f"moved/{self.first}"])

    def test_seat_folder_moved_during_a_copy_prints_no_copied_line(self):
        # The check after the copy: the file landed where the folder now is, not at the path a
        # `copied:` line would name, so no such line is printed and the run stops.
        self.add_second()
        real_copy, moved = self.cc.copy_one, self.real1 / "comm" / "moved"

        def copy_then_move(*a):
            got = real_copy(*a)
            os.rename(self.real1 / "comm" / "alpha-pm", moved)
            return got

        with mock.patch.object(self.cc, "copy_one", copy_then_move):
            code, out, err = self.main()
        self.assertEqual(code, 2, out + err)
        self.assertIn("nothing more copied", err)
        self.assertIn(f"after {GOOD}: copied in that folder", err)
        self.assertNotIn("copied:", out)
        self.assertEqual(listing(self.real1 / "comm"), ["moved/", f"moved/{self.first}"])

    def test_two_files_of_one_seat_control(self):
        self.add_second()
        code, out, err = self.main()
        self.assertEqual(code, 0, out + err)
        self.assertEqual(listing(self.real1 / "comm"),
                         ["alpha-pm/", f"alpha-pm/{self.first}", f"alpha-pm/{self.second}"])
        self.assertIn(f"copied: {SECOND} -> {self.real_comm / 'alpha-pm' / self.second}\n", out)

    def test_linked_comm_root_is_still_refused(self):
        os.unlink(self.tmp / "via")
        os.symlink(self.real1 / "comm", self.tmp / "via")
        self.comm = self.tmp / "via"
        code, out, err = self.main()
        self.assertEqual(code, 2, out + err)
        self.assertEqual(listing(self.real1 / "comm"), [])


def nfd(text):
    return unicodedata.normalize("NFD", text)


class TestWallUnicodeForms(CollectBase):
    """Walls and seat paths are compared in NFC (rework r2): a wall written in NFD walls a
    folder whose path is in NFC, and the other way round."""

    def test_nfd_wall_name_walls_an_nfc_seat_name(self):
        # Seats are ASCII by factory-machine's rule, so the name rule is driven in process.
        cc = collector_module()
        seat = "Ad\u00e9"
        for wall in (f"/x/{nfd(seat)}", f"/x/{nfd(seat).upper()}", f"/x/{nfd('Ad')}*"):
            with self.subTest(wall=ascii(wall)):
                self.assertIsNotNone(cc.walled(seat, [f"/c/{seat}"], [(wall, wall)]))
        self.assertIsNone(cc.walled(seat, [f"/c/{seat}"], [("/x/Ade", "/x/Ade")]))

    def test_nfd_wall_path_walls_an_nfc_comm_folder(self):
        # Input class 6 too: a quote and a space in the folder above the comm folder.
        self.comm.rmdir()
        for spelled, listed in (("caf\u00e9 'n' co", nfd("caf\u00e9 'n' co")),
                                (nfd("Caf\u00e9"), "Caf\u00e9")):
            with self.subTest(spelled=ascii(spelled)):
                self.comm = self.tmp / spelled / "comm"
                self.comm.mkdir(parents=True)
                self.walls.write_text(f"{self.tmp}/{listed}/comm\n")
                r = self.collect()
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn("walled", r.stdout)
                self.assertNothingCopied()


class TestWallGlobs(CollectBase):
    """A glob in a wall entry cannot be stepped past (rework r2): in a middle part, in the last
    part in another case, and listed through a linked parent."""

    def assertWalled(self, entry):
        self.walls.write_text(f"{entry}\n")
        r = self.collect()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(f"skipped: {GOOD}: ", r.stdout)
        self.assertIn("walled", r.stdout)
        self.assertNothingCopied()

    def test_glob_in_a_middle_part(self):
        for entry in (f"{self.tmp.parent}/{self.tmp.name[:9]}*/comm",  # the path rule
                      f"{self.tmp}/c?mm/alpha-pm", "/x/*/alpha-pm",    # the name rule
                      f"{self.tmp.parent}/*/comm/alpha-pm"):
            with self.subTest(entry=entry):
                self.assertWalled(entry)

    def test_glob_in_the_last_part_in_another_case(self):
        for entry in ("/x/ALPHA-*", "/x/Alpha-P?", "/x/alpha-[P]M", "/x/*-PM"):
            with self.subTest(entry=entry):
                self.assertWalled(entry)

    def test_glob_listed_through_a_linked_parent(self):
        # Input class 3: `via` is a link to the folder that holds the comm folder.
        os.symlink(self.tmp, self.tmp / "via")
        for entry in (f"{self.tmp}/via/c*", f"{self.tmp}/via/c?mm/", f"{self.tmp}/via/*/alpha-pm",
                      f"{self.tmp}/via/[c]omm/alpha-pm/sub/.."):
            with self.subTest(entry=entry):
                self.assertWalled(entry)

    def test_glob_on_the_real_path_through_a_linked_comm_dir(self):
        # COMM_DIR is named through a linked parent; the glob names the real folder.
        os.symlink(self.tmp, self.tmp / "via")
        self.comm = self.tmp / "via" / "comm"
        self.assertWalled(f"{self.tmp}/co*")


class TestCollectReadsThePullCheck(CollectBase):
    """The collector reads its pull check's output as the SKILL tells the hub to: a copy of the
    skill whose exchange-pull-check is a fake that prints and exits as told."""

    def setUp(self):
        super().setUp()
        skills = self.tmp / "skills"
        bin_copy = copy_skill(skills)
        shutil.copytree(FACTORY_MACHINE.parents[1], skills / "factory-machine",
                        ignore=shutil.ignore_patterns("test", "__pycache__"))
        (bin_copy / "exchange-pull-check").write_text(FAKE_PULL_CHECK)
        self.collector = bin_copy / "exchange-collect-comm"

    def fake(self, stdout="", code=0, stderr="", grow=None):
        env = {"FAKE_PC_STDOUT": stdout, "FAKE_PC_EXIT": str(code), "FAKE_PC_STDERR": stderr}
        if grow:
            env["FAKE_PC_GROW"] = grow
        return self.collect(**env)

    def test_clean_answer_copies(self):
        r = self.fake(f"{TAKE_IN}{GOOD}\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue(self.target().is_file())

    def test_pull_check_exit_2_copies_nothing(self):
        r = self.fake(f"{TAKE_IN}{GOOD}\n", code=2)
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_other_exit_copies_nothing(self):
        for code in (3, 255):
            with self.subTest(code=code):
                r = self.fake(f"{TAKE_IN}{GOOD}\n", code=code)
                self.assertCannotRun(r, "exchange-collect-comm")
                self.assertNothingCopied()

    def test_unparsed_line_copies_nothing(self):
        r = self.fake(f"hello\n{TAKE_IN}{GOOD}\n")
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_defect_line_after_a_take_in_line_copies_nothing(self):
        r = self.fake(f"{TAKE_IN}{GOOD}\nrule 1: to-hl/x: bad\n", code=1,
                      stderr=XLIB.PULL_CHECK_DEFECTS + "\n")
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_output_without_a_final_newline_copies_nothing(self):
        r = self.fake(f"{TAKE_IN}{GOOD}")
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_undecodable_take_in_line_copies_nothing(self):
        r = self.fake(f"{TAKE_IN}{GOOD}\n{TAKE_IN}to-hl/bad\\q\n")
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_stderr_text_on_exit_0_copies_nothing(self):
        r = self.fake(f"{TAKE_IN}{GOOD}\n", stderr="something went wrong\n")
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_exit_1_with_its_summary_copies(self):
        r = self.fake(f"rule 1: to-hl/data/stray.txt: bad\n{TAKE_IN}{GOOD}\n", code=1,
                      stderr=XLIB.PULL_CHECK_DEFECTS + "\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue(self.target().is_file())

    def test_exit_1_with_other_stderr_copies_nothing(self):
        r = self.fake(f"rule 1: to-hl/data/stray.txt: bad\n{TAKE_IN}{GOOD}\n", code=1,
                      stderr=XLIB.PULL_CHECK_DEFECTS + "\nmore\n")
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_exit_1_with_no_defect_line_copies_nothing(self):
        r = self.fake(f"{TAKE_IN}{GOOD}\n", code=1, stderr=XLIB.PULL_CHECK_DEFECTS + "\n")
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_exit_0_with_a_defect_line_copies_nothing(self):
        r = self.fake(f"rule 1: to-hl/x: bad\n{TAKE_IN}{GOOD}\n")
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_tree_changed_while_checked_copies_nothing(self):
        r = self.fake(f"{TAKE_IN}{GOOD}\n", grow=GOOD)  # the file grows during the check
        self.assertCannotRun(r, "exchange-collect-comm")
        self.assertNothingCopied()

    def test_take_in_outside_the_comm_shape_is_not_copied(self):
        (self.tree / GOOD).unlink()  # no comm file in the tree, so none is held back
        for rel in ("to-hl/artifacts/alpha/2026.11.25 a Weekly Report.md",
                    "to-hl/artifacts/alpha/comm/2026.12.22 a Weekly Plan.md",
                    "to-hl/gates/alpha/comm/alpha-pm/2026.12.22 a Weekly Plan.md",
                    "to-hl/artifacts/alpha/comm/alpha-pm/sub/2026.12.22 a Weekly Plan.md",
                    "to-hl/artifacts/alpha/comm/.x/2026.12.22 a Weekly Plan.md",
                    "to-hl/artifacts/alpha/comm/alpha-pm/notes.md",
                    "to-hl/artifacts/alpha/comm/alpha-pm/../alpha-pm/2026.12.22 a Weekly Plan.md"):
            with self.subTest(rel=rel):
                r = self.fake(f"{TAKE_IN}{rel}\n")
                if rel.startswith("to-hl/artifacts/alpha/comm/"):
                    # Under comm/ but not in the lint's shape: skipped, and the run fails.
                    self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                    self.assertEqual(r.stdout, f"skipped: {rel}: not a comm file in the shape "
                                               "the lint accepts\n")
                else:  # another kind of file: left alone
                    self.assertEqual((r.returncode, r.stdout), (0, ""), r.stderr)
                self.assertNothingCopied()

    def test_take_in_of_a_file_not_in_the_tree_is_skipped(self):
        rel = f"{SEAT_DIR}/2026.12.22 b Not There.md"
        r = self.fake(f"{TAKE_IN}{GOOD}\n{TAKE_IN}{rel}\n")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(f"skipped: {rel}: ", r.stdout)
        self.assertTrue(self.target().is_file())


class TestCopyOne(CollectBase):
    """`copy_one` in process: the checks made on the open source and target."""

    def setUp(self):
        super().setUp()
        self.cc = collector_module()
        self.src = self.tree / GOOD
        self.seen = self.cc.seen_of(os.lstat(self.src))  # as recorded before the lint ran
        self.tree_fd = os.open(self.tree, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, self.tree_fd)
        (self.comm / "alpha-pm").mkdir()
        self.seat_fd = os.open(self.comm / "alpha-pm", os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, self.seat_fd)

    def copy(self):
        return self.cc.copy_one(self.tree_fd, GOOD, self.seen, self.seat_fd, self.src.name)

    def test_copies(self):
        self.assertEqual(self.copy(), "copied")
        self.assertEqual(self.target().read_text(), GOOD_TEXT)

    def test_link_source_is_refused(self):
        real = self.tmp / "real.md"
        real.write_text(GOOD_TEXT)
        self.src.unlink()
        os.symlink(real, self.src)
        with self.assertRaises(self.cc.Skip):
            self.copy()
        self.assertFalse(self.target().exists())
        self.assertTrue(self.src.is_symlink())

    def test_linked_folder_on_the_source_path_is_refused(self):
        seat = self.tree / SEAT_DIR
        moved = seat.rename(self.tmp / "moved-seat")
        os.symlink(moved, seat)
        with self.assertRaises(self.cc.Skip):
            self.copy()
        self.assertFalse(self.target().exists())

    def test_size_change_between_lint_and_copy_is_refused(self):
        with open(self.src, "a") as fh:
            fh.write("added after the lint\n")
        with self.assertRaises(self.cc.Skip) as cm:
            self.copy()
        self.assertIn("size", str(cm.exception))
        self.assertFalse(self.target().exists())
        self.assertTrue(self.src.read_text().endswith("added after the lint\n"))

    def test_same_size_rewrite_between_lint_and_copy_is_refused(self):
        os.utime(self.src, None)  # same bytes count, a new mtime: not the file the lint passed
        with self.assertRaises(self.cc.Skip):
            self.copy()
        self.assertFalse(self.target().exists())

    def test_change_during_the_copy_removes_the_partial_target(self):
        real_read = self.cc.read_chunk
        grown = []

        def read_and_grow(fd, n=None):
            chunk = real_read(fd) if n is None else real_read(fd, n)
            if chunk and not grown:  # once: the file grows after its first chunk is read
                grown.append(True)
                with open(self.src, "a") as fh:
                    fh.write("grown\n")
            return chunk

        self.cc.read_chunk = read_and_grow
        self.addCleanup(setattr, self.cc, "read_chunk", real_read)
        with self.assertRaises(self.cc.Skip):
            self.copy()
        self.assertFalse(self.target().exists())
        self.assertTrue(self.src.exists())

    def test_pipe_source_is_refused_without_blocking(self):
        self.src.unlink()
        os.mkfifo(self.src)
        with self.assertRaises(self.cc.Skip):
            self.copy()
        self.assertFalse(self.target().exists())

    def test_existing_same_bytes_is_same(self):
        self.target().write_text(GOOD_TEXT)
        self.assertEqual(self.copy(), "same")

    def test_existing_other_bytes_is_refused(self):
        self.target().write_text("other\n")
        with self.assertRaises(self.cc.Skip):
            self.copy()
        self.assertEqual(self.target().read_text(), "other\n")

    # A source that yields more bytes than its checked size (a writer still appending in the
    # pulled tree), through the read_chunk seam: no race, and the extra is finite so the code
    # before the bound still ends.

    def bounded_reads(self, extra=3 << 20):
        """Replace read_chunk: the source yields its real bytes, then `extra` more. Returns the
        bytes handed out per inode and the target's size seen at each read."""
        real_read, src_ino = self.cc.read_chunk, os.lstat(self.src).st_ino
        log = {"read": {}, "target_sizes": [], "extra": extra}

        def fake(fd, n=None):
            want = self.cc.CHUNK if n is None else n
            t = self.target()
            log["target_sizes"].append(t.stat().st_size if t.exists() else 0)
            ino = os.fstat(fd).st_ino
            chunk = os.read(fd, want)
            if ino == src_ino and not chunk and log["extra"]:
                chunk = b"x" * min(want, log["extra"])
                log["extra"] -= len(chunk)
            log["read"][ino] = log["read"].get(ino, 0) + len(chunk)
            return chunk

        self.cc.read_chunk = fake
        self.addCleanup(setattr, self.cc, "read_chunk", real_read)
        return log

    def test_growing_source_writes_no_more_than_its_checked_size(self):
        log = self.bounded_reads()
        with self.assertRaises(self.cc.Skip) as cm:
            self.copy()
        self.assertIn("changed while it was copied", str(cm.exception))
        self.assertLessEqual(max(log["target_sizes"]), self.seen[1])
        self.assertLessEqual(log["read"][os.lstat(self.src).st_ino], self.seen[1] + 1)
        self.assertFalse(self.target().exists())
        self.assertEqual(self.src.read_text(), GOOD_TEXT)

    def test_growing_source_is_skipped_with_exit_1(self):
        log = self.bounded_reads()
        out = io.StringIO()
        env = self.env()
        with mock.patch.dict(os.environ, env, clear=True), contextlib.redirect_stdout(out):
            code = self.cc.main([str(self.tree), "--planes", str(self.planes),
                                 "--terms", str(self.terms)])
        self.assertEqual(code, 1, out.getvalue())
        self.assertIn(f"skipped: {GOOD}: it changed while it was copied", out.getvalue())
        self.assertLessEqual(max(log["target_sizes"]), self.seen[1])
        self.assertFalse(self.target().exists())

    def test_existing_longer_target_is_not_read_past_the_bound(self):
        self.target().write_bytes(GOOD_TEXT.encode() + b"y" * (3 << 20))
        log = self.bounded_reads(extra=0)
        with self.assertRaises(self.cc.Skip) as cm:
            self.copy()
        self.assertIn("other bytes", str(cm.exception))
        self.assertLessEqual(log["read"].get(os.lstat(self.target()).st_ino, 0),
                             self.seen[1] + 1)
        self.assertEqual(os.lstat(self.target()).st_size, self.seen[1] + (3 << 20))

    def test_growing_source_against_a_same_bytes_target_is_changed(self):
        self.target().write_text(GOOD_TEXT)
        log = self.bounded_reads()
        with self.assertRaises(self.cc.Skip) as cm:
            self.copy()
        self.assertIn("changed", str(cm.exception))
        self.assertLessEqual(log["read"][os.lstat(self.src).st_ino], self.seen[1] + 1)
        self.assertEqual(self.target().read_text(), GOOD_TEXT)


if __name__ == "__main__":
    unittest.main()
