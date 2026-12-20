#!/usr/bin/env python3 -I
"""Test: can a reader open the staff store when its folder and file are read-only?

Stands in for a read-only volume: chmod removes the write bit, so no process can
create the -wal and -shm files next to the store. A real read-only mount is
stronger than chmod (the owner cannot undo it), so this test is a floor, not a proof.

Usage: test-store-readonly.py [WORKDIR]
Prints one line per check: ok or FAIL, then a summary. Exit: 0 all ok, 1 a check failed.
"""
import os
import sqlite3
import sys
import tempfile

results = []


def check(name, fn, counted=True):
    try:
        detail = fn()
        if counted:
            results.append(True)
        print('ok   %s%s' % (name, (' (%s)' % detail) if detail else ''))
    except Exception as e:  # report the error, keep going
        if counted:
            results.append(False)
        print('%s %s: %s: %s' % ('FAIL' if counted else 'INFO', name, type(e).__name__, e))


def make_store(folder, mode):
    path = os.path.join(folder, 'store-%s.db' % mode)
    c = sqlite3.connect(path)
    c.execute('PRAGMA journal_mode=%s' % mode)
    c.execute('CREATE TABLE IF NOT EXISTS task (id TEXT PRIMARY KEY, title TEXT)')
    c.execute("INSERT OR REPLACE INTO task VALUES ('t1', 'test task')")
    c.commit()
    c.close()
    return path


def read_plain(path):
    c = sqlite3.connect(path)
    n = c.execute('SELECT count(*) FROM task').fetchone()[0]
    c.close()
    return 'rows=%d' % n


def read_immutable(path):
    c = sqlite3.connect('file:%s?mode=ro&immutable=1' % path, uri=True)
    n = c.execute('SELECT count(*) FROM task').fetchone()[0]
    c.close()
    return 'rows=%d' % n


def write_must_fail(path):
    c = sqlite3.connect('file:%s?mode=ro' % path, uri=True)
    try:
        c.execute("INSERT INTO task VALUES ('t2', 'x')")
        c.commit()
    except sqlite3.OperationalError:
        return 'refused as expected'
    finally:
        c.close()
    raise AssertionError('a read-only connection wrote a row')


def main(argv):
    work = argv[1] if len(argv) > 1 else tempfile.mkdtemp(prefix='store-ro-')
    os.makedirs(work, exist_ok=True)
    folder = os.path.join(work, 'store')
    os.makedirs(folder, exist_ok=True)

    wal = make_store(folder, 'wal')
    delete = make_store(folder, 'delete')

    # Lock the folder: no new files, and the stores are read-only.
    os.chmod(folder, 0o555)
    for p in (wal, delete):
        os.chmod(p, 0o444)
    try:
        check('DELETE journal: plain reader opens a locked folder', lambda: read_plain(delete))
        # Known limit, not counted: WAL needs a writable folder for its -shm file.
        check('WAL journal: plain reader opens a locked folder (known limit)', lambda: read_plain(wal), counted=False)
        check('WAL journal: immutable reader opens a locked folder', lambda: read_immutable(wal))
        check('read-only connection refuses a write', lambda: write_must_fail(delete))
    finally:
        os.chmod(folder, 0o755)
        for p in (wal, delete):
            os.chmod(p, 0o644)

    ok = all(results)
    print('summary: %d of %d ok' % (sum(results), len(results)))
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv))
