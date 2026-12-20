#!/usr/bin/env python3
"""Apply the things a merge brings before the first session. Idempotent. Never prints values.
Runs from the container entrypoint BEFORE opencode starts, as the aide user, so no service holds the database.
Reads:  <state>/aide/merge-staging/old/   (a read-only copy of the user's old data)
Does:   1. logins: for each integration_id (mcp_* too) with NO active row in the live DB, one active row of the old
           opencode.db. An integration that already has an active row is never touched or duplicated.
           Needs the live DB with its credential table; before the first start it does not exist, so
           the rows wait and are applied at the NEXT container start (the service is stopped then).
        2. ~/.claude/.credentials.json from the old copy, only if the new home has none (chmod 600).
        3. ~/.ssh/id_ed25519 and id_ed25519.pub from the old copy, only if the new home has none (chmod 600/644, checks writability of ~/.ssh first).
        4. config: opencode.jsonc of the old copy; ONLY missing mcp servers, plugins and providers entries are
           added. Nothing else (agents, model, experimental, provider, compaction...) and nothing is replaced or
           removed. A backup of the new file is kept when it changes.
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


def add_named(new, old, path, added):
    """Add the entries of old that new lacks, by name. Existing entries are never changed."""
    for name, v in old.items():
        if name not in new:
            new[name] = v; added.append("%s/%s" % (path, name))


def add_section(new, old, key, added):
    """mcp and providers: flat (key.<name>) or nested (key.servers.<name>, key.entries...). If both files have a
    nested dict of the same name whose values are all dicts of dicts, merge one level deeper per name."""
    if not isinstance(old.get(key), dict): return
    if key not in new: new[key] = {}
    if not isinstance(new[key], dict): return
    for name, v in old[key].items():
        if name == "servers" and isinstance(v, dict) and isinstance(new[key].get("servers"), dict):
            add_named(new[key]["servers"], v, key + "/servers", added)   # v2: mcp.servers.<name>
        elif name not in new[key]:
            new[key][name] = v; added.append("%s/%s" % (key, name))


def add_missing(new, old):
    """Add ONLY missing mcp servers, plugins and providers entries. Existing entries are never changed."""
    added = []
    for k in ("mcp", "providers"):
        add_section(new, old, k, added)
    for k in ("plugin", "plugins"):
        if isinstance(old.get(k), list):
            if k not in new: new[k] = []
            if isinstance(new[k], list):
                for x in old[k]:
                    if x not in new[k]:
                        new[k].append(x); added.append(k + "[]")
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
        has_active = "active" in cols
        done = {r[0] for r in d.execute("select integration_id from credential" + (" where active=1" if has_active else ""))}
        added = []
        q = "select %s from credential" % ",".join(cols) + (" where active=1" if has_active else "")
        for r in c.execute(q + " order by integration_id, id"):
            row = dict(zip(cols, r))
            if row["integration_id"] in done: continue
            if d.execute("select 1 from credential where id=?", (row["id"],)).fetchone(): continue
            d.execute("insert into credential (%s) values (%s)" % (",".join(cols), ",".join("?" * len(cols))), r)
            done.add(row["integration_id"]); added.append(row["integration_id"])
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


def ssh_key(home, stage):
    ssh_dir = os.path.join(home, ".ssh")
    if not os.access(ssh_dir, os.W_OK) and os.path.exists(ssh_dir):
        return "ssh key: not restored because ~/.ssh is read-only"
    src_priv = find(stage, "id_ed25519")
    src_pub = find(stage, "id_ed25519.pub")
    if not src_priv or not src_pub:
        return "ssh key: none in the old copy"
    dst_priv = os.path.join(ssh_dir, "id_ed25519")
    dst_pub = os.path.join(ssh_dir, "id_ed25519.pub")
    if os.path.exists(dst_priv):
        return "ssh key: the new home has one, kept"
    try:
        os.makedirs(ssh_dir, exist_ok=True)
        shutil.copyfile(src_priv, dst_priv)
        os.chmod(dst_priv, 0o600)
        shutil.copyfile(src_pub, dst_pub)
        os.chmod(dst_pub, 0o644)
        return "ssh key: copied"
    except OSError as e:
        if not os.access(ssh_dir, os.W_OK):
            return "ssh key: not restored because ~/.ssh is read-only"
        return "ssh key: not applied (%s)" % type(e).__name__


def config(home, stage):
    old = find(stage, "opencode.jsonc") or find(stage, "opencode.json")
    new = os.path.join(home, ".config/opencode/opencode.jsonc")
    if not old: return "config: none in the old copy"
    try:
        o = loadc(old)
        if not os.path.exists(new):
            os.makedirs(os.path.dirname(new), exist_ok=True)
            n = {}
            added = add_missing(n, o)
            if not added: return "config: nothing to add"
            with open(new, "w") as f: json.dump(n, f, indent=2)
            os.chmod(new, 0o600)
            return "config: new file with %s" % ", ".join(added)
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
    for f in (config, claude, ssh_key, logins):
        print(f(home, stage))
