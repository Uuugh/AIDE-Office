#!/usr/bin/env python3
"""Apply the two things a merge brings before the first session. Idempotent. Never prints values.
Runs from the container entrypoint BEFORE opencode starts, as the aide user, so no service holds the database.
Reads:  <state>/aide/merge-staging/old/   (a read-only copy of the user's old data)
Does:   1. logins: credential rows of the old opencode.db that the live DB lacks (by integration_id + label).
           Needs the live DB with its credential table; before the first start it does not exist, so
           the rows wait and are applied at the NEXT container start (the service is stopped then).
        2. ~/.claude/.credentials.json from the old copy, only if the new home has none (chmod 600).
        3. config: opencode.jsonc of the old copy; keys the new file lacks are ADDED (also MCPs, plugins,
           providers). Nothing is replaced or removed. A backup of the new file is kept when it changes.
Usage: merge-apply.py HOME
Exit 0 always, unless the arguments are wrong."""
import json
import os
import re
import shutil
import sqlite3
import sys
import time


def find(root, name):
    """The shallowest file called name below root (hidden folders included)."""
    hits = [os.path.join(d, name) for d, _, files in os.walk(root) if name in files]
    return min(hits, key=lambda p: p.count("/")) if hits else None


def loadc(path):
    """Parse JSONC: // and /* */ comments (outside strings) and trailing commas."""
    s, out, i, q = open(path, encoding="utf-8").read(), [], 0, False
    while i < len(s):
        c = s[i]
        if q:
            out.append(c)
            if c == "\\":
                out.append(s[i + 1]); i += 1
            elif c == '"':
                q = False
        elif c == '"':
            q = True; out.append(c)
        elif s.startswith("//", i):
            while i < len(s) and s[i] != "\n": i += 1
            continue
        elif s.startswith("/*", i):
            i = s.index("*/", i) + 1
        else:
            out.append(c)
        i += 1
    return json.loads(re.sub(r",(\s*[}\]])", r"\1", "".join(out)))


def add_missing(new, old, path=""):
    """Add what old has and new lacks. Dicts recursively, lists of plain values as a union. Returns the added paths."""
    added = []
    for k, v in old.items():
        p = path + "/" + k
        if k not in new:
            new[k] = v; added.append(p)
        elif isinstance(v, dict) and isinstance(new[k], dict):
            added += add_missing(new[k], v, p)
        elif isinstance(v, list) and isinstance(new[k], list):
            for x in v:
                if x not in new[k]:
                    new[k].append(x); added.append(p + "[]")
    return added


def logins(home, stage):
    old = find(stage, "opencode.db")
    live = os.path.join(home, ".local/share/opencode/opencode.db")
    if not old: return "logins: no old database in the staging folder"
    if not os.path.exists(live): return "logins: waiting, the live database does not exist yet (applied at the next start)"
    d = sqlite3.connect(live)
    try:
        if not d.execute("select 1 from sqlite_master where name='credential'").fetchone():
            return "logins: waiting, the live database has no credential table yet"
        c = sqlite3.connect("file:" + old + "?mode=ro", uri=True)
        cols = [r[1] for r in d.execute("pragma table_info(credential)")]
        cols = [x for x in cols if x in [r[1] for r in c.execute("pragma table_info(credential)")]]
        have = {(r[0], r[1]) for r in d.execute("select integration_id, label from credential")}
        added = []
        for r in c.execute("select %s from credential" % ",".join(cols)):
            row = dict(zip(cols, r))
            if (row["integration_id"], row.get("label")) in have: continue
            if d.execute("select 1 from credential where id=?", (row["id"],)).fetchone(): continue
            d.execute("insert into credential (%s) values (%s)" % (",".join(cols), ",".join("?" * len(cols))), r)
            have.add((row["integration_id"], row.get("label"))); added.append(row["integration_id"])
        d.commit()
        return "logins: added %d (%s)" % (len(added), ", ".join(sorted(set(added))) or "none")
    except sqlite3.Error as e:
        return "logins: not applied (%s)" % type(e).__name__
    finally:
        d.close()


def claude(home, stage):
    src, dst = find(stage, ".credentials.json"), os.path.join(home, ".claude/.credentials.json")
    if not src: return "claude login: none in the old copy"
    if os.path.exists(dst): return "claude login: the new home has one, kept"
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copyfile(src, dst); os.chmod(dst, 0o600)
    return "claude login: copied"


def config(home, stage):
    old = find(stage, "opencode.jsonc") or find(stage, "opencode.json")
    new = os.path.join(home, ".config/opencode/opencode.jsonc")
    if not old: return "config: none in the old copy"
    try:
        o = loadc(old)
        if not os.path.exists(new):
            os.makedirs(os.path.dirname(new), exist_ok=True)
            with open(new, "w") as f: json.dump(o, f, indent=2)
            os.chmod(new, 0o600)
            return "config: new file made from the old one"
        n = loadc(new)
        added = add_missing(n, o)
        if not added: return "config: nothing missing"
        shutil.copy2(new, new + ".bak-" + time.strftime("%Y%m%d-%H%M%S"))
        with open(new, "w") as f: json.dump(n, f, indent=2)
        return "config: added %s (backup kept; comments in the file are lost)" % ", ".join(added)
    except (ValueError, OSError) as e:
        return "config: not applied (%s)" % type(e).__name__


if len(sys.argv) != 2: sys.exit(__doc__)
home = sys.argv[1]
stage = os.path.join(home, ".local/state/aide/merge-staging/old")
if os.path.isdir(stage):
    for f in (config, claude, logins):
        print(f(home, stage))
