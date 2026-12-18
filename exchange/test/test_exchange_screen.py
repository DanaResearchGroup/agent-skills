"""Tests for exchange/bin/exchange-screen. Run via exchange/test/ci.sh.

Every term is synthetic and lives in a patterns file written per test; the real one is never
read (PUSH_GUARD_PATTERNS always points at the test's file). The parity cases run the real
push guard (`pre-push --match-lines` and `--match-index`) over the same patterns file; they skip
where it is not installed. Fixtures are built at run time.
"""

import bz2
import gzip
import io
import lzma
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path

BIN = Path(__file__).resolve().parent.parent / "bin"
SCREEN = BIN / "exchange-screen"
PRE_PUSH = Path(os.environ.get("EXCHANGE_TEST_PRE_PUSH",
                               Path.home() / ".claude/skills/push-guard/bin/pre-push"))
ZSTD = shutil.which("zstd")

CANARY = "zorblax"  # term 1
PATTERNS = """\
# synthetic terms only
[always]
zorblax
quux[- ]?corp   # a regex
\\<plugh\\>
blörp
frobs
zz.zz
[public]
pubterm
[public-owners]
example-owner
"""
# The parity file adds a term that grep matches as empty text on any line with a word; pre-push
# flags only a non-empty match (an `x` that ends a word).
PARITY_PATTERNS = PATTERNS.replace("zz.zz\n", "zz.zz\nx*\\>\n^qqstart\nqqend$\n")
MEMBER = "membername"  # in every archive member's name; never printed
HIT_RE = re.compile(r"(?P<path>.+): term (?P<term>[0-9]+): layer (?P<layer>[0-9.]+): "
                    r"line (?P<line>[0-9]+)")


def gz(data: bytes) -> bytes:
    return gzip.compress(data, mtime=0)


def tar_bytes(members: dict[str, bytes], compress=None) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tf:
        for name, data in members.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mtime = 0
            tf.addfile(info, io.BytesIO(data))
    raw = buf.getvalue()
    return compress(raw) if compress else raw


def zst(data: bytes) -> bytes:
    return subprocess.run([ZSTD, "-q", "-c"], input=data, capture_output=True,
                          check=True).stdout


def stripped(data: bytes) -> bytes:
    return data.replace(b"\0", b"").lower()


def split_db(value_of, blob: bool) -> bytes:
    """A SQLite file (1 KiB pages) whose one value holds the canary across a page boundary:
    its NUL-stripped raw bytes do not hold it, so only the value read through sqlite3 does."""
    for pad in range(800, 4000):
        text = "." * pad + f" {CANARY} " + "." * 3000
        conn = sqlite3.connect(":memory:")
        conn.execute("PRAGMA page_size=1024")
        conn.execute("CREATE TABLE t(v)")
        conn.execute("INSERT INTO t VALUES (?)", (value_of(text),))
        conn.commit()
        data = conn.serialize()
        conn.close()
        if CANARY.encode() not in stripped(data):
            return data
    raise AssertionError("no split found")


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="exchange-screen-test-"))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.patterns = self.tmp / "patterns.conf"
        self.patterns.write_text(PATTERNS)
        self.env = {**os.environ, "PUSH_GUARD_PATTERNS": str(self.patterns),
                    "PYTHONDONTWRITEBYTECODE": "1"}

    def put(self, name: str, data: bytes) -> Path:
        p = self.tmp / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
        return p

    def screen(self, *args, env=None) -> subprocess.CompletedProcess:
        r = subprocess.run([sys.executable, str(SCREEN), *map(str, args)], capture_output=True,
                           text=True, env={**self.env, **(env or {})})
        self.assertNoLeak(r)
        return r

    def assertNoLeak(self, r):
        out = (r.stdout + r.stderr).lower()
        for needle in (CANARY, "quux", "plugh", "blörp", "frobs", MEMBER, "patterns.conf"):
            self.assertNotIn(needle, out)
        for line in r.stdout.splitlines():
            self.assertRegex(line, r"^hit\t[0-9]+\t[0-9]+\t[0-9.]+\t[0-9]+$|^more\t" if
                             line.startswith(("hit\t", "more\t")) else HIT_RE)
        for line in r.stderr.splitlines():
            self.assertRegex(line, r"^exchange-screen: (terms sha256 [0-9a-f]{64}|refused: .+)$")

    def hits(self, r) -> set[tuple[str, int, str]]:
        """(file name, term, layer) per hit line."""
        return {(Path(m["path"]).name, int(m["term"]), m["layer"])
                for m in map(HIT_RE.fullmatch, r.stdout.splitlines())}

    def assertHit(self, name: str, data: bytes, layer: str, term: int = 1, *args):
        path = self.put(name, data)
        r = self.screen(*args, path)
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn((name, term, layer), self.hits(r))

    def assertClean(self, name: str, data: bytes, *args):
        path = self.put(name, data)
        r = self.screen(*args, path)
        self.assertEqual((r.returncode, r.stdout), (0, ""), r.stderr)

    def assertRefused(self, name: str, data: bytes, *args):
        path = self.put(name, data)
        r = self.screen(*args, path)
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertIn("refused", r.stderr)


class TestParity(Base):
    """Per line, the screen hits exactly where pre-push hits in any of its locales."""

    LOCALES = (None, "C", "C.UTF-8")

    def setUp(self):
        super().setUp()
        if not (PRE_PUSH.is_file() and os.access(PRE_PUSH, os.X_OK)):
            self.skipTest(f"the push guard is not installed ({PRE_PUSH.name})")
        self.patterns.write_text(PARITY_PATTERNS)

    CORPUS = [
        b"plain clean line",
        b"ZorBlax at the start",
        b"in the middle quux-corp here",
        b"QUUXCORP",
        b"plughs is not a whole word",
        b"a PLUGH alone",
        "BLÖRP folds only in UTF-8".encode(),
        "blörp as listed".encode(),
        "FROBſ long s folds only in UTF-8".encode(),
        b"zz\xffzz dot over a byte that is not UTF-8, only in C",
        b"zor\0blax split by a NUL",
        b"\0\0\0",
        b"x" * 200_000 + b" zorblax",
        b"y" * 200_000,
        b"box ends a word in x",
        b"word only, an empty match",
        "ZORBLAX".encode("utf-16-le"),
        "café K clean".encode(),
        b"",
        b"a carriage return ends this plugh\r",
        b"zorblax",
        b"zorblax opens this line",
        b"this line closes with zorblax",
        b"qqstart anchors at the line start",
        b"not at qqstart",
        b"anchors at the line end qqend",
        b"qqend is not at the end",
        b"zorblax\r\r",
        b"tail plugh",  # the last line, no newline after it
    ]

    def guard(self, mode: str, path: Path, locale) -> dict[int, int]:
        """Line number to hit (match-lines: 1) or term index (match-index) per line."""
        env = dict(self.env)
        if locale:
            env["LC_ALL"] = locale
        r = subprocess.run([str(PRE_PUSH), mode, "always", str(path)], capture_output=True,
                           env=env)
        self.assertIn(r.returncode, (0, 1), r.stderr[-300:])
        out = {}
        for row in r.stdout.decode().splitlines():
            cols = row.split("\t")
            out[int(cols[-1])] = int(cols[0])
        return out

    def test_crlf_line_ends_match_pre_push(self):
        # Every line ends in CR LF: `qqend$` misses before the CR in both, as grep sees it.
        self.assertParity(self.put("crlf.bin", b"\r\n".join(self.CORPUS) + b"\r\n"))

    def test_bad_regexes_refuse_in_both(self):
        path = self.put("a.txt", b"clean\n")
        for text in ("[always]\n(unclosed\n", "[always]\na*\n", "[always]\nok\n[\n"):
            with self.subTest(text):
                self.patterns.write_text(text)
                guard = subprocess.run([str(PRE_PUSH), "--match-lines", "always", str(path)],
                                       capture_output=True, env=self.env)
                r = self.screen(path)
                self.assertEqual((guard.returncode, r.returncode), (2, 2))

    def test_hit_lines_and_term_indexes_match_pre_push(self):
        self.assertParity(self.put("corpus.bin", b"\n".join(self.CORPUS)))

    def assertParity(self, path: Path) -> None:
        r = self.screen("--machine", path)
        self.assertEqual(r.returncode, 1, r.stderr)
        got = {}
        for row in r.stdout.splitlines():
            kind, k, term, layer, line = row.split("\t")
            self.assertEqual((kind, k, layer), ("hit", "1", "0"))
            got[int(line)] = int(term)
        want: dict[int, int] = {}
        for locale in self.LOCALES:
            lines = self.guard("--match-lines", path, locale)
            index = self.guard("--match-index", path, locale)
            self.assertEqual(len(lines), len(self.CORPUS))
            for n, hit in lines.items():
                self.assertEqual(bool(hit), bool(index[n]), (locale, n))
                if index[n]:
                    want[n] = min(want.get(n, index[n]), index[n])
        self.assertEqual(got, want)
        # The corpus tells the locales apart, and has a line grep matches only as empty text.
        c, utf8 = (set(k for k, v in self.guard("--match-lines", path, loc).items() if v)
                   for loc in ("C", "C.UTF-8"))
        self.assertTrue(c - utf8 and utf8 - c, (c, utf8))
        self.assertNotIn(self.CORPUS.index(b"word only, an empty match") + 1, got)
        self.assertIn(self.CORPUS.index(b"zor\0blax split by a NUL") + 1, got)
        self.assertIn(self.CORPUS.index(b"qqstart anchors at the line start") + 1, got)
        self.assertNotIn(self.CORPUS.index(b"not at qqstart") + 1, got)
        self.assertIn(self.CORPUS.index(b"this line closes with zorblax") + 1, got)

    def test_folder_input_screens_each_file(self):
        self.put("dir/a.txt", b"clean\n")
        self.put("dir/sub/b.txt", b"see zorblax\n")
        r = self.screen(self.tmp / "dir")
        self.assertEqual(r.returncode, 1)
        self.assertEqual(self.hits(r), {("b.txt", 1, "0")})


class TestLayers(Base):
    """The canary is caught in each layer; the same file without it is clean."""

    def test_raw(self):
        self.assertHit("raw.bin", b"\x00\x01binary then zorblax\x02", "0")
        self.assertClean("raw-clean.bin", b"\x00\x01binary then nothing\x02")

    def test_tar_member_plain_and_in_each_compressor(self):
        compressors = {"tar": None, "tgz": gz, "tbz": bz2.compress, "txz": lzma.compress}
        if ZSTD:
            compressors["tzst"] = zst
        for ext, comp in compressors.items():
            with self.subTest(ext):
                layer = "0.2" if comp is None else "0.1.2"
                members = {f"{MEMBER}-1.txt": b"clean\n", f"{MEMBER}-2.txt": b"a zorblax b\n"}
                self.assertHit(f"t.{ext}", tar_bytes(members, comp), layer)
                members[f"{MEMBER}-2.txt"] = b"a b\n"
                self.assertClean(f"clean.{ext}", tar_bytes(members, comp))
        if not ZSTD:
            self.skipTest("zstd is not installed; its case did not run")

    def test_member_header_name(self):
        self.assertHit("named.tgz", tar_bytes({f"{CANARY}-{MEMBER}.txt": b"clean\n"}, gz),
                       "0.1.0")
        self.assertClean("named-clean.tgz", tar_bytes({f"{MEMBER}.txt": b"clean\n"}, gz))

    def test_gz_inside_a_tar(self):
        members = {f"{MEMBER}-1.txt": b"clean\n", f"{MEMBER}-2.gz": gz(b"x zorblax y\n")}
        self.assertHit("nested.tar", tar_bytes(members), "0.2.1")
        members[f"{MEMBER}-2.gz"] = gz(b"x y\n")
        self.assertClean("nested-clean.tar", tar_bytes(members))

    def test_zip_member(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
            zf.writestr(f"{MEMBER}.txt", b"zorblax " * 50)
        self.assertNotIn(CANARY.encode(), stripped(buf.getvalue()))
        self.assertHit("z.zip", buf.getvalue(), "0.1")

    def test_sqlite_text_split_across_overflow_pages(self):
        data = split_db(str, blob=False)
        self.assertHit("text.sqlite", data, "0.1")
        self.assertClean("text-clean.sqlite", data.replace(b" zor", b" xyz"))

    def test_sqlite_text_is_caught_in_the_dump_text(self):
        data = split_db(str, blob=False)
        path = self.put("dump.db", data)
        r = self.screen(path)
        self.assertEqual(r.returncode, 1, r.stderr)
        # The dump and the value view; not the raw pages.
        self.assertEqual({layer for _, _, layer in self.hits(r)}, {"0.1", "0.2"})

    def test_sqlite_blob_value(self):
        # The dump writes a BLOB as X'hex', so a BLOB's own bytes are screened too (layer .2).
        data = split_db(lambda t: t.encode(), blob=True)
        self.assertHit("blob.db", data, "0.2")

    def test_sqlite_text_with_a_nul_bare_and_in_a_zip(self):
        # The dump's quote() ends a TEXT value at its first NUL, so a TEXT value that holds a
        # NUL is screened whole too (layer .2). Split across overflow pages, only that view
        # holds the term; in one page, the raw bytes hold it as well.
        for case, value_of in (("after", lambda t: t.replace(f" {CANARY}", f"\0 {CANARY}")),
                               ("split", lambda t: t.replace(CANARY, "zor\0blax"))):
            with self.subTest(case):
                conn = sqlite3.connect(":memory:")
                conn.execute("CREATE TABLE t(v)")
                conn.execute("INSERT INTO t VALUES (?)", (value_of(f"a {CANARY} b"),))
                conn.commit()
                small = conn.serialize()
                conn.close()
                self.assertHit(f"nul-{case}-small.db", small, "0.2")
                data = split_db(value_of, blob=False)
                self.assertHit(f"nul-{case}.db", data, "0.2")
                buf = io.BytesIO()
                with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
                    zf.writestr("x.db", data)
                self.assertHit(f"nul-{case}.zip", buf.getvalue(), "0.1.2")

    def test_sqlite_generated_column(self):
        # A STORED generated column is in the file but not in the dump (`table_info` hides
        # it); here the term forms only there, split across overflow pages. Red at 3f215c46.
        for pad in range(800, 4000):
            conn = sqlite3.connect(":memory:")
            conn.execute("PRAGMA page_size=1024")
            conn.execute("CREATE TABLE t(a, c, b GENERATED ALWAYS AS (a || 'blax' || c) STORED)")
            conn.execute("INSERT INTO t(a, c) VALUES (?, ?)",
                         ("." * pad + " zor", " " + "." * 3000))
            conn.commit()
            data = conn.serialize()
            conn.close()
            if CANARY.encode() not in stripped(data):
                break
        else:
            raise AssertionError("no split found")
        self.assertHit("generated.db", data, "0.2")

    def test_sqlite_master_blob_sql(self):
        # SQLite parses a BLOB SQL up to its first NUL and keeps the rest; the dump writes the
        # BLOB as a Python repr (`zor\x00blax`). Here the rest holds the term, split by a NUL
        # and across overflow pages. Red at 3f215c46: exit 0.
        for pad in range(800, 4000):
            conn = sqlite3.connect(":memory:")
            conn.execute("PRAGMA page_size=1024")
            conn.execute("CREATE VIEW v AS SELECT 1")
            conn.execute("PRAGMA writable_schema=ON")
            sql = b"CREATE VIEW v AS SELECT 1\0" + b"." * pad + b" zor\0blax " + b"." * 3000
            conn.execute("UPDATE sqlite_master SET sql=? WHERE name='v'", (sql,))
            conn.commit()
            data = conn.serialize()
            conn.close()
            if CANARY.encode() not in stripped(data):
                break
        else:
            raise AssertionError("no split found")
        self.assertHit("blobsql.db", data, "0.3")

    def test_sqlite_blob_holding_a_gz(self):
        conn = sqlite3.connect(":memory:")
        conn.execute("CREATE TABLE t(a, b)")
        conn.execute("INSERT INTO t VALUES (?, ?)", ("clean", gz(b"zorblax\n")))
        conn.commit()
        data = conn.serialize()
        self.assertNotIn(CANARY.encode(), stripped(data))
        path = self.put("gzblob.db", data)
        r = self.screen(path)
        self.assertEqual(r.returncode, 1, r.stderr)
        # The BLOB's own layer (0.2.<value>), decompressed (.1).
        self.assertTrue(any(re.fullmatch(r"0\.2\.[0-9]+\.1", layer)
                            for _, _, layer in self.hits(r)), r.stdout)

    def test_sqlite_master_names_and_sql(self):
        """Table, index and column names and the schema's SQL text (layer .3)."""
        for what, sql in (("table", f"CREATE TABLE {CANARY}_t(a)"),
                          ("column", f"CREATE TABLE t({CANARY}_col)"),
                          ("index", f"CREATE TABLE t(a); CREATE INDEX {CANARY}_i ON t(a)")):
            with self.subTest(what):
                conn = sqlite3.connect(":memory:")
                conn.executescript(sql)
                path = self.put(f"{what}.db", conn.serialize())
                r = self.screen(path)
                self.assertEqual(r.returncode, 1, r.stderr)
                self.assertIn((f"{what}.db", 1, "0.3"), self.hits(r))

    def test_sidecar_files_are_screened_raw(self):
        db = self.put("side/s.db", split_db(str, blob=False).replace(b" zor", b" xyz"))
        for suffix in ("-wal", "-shm", "-journal"):
            with self.subTest(suffix):
                side = self.put(f"side/s.db{suffix}", b"\0\1 zorblax \2")
                r = self.screen(db)  # the DB alone: its sidecar is screened beside it
                self.assertEqual(r.returncode, 1, r.stderr)
                self.assertEqual(self.hits(r), {(f"s.db{suffix}", 1, "0")})
                r = self.screen(self.tmp / "side")  # both given: screened once
                self.assertEqual(r.stdout.count("\n"), 1, r.stdout)
                side.unlink()
        self.assertClean("side/s.db", db.read_bytes())

    def test_a_sidecar_that_cannot_be_screened_refuses_the_db(self):
        db = self.put("side/s.db", split_db(str, blob=False).replace(b" zor", b" xyz"))
        (self.tmp / "side/s.db-wal").symlink_to(self.tmp / "elsewhere")
        r = self.screen(db)
        self.assertEqual(r.returncode, 2)
        self.assertIn("s.db: a sidecar file (-wal, -shm, -journal) cannot be screened", r.stderr)

    def test_sqlite_inside_a_tar(self):
        data = split_db(str, blob=False)
        self.assertHit("db.tgz", tar_bytes({f"{MEMBER}.db": data}, gz), "0.1.1.1")

    def test_machine_mode_and_a_list_on_stdin(self):
        a = self.put("a.txt", b"zorblax\n")
        b = self.put("b.txt", b"clean\n")
        r = subprocess.run([sys.executable, str(SCREEN), "--machine", "--files0-from", "-"],
                           input=f"{b}\0{a}\0".encode(), capture_output=True, env=self.env)
        self.assertEqual((r.returncode, r.stdout), (1, b"hit\t2\t1\t0\t1\n"))


PNG = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x01\0\0\0\x01\x08\x02\0\0\0\x90wS\xde"
ELF = b"\x7fELF\x02\x01\x01\0" + b"\0" * 56


class TestMemberKinds(Base):
    """A tar or zip member must be text (valid UTF-8, no NUL byte) or a SQLite file, judged by
    what it decompresses to; any other member refuses the file and is named (addendum 1)."""

    REFUSAL = re.compile(r"exchange-screen: refused: .*: layer (?P<layer>[0-9.]+): a member that "
                         r"is neither text nor SQLite \(member (?P<k>[0-9]+), (?P<size>[0-9]+) "
                         r"bytes, name (?P<name>.*)\)")

    def refusals(self, r) -> list[tuple[str, int, int, str]]:
        return [(m["layer"], int(m["k"]), int(m["size"]), m["name"])
                for m in map(self.REFUSAL.fullmatch, r.stderr.splitlines()) if m]

    def test_png_and_elf_members_refuse_and_are_named(self):
        members = {"notes.txt": b"clean\n", "plot.png": PNG, "tool.bin": ELF}
        path = self.put("kinds.tar", tar_bytes(members))
        r = self.screen(path)
        self.assertEqual((r.returncode, r.stdout), (2, ""), r.stderr)
        self.assertEqual(self.refusals(r), [("0.2", 2, len(PNG), "plot.png"),
                                            ("0.3", 3, len(ELF), "tool.bin")])

    def test_a_name_that_hits_is_withheld(self):
        path = self.put("named.tar", tar_bytes({f"{CANARY}-{MEMBER}.png": PNG}))
        r = self.screen(path)
        self.assertEqual(r.returncode, 2)
        self.assertEqual(self.refusals(r), [("0.1", 1, len(PNG), "[withheld]")])

    def test_a_compressed_member_counts_by_what_it_holds(self):
        text_gz, png_gz = gz(b"clean text\n"), gz(PNG)
        self.assertClean("text-gz.tar", tar_bytes({"a.txt.gz": text_gz}))
        r = self.screen(self.put("png-gz.tar", tar_bytes({"a.gz": png_gz})))
        self.assertEqual(r.returncode, 2)
        self.assertEqual(self.refusals(r), [("0.1", 1, len(png_gz), "a.gz")])

    def test_text_and_sqlite_members_pass(self):
        db = split_db(str, blob=False).replace(b" zor", b" xyz")
        members = {"a.txt": "UTF-8 text: café\n".encode(), "b.db": db, "empty": b""}
        self.assertClean("ok.tar", tar_bytes(members))

    def test_invalid_utf8_or_a_nul_refuses(self):
        for name, data in (("latin1.txt", "café".encode("latin-1")), ("nul.txt", b"a\0b\n"),
                           ("cut.txt", "é".encode()[:1])):
            with self.subTest(name):
                r = self.screen(self.put(f"{name}.tar", tar_bytes({name: data})))
                self.assertEqual(r.returncode, 2)
                self.assertEqual(self.refusals(r), [("0.1", 1, len(data), name)])

    def test_an_archive_member_refuses(self):
        inner = tar_bytes({"x.txt": b"clean\n"})
        r = self.screen(self.put("outer.tar", tar_bytes({"inner.tar": inner})))
        self.assertEqual(r.returncode, 2)
        self.assertEqual(self.refusals(r), [("0.1", 1, len(inner), "inner.tar")])

    def test_zip_member_kinds(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("a.txt", b"clean\n")
            zf.writestr("b.png", PNG)
        r = self.screen(self.put("k.zip", buf.getvalue()))
        self.assertEqual(r.returncode, 2)
        self.assertEqual(self.refusals(r), [("0.2", 2, len(PNG), "b.png")])

    def test_a_hit_and_a_refused_member_both_print(self):
        r = self.screen(self.put("both.tar", tar_bytes({"a.txt": b"zorblax\n", "b.png": PNG})))
        self.assertEqual(r.returncode, 2)
        self.assertIn(("both.tar", 1, "0.1"), self.hits(r))
        self.assertEqual(self.refusals(r), [("0.2", 2, len(PNG), "b.png")])


class TestSkippedBytes(Base):
    """Bytes a parser would skip are read and screened: a zip member past its stated size, a zip
    folder entry, a tar member of a type tarfile does not know. Such an entry that holds data
    refuses the file and is named (I-1133 rework)."""

    REFUSAL = re.compile(r"exchange-screen: refused: .*: layer (?P<layer>[0-9.]+): (?P<why>[^(]+) "
                         r"\(member [0-9]+, (?P<size>[0-9]+) bytes, name (?P<name>.*)\)")
    DATA = b"a zorblax b\n" * 10

    def refusals(self, r) -> list[tuple[str, str, int, str]]:
        return [(m["layer"], m["why"], int(m["size"]), m["name"])
                for m in map(self.REFUSAL.fullmatch, r.stderr.splitlines()) if m]

    @staticmethod
    def zip_of(name: str, data: bytes, method=zipfile.ZIP_DEFLATED, stated=None,
               crc=True) -> bytes:
        """A one-entry zip; `stated` overwrites the size both headers give, and `crc=False`
        zeroes the CRC they give."""
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as zf:
            zf.writestr(zipfile.ZipInfo(name), data, compress_type=method)
        raw = bytearray(buf.getvalue())
        local, central = raw.find(b"PK\x03\x04"), raw.find(b"PK\x01\x02")
        if stated is not None:
            size = stated.to_bytes(4, "little")
            raw[local + 22:local + 26] = raw[central + 24:central + 28] = size
        if not crc:
            raw[local + 14:local + 18] = raw[central + 16:central + 20] = bytes(4)
        return bytes(raw)

    @staticmethod
    def typed_tar(kind: bytes, data: bytes) -> bytes:
        """A tar whose first member has type `kind` and holds `data`, then a clean text file."""
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tf:
            info = tarfile.TarInfo("m")
            info.type, info.size = kind, len(data)
            if kind in (tarfile.SYMTYPE, tarfile.LNKTYPE):
                info.linkname = "x"
            tf.addfile(info, io.BytesIO(data))
            info = tarfile.TarInfo("after.txt")
            info.size = 3
            tf.addfile(info, io.BytesIO(b"ok\n"))
        return buf.getvalue()

    def test_a_zip_folder_entry_that_holds_data_refuses(self):
        # Red at 827bf6a7: the folder entry was skipped unread, and this exited 0.
        data = self.zip_of("adir/", self.DATA)
        self.assertNotIn(CANARY.encode(), stripped(data))
        r = self.screen(self.put("dir.zip", data))
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertIn(("dir.zip", 1, "0.1"), self.hits(r))
        self.assertEqual(self.refusals(r),
                         [("0.1", "a folder entry that holds data", len(self.DATA), "adir/")])
        r = self.screen(self.put("dir-clean.zip", self.zip_of("adir/", b"clean\n")))
        self.assertEqual((r.returncode, r.stdout), (2, ""), r.stderr)
        self.assertEqual(self.refusals(r), [("0.1", "a folder entry that holds data", 6, "adir/")])

    def test_an_empty_zip_folder_entry_passes(self):
        for method in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
            with self.subTest(method):
                self.assertClean(f"empty-{method}.zip", self.zip_of("adir/", b"", method))

    def test_a_zip_member_holding_more_than_its_stated_size_refuses(self):
        # zipfile stops at the stated size; the stream is read to its end. With the CRC zeroed
        # too, the stated size 0 cases were red at 827bf6a7 (exit 0).
        for name in ("adir/", "a.txt"):
            for crc in (True, False):
                with self.subTest(name=name, crc=crc):
                    data = self.zip_of(name, self.DATA, stated=0, crc=crc)
                    self.assertRefused("past.zip", data)

    def test_a_tar_member_of_an_unknown_type_that_holds_data_refuses(self):
        # tarfile skips the data of a type it does not know. Red at 827bf6a7: exit 0.
        packed = gz(self.DATA)
        for kind in (b"Z", b"V", b"D"):
            with self.subTest(kind):
                r = self.screen(self.put("odd.tar", self.typed_tar(kind, packed)))
                self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
                self.assertIn(("odd.tar", 1, "0.1.1"), self.hits(r))
                self.assertEqual(self.refusals(r), [(
                    "0.1", "a member of a type it does not know, that holds data", len(packed),
                    "m")])
        self.assertClean("odd-empty.tar", self.typed_tar(b"Z", b""))

    def test_a_sqlite_file_with_free_pages_refuses(self):
        # sqlite3 never reads a free page; a deleted record's overflow chain there can split a
        # term across pages that are not adjacent. Red at 70dd2071: exit 0.
        conn = sqlite3.connect(":memory:")
        conn.execute("PRAGMA page_size=1024")
        conn.execute("CREATE TABLE t(v)")
        conn.execute("INSERT INTO t VALUES (?)", ("kept\n",))
        conn.execute("INSERT INTO t VALUES (?)", ("." * 5000,))
        conn.execute("DELETE FROM t WHERE length(v) > 100")
        conn.commit()
        self.assertGreater(conn.execute("PRAGMA freelist_count").fetchone()[0], 0)
        data = conn.serialize()
        conn.execute("VACUUM")
        vacuumed = conn.serialize()
        conn.close()
        for name, blob in (("free.db", data), ("free.tar", tar_bytes({"x.db": data}))):
            with self.subTest(name):
                r = self.screen(self.put(name, blob))
                self.assertEqual((r.returncode, r.stdout), (2, ""), r.stderr)
                self.assertRegex(r.stderr, r"refused: .*: layer [0-9.]+: the SQLite file has "
                                           r"free pages \([0-9]+\); VACUUM it before sending")
        self.assertClean("vacuumed.db", vacuumed)

    def test_bytes_after_the_tar_end_refuse(self):
        # tarfile stops at the first zero block; `tar -i` reads on. Red at 3f215c46: exit 0.
        tar = tar_bytes({"a.txt": b"ok\n"})
        hidden = tar_bytes({"hidden.gz": gz(self.DATA)})
        for name, data in (("tail-gz.tar", tar + gz(self.DATA)),
                           ("tail-member.tar", tar[:1024] + bytes(512) + hidden)):
            with self.subTest(name):
                self.assertRefused(name, data)
        self.assertClean("padded.tar", tar + bytes(10240))

    def test_zip_bytes_that_no_record_holds_refuse(self):
        # A member the central directory does not list, before the first member or before the
        # central directory: a streaming reader finds it. Red at 3f215c46: exit 0.
        orphan = self.zip_of("hidden.txt", self.DATA)
        orphan = orphan[:orphan.find(b"PK\x01\x02")]
        clean = self.zip_of("ok.txt", b"clean\n")
        cd, eocd = clean.find(b"PK\x01\x02"), clean.rfind(b"PK\x05\x06")
        end = bytearray(clean[eocd:])
        end[16:20] = (int.from_bytes(end[16:20], "little") + len(orphan)).to_bytes(4, "little")
        for name, data in (("prefix.zip", orphan + clean),
                           ("middle.zip", clean[:cd] + orphan + clean[cd:eocd] + bytes(end))):
            with self.subTest(name):
                self.assertEqual(zipfile.ZipFile(io.BytesIO(data)).namelist(), ["ok.txt"])
                self.assertRefused(name, data)

    def test_zips_with_data_descriptors_or_no_members_pass(self):
        class Unseekable(io.RawIOBase):
            def __init__(self):
                self.data = bytearray()

            def writable(self):
                return True

            def write(self, b):
                self.data += b
                return len(b)

        out = Unseekable()
        with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("a.txt", b"clean\n" * 100)
            zf.writestr("d/", b"")
            zf.writestr("b.txt", b"x\n")
        self.assertTrue(all(i.flag_bits & 0x08 for i in
                            zipfile.ZipFile(io.BytesIO(bytes(out.data))).infolist()))
        self.assertClean("descriptors.zip", bytes(out.data))
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as zf:
            zf.comment = b"a comment"
        self.assertClean("empty.zip", buf.getvalue())

    def test_a_tar_link_folder_or_device_that_holds_data_refuses(self):
        # tarfile reads such a member's data blocks as the next header, which is bad.
        for kind in (tarfile.DIRTYPE, tarfile.SYMTYPE, tarfile.LNKTYPE, tarfile.FIFOTYPE,
                     tarfile.CHRTYPE):
            with self.subTest(kind):
                self.assertRefused("dev.tar", self.typed_tar(kind, gz(self.DATA)))


class TestFailClosed(Base):
    """A layer that cannot be read whole refuses (exit 2), never passes."""

    def test_truncated_tar(self):
        members = {f"{MEMBER}-1.txt": b"a" * 3000, f"{MEMBER}-2.txt": b"b" * 3000}
        data = tar_bytes(members)
        self.assertRefused("mid.tar", data[:2000])  # inside a member
        self.assertRefused("edge.tar", data[:512 + 3072])  # at a member boundary, no end block
        self.assertRefused("header.tar", data[:512 + 3072 + 100])  # inside a header

    def test_truncated_gz(self):
        data = gz(os.urandom(5000))
        self.assertRefused("cut.gz", data[:-10])
        self.assertRefused("garbage.gz", data + b"not a stream")
        self.assertClean("padded.gz", data + b"\0" * 7)  # gzip allows NUL padding

    def test_truncated_bz2_and_xz(self):
        for name, comp in (("cut.bz2", bz2.compress), ("cut.xz", lzma.compress)):
            self.assertRefused(name, comp(os.urandom(5000))[:-10])

    def test_bomb_past_the_ratio_cap(self):
        data = gz(b"\0" * (20 << 20))
        self.assertRefused("ratio.gz", data, "--max-ratio", "100")
        self.assertClean("fine.gz", data, "--max-ratio", "5000")

    def test_bomb_past_the_size_cap(self):
        # The ratio cap set out of the way, so only the size cap can refuse.
        data = gz(b"\0" * (20 << 20))
        self.assertRefused("size.gz", data, "--max-ratio", "1e9", "--max-expand", str(2 << 20))
        self.assertClean("size-ok.gz", data, "--max-ratio", "1e9", "--max-expand", str(21 << 20))
        # A tar's members add up: each layer alone is under the cap, together they pass it.
        members = {f"{MEMBER}-{i}.gz": gz(b"a" * (1 << 20)) for i in range(3)}
        self.assertRefused("sum.tar", tar_bytes(members), "--max-ratio", "1e9",
                           "--max-expand", str(2 << 20))

    def test_nested_db_past_the_spool_cap(self):
        db = split_db(str, blob=False).replace(b" zor", b" xyz")
        data = tar_bytes({f"{MEMBER}.db": db})
        self.assertRefused("spool.tar", data, "--max-spool", str(len(db) - 1))
        self.assertClean("spool-ok.tar", data, "--max-spool", str(len(db)))

    def test_depth_past_the_limit(self):
        data = b"clean\n"
        for _ in range(4):
            data = gz(data)
        self.assertRefused("deep.gz", data, "--max-depth", "3")
        self.assertClean("deep-ok.gz", data, "--max-depth", "4")

    def test_unsupported_compression(self):
        self.assertRefused("x.lz4", b"\x04\x22\x4d\x18" + os.urandom(100))

    def test_corrupt_sqlite(self):
        data = bytearray(split_db(str, blob=False))
        data[1024] = 0xFF  # the table's root page: no page type
        self.assertRefused("bad.db", bytes(data))

    def test_link_and_missing_path(self):
        target = self.put("t.txt", b"clean\n")
        (self.tmp / "link").symlink_to(target)
        r = self.screen(self.tmp / "link", self.tmp / "missing")
        self.assertEqual(r.returncode, 2)
        self.assertEqual(r.stderr.count("refused"), 2)

    def test_bad_patterns_file_refuses(self):
        path = self.put("a.txt", b"clean\n")
        for text in ("[always]\na*\n", "[always]\n(unclosed\n", "zorblax\n", "[other]\nx\n",
                     "# nothing\n", "[public-owners]\nnot ok!\n"):
            with self.subTest(text):
                self.patterns.write_text(text)
                r = self.screen(path)
                self.assertEqual((r.returncode, r.stdout), (2, ""), r.stderr)
        r = self.screen(path, env={"PUSH_GUARD_PATTERNS": str(self.tmp / "none.conf")})
        self.assertEqual(r.returncode, 2)

    def test_sha_line_names_the_patterns_file(self):
        import hashlib
        r = self.screen(self.put("a.txt", b"clean\n"))
        sha = hashlib.sha256(self.patterns.read_bytes()).hexdigest()
        self.assertEqual(r.stderr, f"exchange-screen: terms sha256 {sha}\n")


if __name__ == "__main__":
    unittest.main()
