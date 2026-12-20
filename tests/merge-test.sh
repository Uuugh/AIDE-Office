#!/usr/bin/env bash
# Offline test of the merge: question, staging, pointer file, and scripts/merge-apply.py. Temp dir only.
# Run: bash tests/merge-test.sh   (needs python3; no docker, no sudo)
set -euo pipefail
repo=$(cd "$(dirname -- "$0")/.." && pwd)
t=$(mktemp -d); trap 'rm -rf -- "$t"' EXIT
home=$t/home; proj=$home/projects; old=$proj/old-setup; live=$home/.local/share/opencode
mkdir -p "$old/data/sub" "$old/cfg" "$old/.claude" "$old/.ssh" "$home/.config/opencode" "$live" "$t/stack"
py() { python3 -I -c "$@"; }
# old DB with 2 logins, new DB with 1 of them (same integration+label) and a working one
mk='import sqlite3,sys
c=sqlite3.connect(sys.argv[1]); c.execute("create table credential(id text primary key,integration_id text not null,label text,value text,connector_id text,method_id text,active integer not null default 1,time_created integer,time_updated integer)")
for r in sys.argv[2:]:
    i,g,l,v,act=r.split(","); c.execute("insert into credential values(?,?,?,?,?,?,?,?,?)",(i,g,l,v,"c","m",int(act),1,1))
c.commit()'
# old: google (live has active one), openai (missing), mcp_exa (missing), claude-agent twice (live has none active), github (live has only inactive)
py "$mk" "$old/data/opencode.db" a1,google,main,SECRET1,1 a2,openai,two,SECRET2,1 a3,mcp_exa,k,SECRET3,1 a4,claude-agent,x,SECRET4,1 a5,claude-agent,y,SECRET5,1 a6,mistral,z,SECRET6,0
py "$mk" "$live/opencode.db" b1,google,other-label,KEEPME,1 b2,github,old,GONE,0
echo '{"model":"x"}' > "$old/.claude/.credentials.json"
mkdir -p "$old/.ssh"
echo 'PRIVATEKEY' > "$old/.ssh/id_ed25519"
echo 'PUBLICKEY' > "$old/.ssh/id_ed25519.pub"
cat > "$old/cfg/opencode.jsonc" <<'J'
{ // old
  "model": "OLD", "agents": {"a": {}}, "experimental": {"x": true}, "provider": {"old": {}}, "compaction": {"c": 1},
  "providers": {"pnew": {"u": 1}, "pkeep": {"u": 2}}, "mcp": {"exa": {"url": "u"}, "mine": {"url": "m"}}, "plugin": ["p1"], }
J
cat > "$home/.config/opencode/opencode.jsonc" <<'J'
{ "model": "NEW", "providers": {"pkeep": {"u": 9}}, "mcp": {"exa": {"url": "keep"}}, "plugin": ["p0"] }
J
printf 'AIDE_HOME="/home/aide"\nPATH_PROJECTS="%s"\nPATH_LOCAL="%s/.local"\n' "$proj" "$home" > "$t/stack/.env"
cd "$t/stack"
export AIDE_AS_USER=0
# shellcheck source=/dev/null
source "$repo/install.sh"
SOURCE=$repo; load_parts
OWNER=$(id -un); DRY_RUN=0; STACK=$t/stack
eval "orig_$(declare -f mig_ask)"
mig_ask() { printf 'ASK: %s\n' "$1" >> "$t/asked"; orig_mig_ask "$@"; }

# 1. default NO: one question, nothing staged, nothing written
printf '\n' > "$t/in"; migrate_questions < "$t/in" >/dev/null 2>&1
[[ $MIG == no && $(grep -c '^ASK' "$t/asked") -eq 1 ]] || { echo "FAIL: no-path asked more than one question"; exit 1; }
migrate_copy "$home" >/dev/null 2>&1
[[ ! -e $home/.local/state ]] || { echo "FAIL: no-path wrote files"; exit 1; }
echo "PASS default no: one question, no staging, no pointer"

# 2. yes: asks for the folder, stages, writes the pointer
: > "$t/asked"
printf 'yes\n%s\n' "$old" > "$t/in"; migrate_questions < "$t/in" >/dev/null 2>&1
grep -q 'Folder with the old data' "$t/asked" && [[ $MIG_SRC == "$old" ]] || { echo "FAIL: folder question"; exit 1; }
migrate_copy "$home" > "$t/out" 2>&1 || { cat "$t/out"; exit 1; }
s=$home/.local/state/aide
grep -q 'aide-core-skill-migrate' "$s/aide-merge-handoff.md" || { echo "FAIL: pointer"; exit 1; }
[[ $(wc -l < "$s/aide-merge-handoff.md") -le 12 ]] || { echo "FAIL: pointer too long"; exit 1; }
grep -qx 'Start AIDE, connect one provider with /connect, then tell the assistant: run the migration.' "$t/out" || { echo "FAIL: final line"; exit 1; }
[[ -e $s/merge-staging/old/data/opencode.db && ! -e $s/merge-staging/old/data/opencode.db-wal && -e $old/data/opencode.db ]] || { echo "FAIL: staging"; exit 1; }
[[ $(stat -c %a "$s/merge-staging/old/.claude/.credentials.json") == 600 ]] || { echo "FAIL: secret mode"; exit 1; }
[[ $(stat -c %a "$s/merge-staging/old/.ssh/id_ed25519") == 600 ]] || { echo "FAIL: ssh priv key staging mode"; exit 1; }
[[ $(stat -c %a "$s/merge-staging/old/.ssh/id_ed25519.pub") == 600 ]] || { echo "FAIL: ssh pub key staging mode"; exit 1; }
echo "PASS yes: staged read-only copy, 600 on secrets, pointer, final line"

# 3. apply: logins by integration+label, claude login, config add-only
out=$(python3 -I "$repo/scripts/merge-apply.py" "$home")
echo "$out" | grep -q 'logins: added 3 (claude-agent, mcp_exa, openai)' || { echo "FAIL: logins: $out"; exit 1; }
v=$(py 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); q=lambda s: c.execute(s).fetchone()[0]
print(q("select value from credential where id=\"b1\""), q("select count(*) from credential"), q("select count(*) from credential where integration_id=\"claude-agent\""), q("select count(*) from credential where integration_id=\"google\""), q("select count(*) from credential where integration_id=\"mistral\""))' "$live/opencode.db")
# KEEPME kept; 2 live + 3 added = 5 rows; one claude-agent row only; google not doubled; inactive old row not copied
[[ $v == "KEEPME 5 1 1 0" ]] || { echo "FAIL: logins rule: $v"; exit 1; }
[[ -f $home/.claude/.credentials.json && $(stat -c %a "$home/.claude/.credentials.json") == 600 ]] || { echo "FAIL: claude login"; exit 1; }
[[ -f $home/.ssh/id_ed25519 && $(stat -c %a "$home/.ssh/id_ed25519") == 600 ]] || { echo "FAIL: ssh priv key"; exit 1; }
[[ -f $home/.ssh/id_ed25519.pub && $(stat -c %a "$home/.ssh/id_ed25519.pub") == 644 ]] || { echo "FAIL: ssh pub key"; exit 1; }
[[ $(cat "$home/.ssh/id_ed25519") == "PRIVATEKEY" ]] || { echo "FAIL: ssh priv key content"; exit 1; }
py 'import json,sys; c=json.load(open(sys.argv[1])); assert c["model"]=="NEW" and c["mcp"]["exa"]["url"]=="keep" and "mine" in c["mcp"] and c["plugin"]==["p0","p1"], c
assert c["providers"]=={"pkeep":{"u":9},"pnew":{"u":1}}, c
assert not {"agents","experimental","provider","compaction"} & set(c), c' "$home/.config/opencode/opencode.jsonc" || { echo "FAIL: config merge"; exit 1; }
ls "$home"/.config/opencode/opencode.jsonc.bak-* >/dev/null || { echo "FAIL: config backup"; exit 1; }
out2=$(python3 -I "$repo/scripts/merge-apply.py" "$home")
echo "$out2" | grep -q 'ssh key: the new home has one, kept' || { echo "FAIL: ssh key keep existing: $out2"; exit 1; }

# Test read-only ~/.ssh case
h_ro=$t/home_ro; mkdir -p "$h_ro/.local/state/aide/merge-staging/old/.ssh" "$h_ro/.ssh"
echo 'PRIVATEKEY' > "$h_ro/.local/state/aide/merge-staging/old/.ssh/id_ed25519"
echo 'PUBLICKEY' > "$h_ro/.local/state/aide/merge-staging/old/.ssh/id_ed25519.pub"
chmod 555 "$h_ro/.ssh"
out_ro=$(python3 -I "$repo/scripts/merge-apply.py" "$h_ro")
chmod 755 "$h_ro/.ssh" # allow cleanup by trap
echo "$out_ro" | grep -q 'ssh key: not restored because ~/.ssh is read-only' || { echo "FAIL: read-only check: $out_ro"; exit 1; }

echo "$out$out2" | grep -q 'SECRET\|KEEPME\|PRIVATEKEY' && { echo "FAIL: a value was printed"; exit 1; }
# 4. no live DB yet: rows wait
rm "$live/opencode.db"
python3 -I "$repo/scripts/merge-apply.py" "$home" | grep -q 'waiting' || { echo "FAIL: should wait"; exit 1; }
echo "PASS apply: missing logins added, working kept, config add-only, idempotent, waits without DB"

# 5. v2 config: mcp.servers.<name>; providers stay flat
h2=$t/home2; mkdir -p "$h2/.local/state/aide/merge-staging/old" "$h2/.config/opencode"
cat > "$h2/.local/state/aide/merge-staging/old/opencode.jsonc" <<'J'
{ "model": "OLD", "agents": {"a": {}}, "experimental": {"x": true},
  "mcp": {"servers": {"exa": {"url": "OLD-exa"}, "context7": {"url": "OLD-c7"}, "playwright": {"command": ["pw"]}, "dart": {"command": ["dart"]}}} }
J
cat > "$h2/.config/opencode/opencode.jsonc" <<'J'
{ "model": "NEW", "mcp": {"servers": {"exa": {"url": "keep-exa"}, "context7": {"url": "keep-c7"}}} }
J
python3 -I "$repo/scripts/merge-apply.py" "$h2" > "$t/o3"
grep -q 'config: added mcp/servers/playwright, mcp/servers/dart' "$t/o3" || { echo "FAIL: mcp servers not added: $(cat "$t/o3")"; exit 1; }
py 'import json,sys; c=json.load(open(sys.argv[1])); s=c["mcp"]["servers"]
assert set(s)=={"exa","context7","playwright","dart"}, s
assert s["exa"]=={"url":"keep-exa"} and s["context7"]=={"url":"keep-c7"}, s
assert set(c)=={"model","mcp"} and c["model"]=="NEW", c' "$h2/.config/opencode/opencode.jsonc" || { echo "FAIL: mcp servers content"; exit 1; }
python3 -I "$repo/scripts/merge-apply.py" "$h2" | grep -q 'config: nothing missing' || { echo "FAIL: second run added something"; exit 1; }
echo "PASS mcp.servers: playwright and dart added, exa/context7 unchanged, nothing else, idempotent"
