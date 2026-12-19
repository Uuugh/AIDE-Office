#!/usr/bin/env bash
# Swap the OpenCode DB for the merged copy. Run ON THE HOST.
#   bash swap-db.sh --dry-run [container]   shows what it would do, changes nothing
#   bash swap-db.sh [container]             does it
# Env: PREPARE   command run in the container that writes the merged copy (default: none, the copy exists)
#      MERGED    host path of the merged copy (default: <state folder>/merge-staging/merged.db)
#      MIN       the session count the live DB must have afterwards (default 1)
# Finds the container and the host folders itself. Keeps the old DB as opencode.db.bak-<time>.
# Any failure after the container is stopped puts the old DB back automatically.
set -euo pipefail
DRY=0; NAME=""
for a in "$@"; do case $a in --dry-run) DRY=1 ;; *) NAME=$a ;; esac; done
say() { printf '%s\n' "$*"; }
die() { say "STOP: $*"; exit 1; }
run() { if [ "$DRY" = 1 ]; then say "  would run: $*"; else "$@"; fi; }
priv() { if [ "$DRY" = 1 ]; then say "  would run: $*"; elif "$@" 2>/dev/null; then :; else sudo "$@"; fi; }

command -v docker >/dev/null || die "docker not found"
if [ -z "$NAME" ]; then
  mapfile -t C < <(docker ps --format '{{.Names}} {{.Image}}' | grep -i aide | grep -viE 'sandbox|watchtower|llama|whisper' | awk '{print $1}')
  [ "${#C[@]}" -eq 1 ] || die "found ${#C[@]} candidate containers (${C[*]:-none}). Run again with the name: bash swap-db.sh <container>"
  NAME=${C[0]}
fi
docker inspect "$NAME" >/dev/null 2>&1 || die "no container named $NAME"
mnt() { docker inspect -f "{{range .Mounts}}{{if eq .Destination \"$1\"}}{{.Source}}{{end}}{{end}}" "$NAME"; }
LOCAL=$(mnt /home/aide/.local); PROJ=$(mnt /home/aide/projects); HOMEM=$(mnt /home/aide)
: "${MIN:=1}"
[ -n "$LOCAL" ] || { [ -n "$HOMEM" ] && LOCAL=$HOMEM/.local; }
[ -n "$PROJ" ]  || { [ -n "$HOMEM" ] && PROJ=$HOMEM/projects; }
[ -n "$LOCAL" ] && [ -n "$PROJ" ] || die "could not find the host folders for /home/aide/.local and /home/aide/projects"
DB=$LOCAL/share/opencode/opencode.db; SRC=${MERGED:-$LOCAL/state/aide/merge-staging/merged.db}
say "container : $NAME"; say "live DB   : $DB"; say "new DB    : $SRC"

say "1/6 preparing the merged DB"
if [ -n "${PREPARE:-}" ]; then run docker exec -u aide "$NAME" sh -c "$PREPARE"; fi
[ "$DRY" = 1 ] || sudo test -f "$SRC" || die "$SRC not found"

TS=$(date +%Y%m%d-%H%M%S); BAK=$DB.bak-$TS; STOPPED=0
rollback() {
  say "FAILED - putting the old DB back"
  docker stop "$NAME" >/dev/null 2>&1 || true
  if [ -e "$BAK" ]; then priv rm -f "$DB" "$DB-wal" "$DB-shm"; priv mv "$BAK" "$DB"; fi
  docker start "$NAME" >/dev/null 2>&1 || true
  say "Old DB restored and container started."
}
trap '[ "$STOPPED" = 1 ] && rollback' ERR

say "2/6 stopping $NAME";  run docker stop "$NAME"; STOPPED=1
say "3/6 keeping the old DB as $BAK"; priv mv "$DB" "$BAK"; priv rm -f "$DB-wal" "$DB-shm"
say "4/6 installing the new DB"; priv cp "$SRC" "$DB"; priv chmod 600 "$DB"; priv chown --reference="$BAK" "$DB"
say "5/6 starting $NAME";  run docker start "$NAME"
say "6/6 checking"
if [ "$DRY" = 1 ]; then say "DRY RUN done. Nothing changed."; trap - ERR; exit 0; fi
n=0
for _ in $(seq 1 30); do
  n=$(docker exec "$NAME" sh -c "opencode api get '/api/session?limit=500' 2>/dev/null | python3 -c 'import sys,json; print(len(json.load(sys.stdin)[\"data\"]))'" 2>/dev/null || echo 0)
  [ "${n:-0}" -ge "$MIN" ] && break; sleep 2
done
[ "${n:-0}" -ge "$MIN" ] || false     # triggers rollback via the ERR trap
STOPPED=0; trap - ERR
say "OK: $NAME is running with $n sessions. Old DB kept at $BAK"
say "Undo any time: docker stop $NAME; rm -f $DB*; mv $BAK $DB; docker start $NAME"
