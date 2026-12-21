#!/bin/sh
# Update the staff folder (the AIDE-Staff clone) to STAFF_REPO at STAFF_VERS.
# Runs as root: at container start (from the entrypoint) and on demand:
#   docker compose exec -u root aide aide-staff-update   (aide = the compose service)
# STAFF_VERS: "latest" follows the default branch (git pull --ff-only).
# Any other value is a tag or branch and is pinned (detached checkout).
# A new STAFF_REPO, or a switch from a pin back to "latest", clones again:
# The staff folder is a managed copy. Edit the staff in projects/AIDE-Staff, not here.
# Layout: docs/layout.md.
set -eu

STAFF=${AIDE_HOME:-/home/aide}/staff
REPO=${STAFF_REPO:-https://github.com/Uuugh/AIDE-Staff}
VER=${STAFF_VERS:-latest}

log() { printf 'aide-staff-update: %s\n' "$*" >&2; }
g() { git -c safe.directory='*' -C "$STAFF" "$@"; }

case $VER in
  *[!A-Za-z0-9._/-]*|"") log "bad STAFF_VERS: $VER"; exit 1 ;;
esac

clone() {
  if [ "$VER" = latest ]; then
    git clone --depth 1 -- "$REPO" "$STAFF"
  else
    git clone --depth 1 --branch "$VER" -- "$REPO" "$STAFF"
  fi
}

wipe() {
  case $STAFF in ""|/) log "refusing to empty '$STAFF'"; exit 1 ;; esac
  find "$STAFF" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
}

mkdir -p "$STAFF"
need_clone=0
if [ ! -d "$STAFF/.git" ]; then
  need_clone=1
elif [ "$(g remote get-url origin 2>/dev/null || true)" != "$REPO" ]; then
  log "STAFF_REPO changed: cloning $REPO"
  need_clone=1
elif [ "$VER" = latest ] && ! g symbolic-ref -q HEAD >/dev/null 2>&1; then
  log "back to latest: cloning again"
  need_clone=1
fi

if [ "$need_clone" -eq 1 ]; then
  [ -d "$STAFF/.git" ] && wipe
  clone
elif [ "$VER" = latest ]; then
  g pull --ff-only
else
  g fetch --depth 1 origin "$VER"
  g checkout -q --detach FETCH_HEAD
fi

chmod -R go-w "$STAFF"
log "Staff at $(g rev-parse --short HEAD) ($REPO, $VER)"
