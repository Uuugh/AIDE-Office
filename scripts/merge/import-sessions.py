#!/usr/bin/env python3
"""Import session JSON exports into the RUNNING service. Only adds: 409 = already there = skipped.
Usage: import-sessions.py EXPORT_DIR [BASE_URL]      (BASE_URL default http://127.0.0.1:4096)
Order: parents before children. A session already there with FEWER messages than the export is
reported as PARTIAL (not changed): back up, delete it with the API, run this again.
Never prints the password. Fixes older exports on the way (see fix())."""
import base64, glob, json, os, sys, urllib.request, urllib.error

d = sys.argv[1]
base = sys.argv[2].rstrip("/") if len(sys.argv) > 2 else ""
pw = os.environ.get("OPENCODE_PASSWORD", "")
for f in ("~/.config/opencode/service.json", "~/.local/state/opencode/service.json"):
    if os.path.exists(os.path.expanduser(f)):
        svc = json.load(open(os.path.expanduser(f)))
        pw = pw or svc.get("password", "")
        # the service listens on 127.0.0.1 and the port of its url
        if not base and svc.get("url"): base = "http://127.0.0.1:" + svc["url"].rsplit(":", 1)[1]
base = base or "http://127.0.0.1:4096"
auth = "Basic " + base64.b64encode(("opencode:" + pw).encode()).decode()


def call(method, path, body=None):
    req = urllib.request.Request(base + path, method=method, headers={"Authorization": auth, "Content-Type": "application/json"},
                                 data=json.dumps(body).encode() if body is not None else None)
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def fix(ex):
    """Older exports: parts must be text/reasoning/tool; tool parts need id/name/state.content;
    assistant needs agent/model/finish in the enum + rawFinish string; user/part need time.created."""
    for m in ex.get("messages", []):
        t = (m.get("time") or {}).get("created", 0)
        m.setdefault("time", {}).setdefault("created", t)
        if m.get("type") == "assistant" or m.get("role") == "assistant":
            m.setdefault("agent", "build")
            if isinstance(m.get("finish"), str) is False or m.get("finish") not in ("stop", "length", "tool-calls", "content-filter", "error", "other", "unknown"):
                m["finish"] = "stop"
            m["rawFinish"] = str(m.get("rawFinish") or m["finish"])
        keep = []
        for p in m.get("parts", m.get("content", [])) or []:
            if p.get("type") not in ("text", "reasoning", "tool"):
                continue
            p.setdefault("time", {}).setdefault("created", t)
            if p["type"] == "tool":
                p.setdefault("id", p.get("callID", "call"))
                p.setdefault("name", p.get("tool", "tool"))
                p.setdefault("state", {}).setdefault("content", [])
            keep.append(p)
        if "parts" in m: m["parts"] = keep
        elif "content" in m: m["content"] = keep
    return ex


items = [json.load(open(f)) for f in sorted(glob.glob(os.path.join(d, "ses_*.json")))]
by_id = {i["info"]["id"]: i for i in items}
order, seen = [], set()
def visit(i):
    pid = i["info"].get("parentID")
    if pid in by_id and pid not in seen: visit(by_id[pid])
    if i["info"]["id"] not in seen: seen.add(i["info"]["id"]); order.append(i)
for i in items: visit(i)
res = {"imported": 0, "skipped": 0, "partial": 0, "failed": 0}
for i in order:
    sid = i["info"]["id"]
    i.setdefault("location", i["info"].get("location"))
    code, body = call("POST", "/api/experimental/session/import", fix(i))
    if code == 409:
        c2, b2 = call("GET", "/api/session/%s/message?limit=10000" % sid)
        have = len(json.loads(b2).get("data", [])) if c2 == 200 else -1
        if 0 <= have < len(i.get("messages", [])):
            res["partial"] += 1; print("PARTIAL", sid, have, "<", len(i["messages"]))
        else:
            res["skipped"] += 1
    elif code in (200, 201): res["imported"] += 1
    else: res["failed"] += 1; print("FAILED", sid, code)
print(res)
sys.exit(1 if res["failed"] else 0)
