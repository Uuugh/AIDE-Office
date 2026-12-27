#!/usr/bin/env bash
# Offline test of job 163: the sandbox key must not need the sandbox runner to see PATH_SECRETS.
# Run: bash tests/runner-secrets-test.sh [compose.yaml]   (needs python3 with PyYAML; no docker, no sudo)
# It renders compose.yaml and sandbox-runner/compose.yaml with a small ${VAR:-default} interpolator and checks
# three cases: PATH_SECRETS unset, inside PATH_STACK, and an absolute path outside PATH_STACK.
# Where docker exists it also runs `docker compose config` as an extra check; otherwise it prints SKIP.
# No secret value is read: only paths are looked at.
set -euo pipefail
repo=$(cd "$(dirname -- "$0")/.." && pwd)
main=${1:-$repo/compose.yaml}
runner=$repo/sandbox-runner/compose.yaml

python3 -I - "$main" "$runner" <<'PY'
import sys, os, yaml

main_f, runner_f = sys.argv[1], sys.argv[2]

def interp(s, env):
    """Expand ${VAR}, ${VAR:-default}, ${VAR:?msg}; defaults may nest."""
    out, i = "", 0
    while i < len(s):
        if s.startswith("${", i):
            depth, j = 1, i + 2
            while depth:
                depth += {"{": 1, "}": -1}.get(s[j], 0) if s[j] in "{}" else 0
                j += 1
            body = s[i + 2:j - 1]
            for op in (":-", ":?"):
                if op in body:
                    name, rest = body.split(op, 1)
                    break
            else:
                name, op, rest = body, None, ""
            val = env.get(name, "")
            if val == "":
                val = interp(rest, env) if op == ":-" else ""
            out += val
            i = j
        else:
            out += s[i]; i += 1
    return out

def render(node, env):
    if isinstance(node, str): return interp(node, env)
    if isinstance(node, list): return [render(x, env) for x in node]
    if isinstance(node, dict): return {k: render(v, env) for k, v in node.items()}
    return node

def host_source(src, stack):
    return os.path.normpath(src if os.path.isabs(src) else os.path.join(stack, src))

def inside(path, stack):
    return path == stack or path.startswith(stack.rstrip("/") + "/")

main = yaml.safe_load(open(main_f))
runner = yaml.safe_load(open(runner_f))
STACK = "/home/taichi/stacks/aide_stack"
cases = [
    ("unset",             {},                                          STACK + "/.secrets"),
    ("relative in stack", {"PATH_SECRETS": "./.secrets"},              STACK + "/.secrets"),
    ("absolute in stack", {"PATH_SECRETS": STACK + "/.secrets"},       STACK + "/.secrets"),
    ("outside the stack", {"PATH_SECRETS": "/mnt/SSD/docker/.secrets"}, "/mnt/SSD/docker/.secrets"),
]
fails = 0
def check(ok, msg):
    global fails
    print(("  ok   " if ok else "  FAIL ") + msg)
    if not ok: fails += 1

for name, extra, want_dir in cases:
    print("case: " + name)
    env = {"PATH_STACK": STACK, **extra}
    m = render(main, env); r = render(runner, env)
    sb = m["services"]["sandbox"]
    # The compose CLI (inside the runner) reads every file secret the sandbox service uses.
    used = sb.get("secrets", [])
    files = []
    for s in used:
        n = s if isinstance(s, str) else s["source"]
        files.append(host_source(m["secrets"][n]["file"], STACK))
    check(all(inside(f, STACK) for f in files),
          "file secrets read by the runner are inside PATH_STACK (%s)" % (files or "none used"))
    key = [v for v in sb["volumes"] if isinstance(v, dict) and v.get("target") == "/run/secrets/sandbox_api_key"]
    check(len(key) == 1, "sandbox has one bind volume for /run/secrets/sandbox_api_key")
    if key:
        k = key[0]
        check(k.get("type") == "bind" and k.get("read_only") is True, "bind, read only")
        check(k.get("bind", {}).get("create_host_path") is False, "create_host_path is false")
        check(host_source(k["source"], STACK) == want_dir + "/sandbox_api_key",
              "host source is %s/sandbox_api_key" % want_dir)
    check("sandbox_api_key" not in m.get("secrets", {}), "no top-level sandbox_api_key file secret")
    # The runner container: only the socket, PATH_STACK and the sandbox folder; nothing of PATH_SECRETS.
    rs = r["services"]["sandbox_runner"]
    vols = [v.split(":")[0] for v in rs["volumes"]]
    check(not any(".secrets" in v or v.startswith(want_dir) and not inside(v, STACK) for v in vols),
          "runner mounts no secrets path (%s)" % ", ".join(vols))
    check(not any("SECRETS" in k for k in rs.get("environment", {})), "runner environment has no PATH_SECRETS")

print("FAILS: %d" % fails)
sys.exit(1 if fails else 0)
PY

# Extra check with the real compose CLI (needs the docker client, not the daemon): render the outside case.
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  t=$(mktemp -d); trap 'rm -rf -- "$t"' EXIT
  mkdir -p "$t/stack" "$t/outside"
  cp -r "$repo/llama.cpp" "$repo/watchtower" "$repo/sandbox-runner" "$repo/.env" "$t/stack/"
  cp "$main" "$t/stack/compose.yaml"
  json=$(PATH_STACK=$t/stack PATH_MODELS=$t/stack PATH_SECRETS=$t/outside \
    docker compose --project-directory "$t/stack" -f "$t/stack/compose.yaml" --profile sandbox config --format json)
  python3 -I -c '
import sys, json
d = json.loads(sys.argv[1]); out = sys.argv[2]
sb = d["services"]["sandbox"]
k = [v for v in sb["volumes"] if v["target"] == "/run/secrets/sandbox_api_key"]
ok = (not sb.get("secrets") and "sandbox_api_key" not in d.get("secrets", {}) and len(k) == 1
      and k[0]["source"] == out + "/sandbox_api_key" and k[0]["bind"]["create_host_path"] is False)
print(("ok   " if ok else "FAIL ") + "docker compose config, PATH_SECRETS outside the stack: bind volume, no file secret")
sys.exit(0 if ok else 1)' "$json" "$t/outside"
else
  echo "SKIP: docker compose is not installed here; the rendered-config check was not run"
fi
echo "NOT TESTED: a real 'docker compose run' and the runner container (needs a docker daemon and a host)"
