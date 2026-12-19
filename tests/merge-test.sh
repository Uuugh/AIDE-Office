#!/usr/bin/env bash
# Offline test: the merge question is asked, and a merge writes the staging folder and the handoff.
# Run: bash tests/merge-test.sh   (uses a temp dir; needs python3; no docker, no sudo)
set -euo pipefail
repo=$(cd "$(dirname -- "$0")/.." && pwd)
t=$(mktemp -d); trap 'rm -rf -- "$t"' EXIT
mkdir -p "$t/old/workspace" "$t/data/opencode/data" "$t/data/opencode/config" "$t/home" "$t/stack"
printf 'MNT_DOCKER=%s\n' "$t/data" > "$t/old/.env"
python3 -I -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute("create table t(x)"); c.commit()' "$t/data/opencode/data/opencode.db"
echo '{}' > "$t/data/opencode/config/opencode.jsonc"
cd "$t/stack"
printf 'AIDE_HOME="/home/aide"\nPATH_LOCAL="%s/home/.local"\n' "$t" > .env
mkdir -p "$t/home/.local/share/opencode"; : > "$t/home/.local/share/opencode/opencode.db"
# shellcheck source=/dev/null
export AIDE_AS_USER=0
source "$repo/install.sh"
SOURCE=$repo; load_parts
OWNER=$(id -un); DRY_RUN=0; STACK=$t/stack
# answers: merge yes, old stack, old data, every kind default (yes), no extra path
printf 'yes\n%s\n%s\n' "$t/old" "$t/data" > "$t/in"
for _ in 1 2 3 4 5 6 7 8 9 10; do echo >> "$t/in"; done
# read -p prints nothing without a terminal, so log each question
eval "orig_$(declare -f mig_ask)"
mig_ask() { printf 'ASK: %s\n' "$1" >> "$t/out"; orig_mig_ask "$@"; }
migrate_questions < "$t/in" > /dev/null 2>&1 || true
grep -q "Merge something from another setup" "$t/out" || { echo "FAIL: no merge question"; cat -v "$t/out" | head; exit 1; }
migrate_copy "$t/home" > "$t/out2" 2>&1 || { cat "$t/out2"; exit 1; }
s=$t/home/.local/state/aide
[[ -s $s/aide-merge-handoff.md ]] || { echo FAIL: no handoff; cat "$t/out2"; exit 1; }
[[ -e $s/merge-staging/old/sessions/opencode.db && -x $s/merge-staging/merge-tools/swap-db.sh ]] || { echo FAIL: staging; exit 1; }
grep -q "$t/old" "$s/aide-merge-handoff.md" && ! grep -q '@[A-Z_]*@' "$s/aide-merge-handoff.md" || { echo FAIL: placeholders; exit 1; }
[[ ! -s $t/home/.local/share/opencode/opencode.db ]] || { echo FAIL: live DB touched; exit 1; }
echo "PASS merge question, staging and handoff"

# The default answer (empty line) must ask nothing more, stage nothing, write no handoff.
rm -rf "$t/home/.local/state"; : > "$t/out"; MIG=no; MIG_ITEMS=()
printf '\n' | migrate_questions > /dev/null 2>&1
[[ $MIG == no && ${#MIG_ITEMS[@]} -eq 0 ]] || { echo FAIL: default is not no; exit 1; }
[[ $(grep -c '^ASK' "$t/out") -eq 1 ]] || { echo "FAIL: no-path asked more than one question"; exit 1; }
migrate_copy "$t/home" > /dev/null 2>&1
[[ ! -e $t/home/.local/state ]] || { echo FAIL: no-path wrote files; exit 1; }
echo "PASS default no: one question, no staging, no handoff"
