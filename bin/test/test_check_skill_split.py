"""Tests for bin/check-skill-split.py. Run via bin/test/ci.sh.

Each test builds a real git repository: the base commit holds a large SKILL.md with rule
lines, and the working tree holds the split under test. The check reads the base through
`git show`, so a fake would only restate what that call returns.
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "check-skill-split.py"

OLD = """---
name: alpha
description: A long description that the split keeps as it is.
---

You MUST lock before you write.
Never reset the session to clear a refusal.
""" + "Filler prose that carries no rule at all.\n" * 60

CORE = """---
name: alpha
description: A long description that the split keeps as it is.
---

1. You MUST lock before you write.
2. Detail: `references/detail.md`.
"""

DETAIL = "# detail\n\n- Never reset the session to clear a refusal.\n"


def git(repo, *args):
    subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True,
                   stdin=subprocess.DEVNULL)


class SplitCheck(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="check-split-"))
        self.repo = self.tmp / "repo"
        self.make_repo(self.repo)

    def tearDown(self):
        for root, dirs, _ in os.walk(self.tmp):
            for d in dirs:
                try:
                    os.chmod(os.path.join(root, d), 0o700)
                except OSError:
                    pass
        subprocess.run(["rm", "-rf", str(self.tmp)], check=False)

    def make_repo(self, repo):
        (repo / "alpha").mkdir(parents=True)
        (repo / "alpha" / "SKILL.md").write_text(OLD)
        git(repo, "init", "-q")
        git(repo, "add", "-A")
        git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "base")
        self.base = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], check=True,
                                   capture_output=True, text=True).stdout.strip()

    def split(self, repo=None, core=CORE, ref="detail.md", detail=DETAIL):
        skill = (repo or self.repo) / "alpha"
        (skill / "SKILL.md").write_text(core)
        (skill / "references").mkdir(exist_ok=True)
        if ref is not None:
            (skill / "references" / ref).write_text(detail)

    def run_check(self, repo_arg=None, cwd=None, env=None, extra=()):
        argv = [sys.executable, str(SCRIPT), "--repo", repo_arg or str(self.repo),
                "--base", self.base, "--split", "alpha", "--touched", *extra]
        p = subprocess.run(argv, capture_output=True, text=True, cwd=cwd, env=env,
                           stdin=subprocess.DEVNULL)
        return p.returncode, p.stdout + p.stderr

    # -- the gate itself ---------------------------------------------------------------------
    def test_red_on_base_for_size(self):
        rc, out = self.run_check(extra=("--max-tokens", "100"))
        self.assertEqual(rc, 1, out)
        self.assertIn("OVER", out)

    def test_green_after_split(self):
        self.split()
        rc, out = self.run_check(extra=("--max-tokens", "100"))
        self.assertEqual(rc, 0, out)
        self.assertIn("rule lines: 2/2 found (core 1, references 1)", out)
        self.assertIn("reference references/detail.md: exists (added)", out)

    def test_lost_rule_line_is_red(self):
        self.split(detail="# detail\n\nNothing here.\n")
        rc, out = self.run_check()
        self.assertEqual(rc, 1, out)
        self.assertIn("rule line lost: Never reset the session", out)

    def test_rule_in_an_unnamed_reference_does_not_count(self):
        self.split(core=CORE.replace("2. Detail: `references/detail.md`.\n", ""))
        rc, out = self.run_check()
        self.assertEqual(rc, 1, out)
        self.assertIn("rule line lost", out)

    def test_moved_link_target_is_not_a_lost_rule(self):
        old = OLD + "Never skip it. Rules: [`X.md`](../X.md).\n"
        (self.repo / "alpha" / "SKILL.md").write_text(old)
        git(self.repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qam", "link")
        self.base = subprocess.run(["git", "-C", str(self.repo), "rev-parse", "HEAD"],
                                   capture_output=True, text=True).stdout.strip()
        self.split(detail=DETAIL + "Never skip it. Rules: [`X.md`](../../X.md).\n")
        rc, out = self.run_check()
        self.assertEqual(rc, 0, out)

    def test_description_rewrite_is_not_a_lost_rule(self):
        old = OLD.replace("keeps as it is.", "never stops.")
        (self.repo / "alpha" / "SKILL.md").write_text(old)
        git(self.repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qam", "desc")
        self.base = subprocess.run(["git", "-C", str(self.repo), "rev-parse", "HEAD"],
                                   capture_output=True, text=True).stdout.strip()
        self.split()
        rc, out = self.run_check()
        self.assertEqual(rc, 0, out)
        self.assertIn("rule lines: 2/2 found", out)

    # -- input classes -------------------------------------------------------------------------
    def test_dangling_symlink_reference(self):
        self.split(ref=None)
        os.symlink(self.tmp / "nowhere.md", self.repo / "alpha" / "references" / "detail.md")
        rc, out = self.run_check()
        self.assertEqual(rc, 1, out)
        self.assertIn("references/detail.md: missing", out)
        self.assertNotIn("Traceback", out)

    def test_symlink_loop_reference(self):
        self.split(ref=None)
        refs = self.repo / "alpha" / "references"
        os.symlink(refs / "b.md", refs / "detail.md")
        os.symlink(refs / "detail.md", refs / "b.md")
        rc, out = self.run_check()
        self.assertEqual(rc, 1, out)
        self.assertIn("symlink loop", out)
        self.assertNotIn("Traceback", out)

    def test_symlink_to_directory_reference(self):
        self.split(ref=None)
        (self.tmp / "adir").mkdir()
        os.symlink(self.tmp / "adir", self.repo / "alpha" / "references" / "detail.md")
        rc, out = self.run_check()
        self.assertEqual(rc, 1, out)
        self.assertIn("references/detail.md: not a regular file", out)

    def test_unexpanded_tilde_repo(self):
        self.split()
        env = dict(os.environ, HOME=str(self.tmp))
        rc, out = self.run_check(repo_arg="~/repo", env=env)
        self.assertEqual(rc, 0, out)

    def test_relative_repo(self):
        self.split()
        rc, out = self.run_check(repo_arg="repo", cwd=str(self.tmp))
        self.assertEqual(rc, 0, out)

    def test_spaces_and_quotes_in_names(self):
        repo = self.tmp / "it's a \"repo\" dir"
        self.make_repo(repo)
        name = "it's a \"ref\".md"
        self.split(repo=repo, ref=name,
                   core=CORE.replace("`references/detail.md`", f"`references/{name}`"))
        rc, out = self.run_check(repo_arg=str(repo))
        self.assertEqual(rc, 0, out)
        self.assertIn(f"reference references/{name}: exists", out)

    @unittest.skipIf(os.geteuid() == 0, "root reads through mode 000")
    def test_unreadable_parent_of_reference(self):
        self.split()
        refs = self.repo / "alpha" / "references"
        os.chmod(refs, 0)
        rc, out = self.run_check()
        self.assertEqual(rc, 1, out)
        self.assertIn("references/detail.md: missing (unreadable)", out)
        self.assertNotIn("Traceback", out)

    @unittest.skipIf(os.geteuid() == 0, "root reads through mode 000")
    def test_unreadable_repo_cannot_run(self):
        self.split()
        os.chmod(self.repo, 0)
        rc, out = self.run_check()
        self.assertEqual(rc, 2, out)
        self.assertIn("repository not readable", out)

    def test_glob_that_matches_nothing(self):
        self.split(core=CORE.replace("`references/detail.md`", "`references/*.txt`"))
        rc, out = self.run_check()
        self.assertEqual(rc, 1, out)
        self.assertIn("references/*.txt: glob matches nothing", out)

    def test_glob_that_matches(self):
        self.split(core=CORE.replace("`references/detail.md`", "`references/*.md`"))
        rc, out = self.run_check()
        self.assertEqual(rc, 0, out)

    def test_bad_skill_name_cannot_run(self):
        p = subprocess.run([sys.executable, str(SCRIPT), "--repo", str(self.repo), "--base",
                            self.base, "--split", "../alpha", "--touched"],
                           capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(p.returncode, 2, p.stderr)
        self.assertIn("not a skill name", p.stderr)


if __name__ == "__main__":
    unittest.main()
