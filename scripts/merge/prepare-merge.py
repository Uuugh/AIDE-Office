#!/usr/bin/env python3
"""Build a merged OpenCode DB from the LIVE one. Read-only on the live DB and on the old DB.
Usage: prepare-merge.py LIVE_DB OLD_DB OUT_DB NEW_FOLDER NEW_PROJECT_ID OLD_FOLDER [OLD_FOLDER ...]
Does: fresh snapshot of LIVE -> rewrite session folders OLD_FOLDER -> NEW_FOLDER (in the copy only)
      -> add the logins (credential rows) of OLD_DB that LIVE lacks, compared by integration_id + label
      -> integrity check. Never prints credential values. Never touches the running service.
Sessions of OLD_DB are NOT merged here: bring them in through the import API (see the handoff)."""
import os
import sqlite3
import sys

if len(sys.argv) < 7:
    sys.exit(__doc__)
live, old, out, new_dir, project = sys.argv[1:6]
old_dirs = sys.argv[6:]

for f in (out, out + "-wal", out + "-shm"):
    if os.path.exists(f):
        os.remove(f)
src = sqlite3.connect("file:" + live + "?mode=ro", uri=True)
dst = sqlite3.connect(out)
src.backup(dst)
src.close()
before = dst.execute("select count(*) from session_v2").fetchone()[0]
marks = ",".join("?" * len(old_dirs))
moved = dst.execute("update session_v2 set directory=?, project_id=? where directory in (%s)" % marks,
                    (new_dir, project, *old_dirs)).rowcount

added = 0
if old and os.path.exists(old):
    c = sqlite3.connect("file:" + old + "?mode=ro", uri=True)
    cols = [r[1] for r in dst.execute("pragma table_info(credential)")]
    ocols = [r[1] for r in c.execute("pragma table_info(credential)")]
    cols = [x for x in cols if x in ocols]
    label = "label" if "label" in cols else None
    have = {(r[0], r[1] if label else None) for r in dst.execute(
        "select integration_id, %s from credential" % (label or "null"))}
    for r in c.execute("select %s from credential" % ",".join(cols)).fetchall():
        row = dict(zip(cols, r))
        key = (row.get("integration_id"), row.get(label) if label else None)
        if key in have or dst.execute("select 1 from credential where id=?", (row["id"],)).fetchone():
            continue
        dst.execute("insert into credential (%s) values (%s)" % (",".join(cols), ",".join("?" * len(cols))), r)
        have.add(key)
        added += 1
dst.commit()
dst.execute("pragma wal_checkpoint(TRUNCATE)")
ok = dst.execute("pragma integrity_check").fetchone()[0]
after = dst.execute("select count(*) from session_v2").fetchone()[0]
elsewhere = dst.execute("select count(*) from session_v2 where directory in (%s)" % marks, old_dirs).fetchone()[0]
logins = sorted({r[0] for r in dst.execute("select integration_id from credential")})
dst.close()
for f in (out + "-wal", out + "-shm"):
    if os.path.exists(f):
        os.remove(f)
os.chmod(out, 0o600)
print("sessions %d->%d  folders rewritten %d  still in an old folder %d" % (before, after, moved, elsewhere))
print("logins:", logins, "(added %d)" % added)
print("integrity:", ok)
good = ok == "ok" and before == after and elsewhere == 0
print("READY: " + out if good else "NOT READY - do not swap")
sys.exit(0 if good else 1)
