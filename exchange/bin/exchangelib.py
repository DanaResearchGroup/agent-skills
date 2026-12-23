"""Shared parts of the exchange tools: the fixed tree, the planes file, AGENTS.md, the name and
seat rules, the tree snapshot and the defect line.

The tree's shape lives here once, so the generator, the checker and the collector cannot drift
apart.
"""

from __future__ import annotations

import datetime as dt
import os
import re
import stat
import string
import types
from dataclasses import dataclass
from pathlib import Path

HUB = "hl"
SIDES = ("hl", "peer")
ZONES = ("any", "hl-only")
DEFAULT_PLANES = Path("~/.config/factory/planes")
TEMPLATE = Path(__file__).resolve().parent.parent / "templates" / "AGENTS.md.tmpl"

AGENTS = "AGENTS.md"
ARCHIVE = "archive"
STAMP = ".last-transfer"  # local, tool-owned; written by the transport on the receiving side
SHOW_ME = "show-me"
COMM = "comm"  # artifacts/<plane>/comm/<seat>/: Markdown for the owner (factory-machine's kind)
MANIFEST = "MANIFEST.sha256"
# factory-machine, beside this skill in the skills checkout. Its seat rule and comm root are
# loaded from it (factory_machine), never copied here.
FACTORY_MACHINE = Path(__file__).resolve().parents[2] / "factory-machine/bin/factory-machine"

SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")

# What sha256sum escapes in a manifest line: a backslash, a newline and a carriage return.
SHA256SUM_ESCAPES = {"\\\\": "\\", "\\n": "\n", "\\r": "\r"}
# A printed path escapes those as sha256sum does, and every other character `str.splitlines` ends
# a line at as `\uXXXX` (four lowercase hex digits), so a reader that splits on any line end still
# sees one line. The lint prints its paths so; the pull check prints `take in:` lines so.
LINE_ENDS = "\x0b\x0c\x1c\x1d\x1e\x85\u2028\u2029"
ESCAPES = {**SHA256SUM_ESCAPES, **{f"\\u{ord(c):04x}": c for c in LINE_ENDS}}
ESCAPE_RE = re.compile(r"\\(?:u[0-9a-f]{4}|.)?", re.S)
OUTPUT_ESCAPES = str.maketrans({v: k for k, v in ESCAPES.items()})
WITHHELD = "[withheld]"  # what a listed term or a secret value prints as

# Rule 4: `YYYY.MM.DD <letter> <Title Case Name>.<ext>`; a data item folder drops `.<ext>`; a file
# in comm/<seat>/ is Markdown, so its extension is `.md` exactly.
_DATE = r"(?P<y>\d{4})\.(?P<m>\d{2})\.(?P<d>\d{2})"
_WORD = r"[A-Za-z0-9][A-Za-z0-9&'()+,_-]*"
_TITLE = rf"(?P<title>{_WORD}(?: {_WORD})*)"
# `\Z`, not `$`: `$` also matches before a final newline, so a name that ends in one would pass.
FILE_NAME_RE = re.compile(rf"^{_DATE} [a-z] {_TITLE}\.[A-Za-z0-9]+\Z")
ITEM_NAME_RE = re.compile(rf"^{_DATE} [a-z] {_TITLE}\Z")
COMM_NAME_RE = re.compile(rf"^{_DATE} [a-z] {_TITLE}\.md\Z")
MINOR_WORDS = frozenset(
    "a an the and but or nor for of in on at to by vs with from per via as".split())

# A defect line, `rule N: <path>: <what>`. No message holds `: `, so the path runs to the last one.
RULE_RE = re.compile(r"rule ([1-9]): ")
# exchange-pull-check: one line per file the hub may take in, its path escaped (escape_path).
TAKE_IN = "take in: "
# What exchange-pull-check writes to stderr, alone, when it exits 1 (defects, files let in).
PULL_CHECK_DEFECTS = ("exchange-pull-check: defects in the pulled tree; take in only the files "
                      "a `take in:` line names")

# Rule 8's line for a top AGENTS.md that is not what exchange-init writes for this side. The lint
# prints it and exchange-pull matches it whole, to name the re-init that restores the file.
AGENTS_DIFFERS = "differs from what exchange-init writes for this side; only the tool writes it"
AGENTS_DIFFERS_LINE = f"rule 8: {AGENTS}: {AGENTS_DIFFERS}"

# The kinds under each direction. `to-peer` stands for `to-<peer>`.
TO_PEER_KINDS = ("instructions", "data")
TO_HL_KINDS = ("artifacts", "data", "gates")


class CannotRun(Exception):
    """The tool could not run: exit 2."""


@dataclass(frozen=True)
class Plane:
    slug: str
    repo: str
    owning_persona: str
    zone: str


def peer_slug(name: str) -> str:
    slug = name.strip().lower()
    if not SLUG_RE.match(slug):
        raise CannotRun(f"--peer {name!r} is not a slug (lowercase letters, digits, '-')")
    if slug == HUB:
        raise CannotRun("--peer names the other machine; it cannot be 'hl', the hub")
    return slug


def directions(peer: str) -> dict[str, tuple[str, ...]]:
    """Direction folder -> its kinds."""
    return {f"to-{peer}": TO_PEER_KINDS, f"to-{HUB}": TO_HL_KINDS}


def inbound(side: str, peer: str) -> str:
    """The direction folder this side only reads (the other side writes it)."""
    return f"to-{HUB}" if side == "hl" else f"to-{peer}"


def read_planes(path: Path) -> dict[str, Plane]:
    """Parse the planes file: `slug repo owning_persona zone` per row, `#` comments."""
    try:
        text = path.expanduser().read_text()
    except OSError as e:
        raise CannotRun(f"cannot read the planes file {path}: {e.strerror}") from None
    planes: dict[str, Plane] = {}
    for n, raw in enumerate(text.splitlines(), 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        cols = line.split()
        if len(cols) != 4:
            raise CannotRun(f"planes file line {n}: want 4 columns, got {len(cols)}")
        plane = Plane(*cols)
        if not SLUG_RE.match(plane.slug):
            raise CannotRun(f"planes file line {n}: {plane.slug!r} is not a slug")
        if plane.zone not in ZONES:
            raise CannotRun(f"planes file line {n}: zone {plane.zone!r} is not one of {ZONES}")
        if plane.slug in planes:
            raise CannotRun(f"planes file line {n}: plane {plane.slug!r} is listed twice")
        planes[plane.slug] = plane
    return planes


def tree_dirs(peer: str, planes: dict[str, Plane]) -> list[str]:
    """Every folder exchange-init writes, relative to the tree root."""
    shared = sorted(p.slug for p in planes.values() if p.zone == "any")
    out = [ARCHIVE]
    for direction, kinds in directions(peer).items():
        out.append(direction)
        for kind in kinds:
            out.append(f"{direction}/{kind}")
            for slug in shared:
                out.append(f"{direction}/{kind}/{slug}")
                if kind == "artifacts":
                    out.append(f"{direction}/{kind}/{slug}/{SHOW_ME}")
    return out


def _tree_block(peer: str) -> str:
    rows = [
        ("./", ""),
        (f"├── {AGENTS}", "this file; tool-owned, read-only"),
        (f"├── to-{peer}/", f"HL writes; {peer.upper()} only reads"),
        ("│   ├── instructions/<plane>/", "orders, briefs, prompts"),
        ("│   └── data/<plane>/<item>/", "inputs, each with MANIFEST.sha256"),
        ("├── to-hl/", f"{peer.upper()} writes; HL only reads"),
        ("│   ├── artifacts/<plane>/", "pages, figures, reports for the owner"),
        ("│   │   ├── show-me/", ""),
        ("│   │   └── comm/<seat>/", "Markdown for the owner: dated .md files only"),
        ("│   ├── data/<plane>/<item>/", "results, each with MANIFEST.sha256"),
        ("│   └── gates/<plane>/", "a PM's question for its owning seat"),
        ("└── archive/<YYYY-MM>/", "moved by a tool after 30 days; never write here"),
    ]
    width = max(len(left) for left, _ in rows) + 2
    return "\n".join(f"{left.ljust(width)}# {note}" if note else left for left, note in rows)


def render_agents(side: str, peer: str) -> str:
    up = peer.upper()
    if side == "hl":
        side_line = (f"This copy is on HL. Here you write only under `to-{peer}/`. "
                     f"`to-hl/` is read-only to you.")
    else:
        side_line = (f"This copy is on {up}. Here you write only under `to-hl/`. "
                     f"`to-{peer}/` is read-only to you.")
    return string.Template(TEMPLATE.read_text()).substitute(
        peer=peer, PEER=up, side_line=side_line, tree=_tree_block(peer))


def escape_path(path: str) -> str:
    return path.translate(OUTPUT_ESCAPES)


def unescape_path(path: str, escapes: dict[str, str] = ESCAPES) -> str | None:
    """Decode an escaped path; None on an escape not in `escapes` or a lone backslash."""
    if any(e not in escapes for e in ESCAPE_RE.findall(path)):
        return None
    return ESCAPE_RE.sub(lambda m: escapes[m[0]], path)


def valid_name(name: str, pattern: re.Pattern) -> bool:
    """Whether `name` is in the dated form `pattern` gives, with a real date and a Title Case
    title (a minor word may be lowercase after the first)."""
    m = pattern.match(name)
    if not m:
        return False
    try:
        dt.date(int(m["y"]), int(m["m"]), int(m["d"]))
    except ValueError:
        return False
    words = m["title"].split(" ")
    return all(not w[0].islower() or (i > 0 and w in MINOR_WORDS) for i, w in enumerate(words))


_factory_machine: types.ModuleType | None = None


def factory_machine() -> types.ModuleType:
    """factory-machine loaded as a module, once, so its seat rule (`segment`) and its comm root
    (`comm_root`) are the very code it runs. Compiled in memory: no bytecode file is written
    beside it. CannotRun when it is missing or lacks them."""
    global _factory_machine
    if _factory_machine is None:
        try:
            source = FACTORY_MACHINE.read_bytes()
            module = types.ModuleType("factory_machine")
            module.__file__ = str(FACTORY_MACHINE)
            exec(compile(source, str(FACTORY_MACHINE), "exec"), module.__dict__)
        except Exception as e:  # missing, unreadable, or not the script it should be
            raise CannotRun(f"cannot load factory-machine for the seat rule "
                            f"({type(e).__name__})") from None
        if not all(hasattr(module, n) for n in ("segment", "Refused", "comm_root")):
            raise CannotRun("factory-machine has no seat rule or comm root")
        _factory_machine = module
    return _factory_machine


def is_seat(name: str) -> bool:
    """Whether `name` is a seat by factory-machine's own rule: one safe path segment."""
    fm = factory_machine()
    try:
        fm.segment("seat", name)
    except fm.Refused:
        return False
    return True


def comm_item(rel: str) -> tuple[str, str, str] | None:
    """(plane, seat, name) when `rel` is `to-hl/artifacts/<plane>/comm/<seat>/<name>` in the shape
    the lint accepts there (a plane slug, a seat, an A5 `.md` name); else None. Taken as written:
    no `.` or `..` is resolved, and none passes."""
    parts = rel.split("/")
    if len(parts) != 6 or parts[:2] != [f"to-{HUB}", "artifacts"] or parts[3] != COMM:
        return None
    plane, seat, name = parts[2], parts[4], parts[5]
    if not (SLUG_RE.match(plane) and is_seat(seat) and valid_name(name, COMM_NAME_RE)):
        return None
    return plane, seat, name


def snapshot(root: Path) -> dict[str, tuple]:
    """Every entry in the tree, by its path in the tree: its kind, size, inode, modification and
    change times. Links are never followed. OSError when any part cannot be read: a skipped
    folder would be a silent pass."""
    out = {}

    def fail(err: OSError) -> None:
        raise err

    for dirpath, dirnames, filenames in os.walk(root, onerror=fail):
        for name in dirnames + filenames:
            path = Path(dirpath) / name
            st = os.lstat(path)
            out[path.relative_to(root).as_posix()] = (
                stat.S_IFMT(st.st_mode), st.st_size, st.st_ino, st.st_mtime_ns, st.st_ctime_ns)
    return out


def defect_line(line: str) -> tuple[str, str] | None:
    """A defect line's rule and decoded path; None if the line is not one."""
    m = RULE_RE.match(line)
    if not m:
        return None
    path, sep, what = line[m.end():].rpartition(": ")
    if not (sep and what) or what[0].isspace():
        return None
    found = unescape_path(path)
    if found is None or not found.strip("/"):
        return None
    return m[1], found
