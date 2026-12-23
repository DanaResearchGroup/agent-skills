"""A writer that rewrites a file between a reader's first fstat and its read, for the exchange
read-race tests (exchange-pull's heartbeat, exchange-relay-watch's stamp and run status)."""

import contextlib
import os
from pathlib import Path
from unittest import mock


@contextlib.contextmanager
def rewritten_during_read(path: Path, text: str):
    """os.read, except that its first read of the file now at `path` first rewrites that file
    in place with `text` and a later mtime: a writer between the reader's first fstat and its
    read. Yields a list that holds True once the rewrite happened."""
    real = os.read
    done = []

    def read(fd, n):
        if not done:
            try:
                st, cur = os.fstat(fd), os.stat(path)
            except OSError:
                st = cur = None
            if cur is not None and (st.st_dev, st.st_ino) == (cur.st_dev, cur.st_ino):
                done.append(True)
                with open(path, "r+b") as fh:
                    fh.write(text.encode())
                    fh.truncate()
                later = cur.st_mtime_ns + 10**9
                os.utime(path, ns=(later, later))
        return real(fd, n)

    with mock.patch.object(os, "read", read):
        yield done
