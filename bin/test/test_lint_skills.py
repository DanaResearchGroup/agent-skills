"""Tests for bin/lint-skills.py's frontmatter YAML check. Run via bin/test/ci.sh.

The lint takes its repository root from its own location, so each test copies the script
into a fixture git repository and runs it there. The fixtures cover the path forms the lint
reads: links that dangle, loop or point at a directory, an unreadable skill directory, an
unexpanded `~`, a relative script path, spaces and quotes in the root, and an empty glob.
"""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "lint-skills.py"

# A YAML loader rejects `: ` inside an unquoted scalar; the lint's line parser did not.
BAD = """---
name: alpha
description: Build a feature in one session: Codex review at each milestone.
---

# Alpha
"""

QUOTED = """---
name: alpha
description: "Build a feature in one session: Codex review at each milestone."
---

# Alpha
"""

NOT_A_MAPPING = """---
just a scalar line
---

# Alpha
"""


class LintFrontmatterYaml(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="lint-skills-"))

    def tearDown(self):
        for root, dirs, _ in os.walk(self.tmp):
            for d in dirs:
                try:
                    os.chmod(os.path.join(root, d), 0o700)
                except OSError:
                    pass
        shutil.rmtree(self.tmp, ignore_errors=True)

    def make_repo(self, repo, skill_text=None):
        """A git repository holding the lint and, unless None, skill `alpha`."""
        (repo / "bin").mkdir(parents=True)
        shutil.copy(SCRIPT, repo / "bin" / "lint-skills.py")
        if skill_text is not None:
            (repo / "alpha").mkdir()
            (repo / "alpha" / "SKILL.md").write_text(skill_text)
        return repo

    def stage(self, repo):
        for args in (["init", "-q"], ["add", "-A"]):
            subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True,
                           stdin=subprocess.DEVNULL)

    def lint(self, repo, script=None, cwd=None, env=None):
        return subprocess.run(
            [sys.executable, str(script or repo / "bin" / "lint-skills.py")],
            cwd=cwd or repo, env=env, capture_output=True, text=True,
            stdin=subprocess.DEVNULL, timeout=60,
        )

    def assert_bad_named(self, result):
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("alpha/SKILL.md: frontmatter is not valid YAML", result.stderr)
        self.assertIn("mapping values are not allowed here", result.stderr)

    # -- the YAML check itself ---------------------------------------------------------

    def test_colon_in_description_fails_naming_file(self):
        repo = self.make_repo(self.tmp / "repo", BAD)
        self.stage(repo)
        result = self.lint(repo)
        self.assert_bad_named(result)
        self.assertIn("line 3, column", result.stderr)

    def test_quoted_colon_description_passes(self):
        repo = self.make_repo(self.tmp / "repo", QUOTED)
        self.stage(repo)
        result = self.lint(repo)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("1 skills passed", result.stdout)

    def test_frontmatter_that_is_not_a_mapping_fails(self):
        repo = self.make_repo(self.tmp / "repo", NOT_A_MAPPING)
        self.stage(repo)
        result = self.lint(repo)
        self.assertEqual(result.returncode, 1)
        self.assertIn("alpha/SKILL.md: frontmatter is not valid YAML (parses to str, not a "
                      "mapping)", result.stderr)

    def test_missing_pyyaml_fails_loud(self):
        repo = self.make_repo(self.tmp / "repo", QUOTED)
        self.stage(repo)
        shim = self.tmp / "no-yaml" / "yaml"
        shim.mkdir(parents=True)
        (shim / "__init__.py").write_text("raise ImportError('PyYAML blocked by the test')\n")
        env = dict(os.environ, PYTHONPATH=str(shim.parent))
        result = self.lint(repo, env=env)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("PyYAML is not installed", result.stderr)
        self.assertNotIn("passed", result.stdout)

    # -- input classes -----------------------------------------------------------------

    def link_skill(self, repo, target):
        """Skill `alpha` is fine; skill `beta`'s SKILL.md is a symlink to `target`."""
        (repo / "beta").mkdir()
        os.symlink(target, repo / "beta" / "SKILL.md")

    def test_dangling_symlink_is_named_not_a_traceback(self):
        repo = self.make_repo(self.tmp / "repo", QUOTED)
        self.link_skill(repo, "missing.md")
        self.stage(repo)
        result = self.lint(repo)
        self.assertEqual(result.returncode, 1)
        self.assertIn("beta/SKILL.md: cannot read: No such file or directory", result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_symlink_loop_is_named_not_a_traceback(self):
        repo = self.make_repo(self.tmp / "repo", QUOTED)
        self.link_skill(repo, "SKILL.md")
        self.stage(repo)
        result = self.lint(repo)
        self.assertEqual(result.returncode, 1)
        self.assertIn("beta/SKILL.md: cannot read: Too many levels of symbolic links",
                      result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_symlink_to_directory_is_named_not_a_traceback(self):
        repo = self.make_repo(self.tmp / "repo", QUOTED)
        (repo / "beta-real").mkdir()
        (repo / "beta-real" / "keep.txt").write_text("x\n")
        self.link_skill(repo, "../beta-real")
        self.stage(repo)
        result = self.lint(repo)
        self.assertEqual(result.returncode, 1)
        self.assertIn("beta/SKILL.md: cannot read: Is a directory", result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    @unittest.skipIf(os.geteuid() == 0, "root reads a mode-000 directory")
    def test_unreadable_skill_directory_is_named_not_a_traceback(self):
        repo = self.make_repo(self.tmp / "repo", QUOTED)
        self.stage(repo)
        os.chmod(repo / "alpha", 0)
        result = self.lint(repo)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("alpha/SKILL.md: cannot read: Permission denied", result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_unexpanded_tilde_path_is_taken_literally(self):
        # subprocess passes `~/...` unexpanded: Python opens the directory named `~`.
        repo = self.make_repo(self.tmp / "~", BAD)
        self.stage(repo)
        self.assert_bad_named(self.lint(repo, script="~/bin/lint-skills.py", cwd=self.tmp))

    def test_relative_script_path(self):
        repo = self.make_repo(self.tmp / "repo", BAD)
        self.stage(repo)
        self.assert_bad_named(self.lint(repo, script="bin/lint-skills.py", cwd=repo))

    def test_spaces_and_quotes_in_root(self):
        bad = self.make_repo(self.tmp / "it's a \"bad\" repo", BAD)
        self.stage(bad)
        self.assert_bad_named(self.lint(bad))
        good = self.make_repo(self.tmp / "it's a \"good\" repo", QUOTED)
        self.stage(good)
        self.assertEqual(self.lint(good).returncode, 0)

    def test_glob_that_matches_nothing_fails(self):
        repo = self.make_repo(self.tmp / "repo")
        self.stage(repo)
        result = self.lint(repo)
        self.assertEqual(result.returncode, 1)
        self.assertIn("no SKILL.md files found", result.stderr)


if __name__ == "__main__":
    unittest.main()
