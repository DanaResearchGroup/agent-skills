#!/usr/bin/env python3
"""Check a skill split: a small core SKILL.md that loses no rule text (I-1099).

For each skill it prints the core's size in tokens (characters / 3.6), its size at the base
revision, and its description's size before and after. It then checks two things:

  - every rule line of the base SKILL.md body (a line holding MUST, never, always, refuse or
    stop; the frontmatter is excluded)
    is still found, whitespace-normalised, in the new core or in a reference the core names;
  - every reference path the core names (`references/...`) exists as a readable regular file.

A skill passed with --split must also have a core of at most --max-tokens tokens. A skill
passed with --touched gets the rule and reference checks but no size limit: only its
frontmatter changed, and its body is out of this cut's scope.

The base revision is pinned to the commit before I-1099, so the rule check keeps comparing
against the pre-split text after the split lands. Exit 0: all checks pass; 1: a check failed;
2: the check could not run (bad arguments, an unreadable repository, git failure).
"""

from __future__ import annotations

import argparse
import glob
import os
import re
import subprocess
import sys
from pathlib import Path

PROG = "check-skill-split"
BASE = "457430965aac971d308c9bb3e9ece51340a0c685"  # official/main before I-1099
CHARS_PER_TOKEN = 3.6
SPLIT = ["spar", "handoff"]
TOUCHED = [
    "framing-decisions", "ask-me", "probe", "autodev", "deep-research-prompt", "herdr",
    "arch-map", "exchange", "mutation-test", "crap",
]
RULE_RE = re.compile(r"\bMUST\b|\b(?:never|always|refus\w*|stop\w*)\b", re.IGNORECASE)
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")
# A named reference: in backticks (may hold spaces), as a markdown link target, or bare.
REF_RES = [
    re.compile(r"`(references/[^`]+)`"),
    re.compile(r"\]\(<(references/[^>]+)>\)"),
    re.compile(r"\]\((references/[^)\s]+)\)"),
    re.compile(r"(?<![\w/.`<(-])(references/[^\s`'\"()<>\[\]]+)"),
]
LIST_MARK = re.compile(r"^(?:[-*>]\s+|\d+\.\s+|#+\s+)+")


class CannotRun(Exception):
    """The check cannot run at all (exit 2)."""


def tokens(text: str) -> int:
    return round(len(text) / CHARS_PER_TOKEN)


LINK_TARGET = re.compile(r"\]\([^)]*\)")


def norm(text: str) -> str:
    """Collapse whitespace and drop markdown link targets: moving text into references/
    rebases its relative links, which changes no rule."""
    return " ".join(LINK_TARGET.sub("]()", text).split())


def description(text: str) -> str:
    """The frontmatter description, unquoted; '' when absent."""
    m = re.match(r"^---\n(.*?)\n---\n", text, re.DOTALL)
    if not m:
        return ""
    for line in m.group(1).splitlines():
        if line.startswith("description:"):
            value = line[len("description:"):].strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            return value
    return ""


def body(text: str) -> str:
    """The text after the frontmatter. Cut 3 rewrites descriptions on purpose; their trigger
    words are compared by hand in the report, so description lines are not rule lines."""
    m = re.match(r"^---\n.*?\n---\n", text, re.DOTALL)
    return text[m.end():] if m else text


def rule_lines(text: str) -> list[str]:
    """The base body's rule lines, normalised: list markers and whitespace stripped."""
    out = []
    for line in body(text).splitlines():
        if not RULE_RE.search(line):
            continue
        n = norm(LIST_MARK.sub("", line.strip()))
        if n and n not in out:
            out.append(n)
    return out


def named_refs(core: str) -> list[str]:
    names: list[str] = []
    for rx in REF_RES:
        for m in rx.finditer(core):
            ref = m.group(1).split("#", 1)[0].rstrip(".,;:")
            if ref and ref not in names:
                names.append(ref)
    return names


def read_ref(skill_dir: Path, ref: str) -> tuple[list[tuple[str, str]], list[str]]:
    """Resolve one named reference. Returns ([(path, text)], [defects])."""
    if any(c in ref for c in "*?["):
        matches = sorted(glob.glob(str(skill_dir / ref)))
        if not matches:
            return [], [f"{ref}: glob matches nothing"]
        paths = [Path(p) for p in matches]
    else:
        paths = [skill_dir / ref]
    found, defects = [], []
    for p in paths:
        rel = os.path.relpath(p, skill_dir)
        try:
            real = p.resolve(strict=True)
        except RuntimeError:  # Python < 3.13 reports a symlink loop this way
            defects.append(f"{rel}: missing (symlink loop)")
            continue
        except OSError as exc:
            what = "symlink loop" if exc.errno == 40 else ("unreadable" if isinstance(exc, PermissionError) else "missing")
            defects.append(f"{rel}: missing ({what})")
            continue
        if not real.is_file():
            defects.append(f"{rel}: not a regular file")
            continue
        try:
            found.append((rel, real.read_text(encoding="utf-8")))
        except OSError as exc:
            defects.append(f"{rel}: unreadable ({exc.strerror})")
    return found, defects


def base_text(repo: Path, base: str, name: str) -> str:
    proc = subprocess.run(
        ["git", "-C", str(repo), "show", f"{base}:{name}/SKILL.md"],
        capture_output=True, text=True, stdin=subprocess.DEVNULL,
    )
    if proc.returncode != 0:
        raise CannotRun(f"git show {base}:{name}/SKILL.md failed: {proc.stderr.strip()}")
    return proc.stdout


def in_base(repo: Path, base: str, rel: str) -> bool:
    return subprocess.run(
        ["git", "-C", str(repo), "cat-file", "-e", f"{base}:{rel}"],
        capture_output=True, stdin=subprocess.DEVNULL,
    ).returncode == 0


def check(repo: Path, base: str, name: str, max_tokens: int | None) -> tuple[list[str], dict]:
    """Check one skill. Returns (report lines, facts); facts['ok'] is the verdict."""
    if not NAME_RE.match(name):
        raise CannotRun(f"not a skill name: {name!r}")
    skill_dir = repo / name
    old = base_text(repo, base, name)
    lines: list[str] = []
    defects: list[str] = []
    try:
        core = (skill_dir / "SKILL.md").read_text(encoding="utf-8")
    except OSError as exc:
        return [f"{name}: FAIL core unreadable ({exc.strerror})"], {"ok": False}
    facts = {
        "name": name, "old": tokens(old), "core": tokens(core),
        "desc_old": tokens(description(old)), "desc_new": tokens(description(core)),
        "refs": [],
    }
    size = f"core {facts['core']} tok"
    if max_tokens is not None:
        over = facts["core"] > max_tokens
        size += f" (max {max_tokens}) {'OVER' if over else 'ok'}"
        if over:
            defects.append(f"core is {facts['core']} tok, over {max_tokens}")
    lines.append(f"{name}: {size} | base {facts['old']} tok | description {facts['desc_old']} -> {facts['desc_new']} tok")

    texts = [("SKILL.md", core)]
    for ref in named_refs(core):
        found, bad = read_ref(skill_dir, ref)
        texts += found
        defects += bad
        for rel, _ in found:
            new = not in_base(repo, base, f"{name}/{rel}")
            if new:
                facts["refs"].append(rel)
            lines.append(f"  reference {rel}: exists{' (added)' if new else ''}")
    hay = {rel: norm(t) for rel, t in texts}
    rules = rule_lines(old)
    in_core = in_refs = 0
    for rule in rules:
        if rule in hay["SKILL.md"]:
            in_core += 1
        elif any(rule in h for rel, h in hay.items() if rel != "SKILL.md"):
            in_refs += 1
        else:
            defects.append(f"rule line lost: {rule}")
    lines.append(f"  rule lines: {in_core + in_refs}/{len(rules)} found (core {in_core}, references {in_refs})")
    lines += [f"  FAIL {d}" for d in defects]
    facts["ok"] = not defects
    return lines, facts


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog=PROG, description=__doc__.splitlines()[0])
    ap.add_argument("--repo", default=str(Path(__file__).resolve().parent.parent),
                    help="the skills repository (default: this script's repository)")
    ap.add_argument("--base", default=BASE, help="revision holding the pre-split text")
    ap.add_argument("--max-tokens", type=int, default=1500)
    ap.add_argument("--split", nargs="*", default=None, help=f"split skills (default: {' '.join(SPLIT)})")
    ap.add_argument("--touched", nargs="*", default=None,
                    help=f"skills with frontmatter changes only (default: {' '.join(TOUCHED)})")
    ap.add_argument("--table", action="store_true", help="also print a markdown table of the sizes")
    args = ap.parse_args(argv)
    repo = Path(os.path.expanduser(args.repo)).absolute()
    split = SPLIT if args.split is None else args.split
    touched = TOUCHED if args.touched is None else args.touched
    ok = True
    rows = []
    try:
        if not repo.is_dir() or not os.access(repo, os.R_OK | os.X_OK):
            raise CannotRun(f"repository not readable: {repo}")
        for name, limit in [(n, args.max_tokens) for n in split] + [(n, None) for n in touched]:
            lines, facts = check(repo, args.base, name, limit)
            print("\n".join(lines))
            ok = ok and facts["ok"]
            if "name" in facts:
                rows.append(facts)
    except CannotRun as exc:
        print(f"{PROG}: {exc}", file=sys.stderr)
        return 2
    if args.table:
        print("\n| skill | base body tok | core tok | references added | description tok before -> after |")
        print("| --- | --- | --- | --- | --- |")
        for f in rows:
            refs = ", ".join(f"`{r}`" for r in f["refs"]) or "none"
            print(f"| {f['name']} | {f['old']} | {f['core']} | {refs} | {f['desc_old']} -> {f['desc_new']} |")
    print(f"{PROG}: {'OK' if ok else 'FAIL'}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
