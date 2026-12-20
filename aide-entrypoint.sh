#!/bin/sh
# shellcheck disable=SC2015
# AIDE entrypoint. Starts as root, prepares the mounts, pulls the staff, then runs the command as aide.
# Layout: docs/layout.md.
set -eu

AIDE_HOME=${AIDE_HOME:-/home/aide}
FLUTTER_HOME=${FLUTTER_HOME:-$AIDE_HOME/sdks/flutter}
export FLUTTER_HOME
PATH="$FLUTTER_HOME/bin:$FLUTTER_HOME/bin/cache/dart-sdk/bin:$PATH"
export PATH

log() { printf 'aide-entrypoint: %s\n' "$*" >&2; }

# Web password: from the secret file. OPENCODE_PASSWORD in the environment still wins.
PASSWORD_FILE=${PASSWORD_FILE:-/run/secrets/opencode_password}
if [ -z "${OPENCODE_PASSWORD:-}" ] && [ -r "$PASSWORD_FILE" ]; then
  OPENCODE_PASSWORD=$(cat "$PASSWORD_FILE")
fi
if [ -z "${OPENCODE_PASSWORD:-}" ]; then
  log "ERROR: no web password. Put one in the opencode_password secret file (see README)."
  exit 1
fi
export OPENCODE_PASSWORD

# Mount points that Docker created as root: give the top folders to aide.
# The staff folder is NOT in this list: root keeps it.
for d in "$AIDE_HOME" "$AIDE_HOME/.config" "$AIDE_HOME/.local" "$AIDE_HOME/.cache" \
         "$AIDE_HOME/sdks" "$AIDE_HOME/projects"; do
  [ -d "$d" ] && chown aide:users "$d" 2>/dev/null || true
done

# Docker socket (sandbox): let aide use it. The host's docker group has a gid we cannot know in
# advance, so make a group with that gid and add aide. gosu reads /etc/group, so group_add would be lost.
if [ -S /var/run/docker.sock ]; then
  sock_gid=$(stat -c %g /var/run/docker.sock)
  if [ "$sock_gid" != 0 ]; then
    getent group "$sock_gid" >/dev/null || groupadd -g "$sock_gid" dockersock || log "WARN: cannot add group $sock_gid"
    sock_group=$(getent group "$sock_gid" | cut -d: -f1)
    usermod -aG "$sock_group" aide || log "WARN: cannot add aide to group $sock_group"
  else
    log "WARN: docker socket is owned by root:root; aide cannot use it"
  fi
fi

# Writable state: decisions and handoffs. Outside Office and outside every git repo.
gosu aide mkdir -p "$AIDE_HOME/.local/state/aide" || log "WARN: cannot create .local/state/aide"

# Git identity, written to aide's ~/.gitconfig. Empty values leave it unchanged.
git_identity() {
  [ -z "${2:-}" ] && return 0
  gosu aide env HOME="$AIDE_HOME" git config --global "$1" "$2" || log "WARN: cannot set $1"
}
git_identity user.name "${GIT_USER_NAME:-}"
git_identity user.email "${GIT_USER_EMAIL:-}"
# With a key in ~/.ssh, pushes to https://github.com/ remotes go over SSH. Clones stay on https.
if [ -f "$AIDE_HOME/.ssh/id_ed25519" ]; then
  git_identity url.git@github.com:.pushInsteadOf https://github.com/
fi

# Staff (AIDE-Staff, /home/aide/staff; an old /home/aide/office mount is used if that is all there is): root owns it, mode 755, so aide reads it and cannot edit it.
# STAFF_REPO and STAFF_VERS choose the staff. A failure never stops the container:
# it starts with the existing copy.
aide-staff-update || log "WARN: could not update the staff; using the existing copy"

# OpenCode database: after the folder rename office -> staff its rows still say /home/aide/office.
# Once per start, before opencode runs: back up, verify the backup, rewrite in one transaction.
# No opencode process can hold the database yet: this script is the first process of the container
# and starts opencode last. db_open checks anyway, by looking for open files in /proc.
db_open() {
  for fd in /proc/[0-9]*/fd/*; do
    case $(readlink "$fd" 2>/dev/null) in "$1"*) return 0 ;; esac
  done
  return 1
}
db_paths() {
  db=$AIDE_HOME/.local/share/opencode/opencode.db
  old=$AIDE_HOME/office new=$AIDE_HOME/staff tool=/usr/local/bin/aide-db-paths
  [ -f "$db" ] && [ -d "$new" ] && [ -x "$tool" ] || return 0
  n=$(python3 -I "$tool" count "$db" "$old" 2>/dev/null) || return 0
  [ "${n:-0}" -gt 0 ] || return 0
  if db_open "$db"; then log "WARN: opencode.db is open; the folder paths are not rewritten"; return 0; fi
  bak=$db.bak-$(date +%Y%m%d-%H%M%S)
  ok=1
  for ext in "" -wal -shm; do
    if [ -f "$db$ext" ]; then cp -p -- "$db$ext" "$bak$ext" || ok=0; fi
  done
  if [ "$ok" = 1 ] && python3 -I "$tool" check "$bak"; then :; else
    rm -f -- "$bak" "$bak-wal" "$bak-shm"
    log "WARN: database backup failed; $old paths in the database left unchanged"; return 0
  fi
  owner=$(stat -c %u:%g "$db")
  if done_n=$(python3 -I "$tool" rewrite "$db" "$old" "$new" 2>/dev/null); then
    for ext in "" -wal -shm; do [ -e "$db$ext" ] && chown "$owner" "$db$ext"; done
    log "opencode.db: $done_n folder paths changed from $old to $new (backup: $bak)"
  else
    log "WARN: rewrite of the database paths failed; nothing changed (backup: $bak)"
  fi
}
db_paths || log "WARN: database path rewrite failed"

# Merge: add the old logins and config that this AIDE lacks (only after the user said yes to the installer's merge question).
# No opencode process runs yet. Nothing is replaced or removed; values are never logged.
if [ -d "$AIDE_HOME/.local/state/aide/merge-staging/old" ] && [ -f /usr/local/bin/aide-merge-apply ]; then
  gosu aide python3 -I /usr/local/bin/aide-merge-apply "$AIDE_HOME" 2>&1 | while IFS= read -r l; do log "merge: $l"; done || true
fi

# Flutter SDK in the sdks mount, driven by FLUTTER_VERS:
#   empty = the stable branch (flutter upgrade works); a tag such as 3.50.2 = pinned (upgrade does not).
# The version is applied at every start, not only the first install.
flutter_sync() {
  want=${FLUTTER_VERS:-}
  case $want in
    *[!A-Za-z0-9._-]*) log "WARN: bad FLUTTER_VERS: $want"; return 0 ;;
    none) log "FLUTTER_VERS is none: Flutter is not installed"; return 0 ;;
    stable|latest) want='' ;;
  esac
  if [ ! -x "$FLUTTER_HOME/bin/flutter" ]; then
    log "installing Flutter ${want:-stable} into $FLUTTER_HOME"
    gosu aide git clone --depth 1 --branch "${want:-stable}" -- \
      "${FLUTTER_REPO:-https://github.com/flutter/flutter.git}" "$FLUTTER_HOME" || return 1
    gosu aide flutter --version >/dev/null || return 1
    return 0
  fi
  branch=$(gosu aide git -C "$FLUTTER_HOME" symbolic-ref -q --short HEAD 2>/dev/null || true)
  if [ -n "$want" ]; then
    cur=$(gosu aide git -C "$FLUTTER_HOME" describe --tags --exact-match 2>/dev/null || true)
    [ "$cur" = "$want" ] && [ -z "$branch" ] && return 0
    log "pinning Flutter to $want"
    gosu aide git -C "$FLUTTER_HOME" fetch --depth 1 origin "refs/tags/$want:refs/tags/$want" || return 1
    gosu aide git -C "$FLUTTER_HOME" checkout -q "refs/tags/$want" || return 1
  elif [ -z "$branch" ]; then
    log "FLUTTER_VERS is empty: back to the stable branch"
    gosu aide git -C "$FLUTTER_HOME" fetch --depth 1 origin stable:refs/remotes/origin/stable || return 1
    gosu aide git -C "$FLUTTER_HOME" checkout -q -B stable origin/stable || return 1
    gosu aide git -C "$FLUTTER_HOME" branch -q -u origin/stable || return 1
  else
    return 0
  fi
  gosu aide flutter --version >/dev/null || return 1
}
flutter_sync || log "WARN: Flutter setup failed"

# The key of the local llama.cpp server is a file that compose.yaml mounts; agents read LLAMA_API_KEY.
if [ -f /run/secrets/llama_api_key ]; then
  LLAMA_API_KEY=$(cat /run/secrets/llama_api_key)
  export LLAMA_API_KEY
fi

# Phone pairing: "opencode pair" keeps its tokens in the background service, not in the
# server on 4096. The service listens on all container addresses so Docker can publish it;
# compose.yaml binds the host side (OPENCODE_PAIR_BIND). It always gets the web password.
# Stop first, so that the new settings take effect. A failure never stops the container.
pair_service() {
  as_aide() { gosu aide env HOME="$AIDE_HOME" "$@"; }
  as_aide opencode service stop || true
  as_aide opencode service set hostname 0.0.0.0 &&
    as_aide opencode service set port 49374 &&
    as_aide opencode service set password "$OPENCODE_PASSWORD" &&
    as_aide opencode service start
}
pair_service >/dev/null 2>&1 || log "WARN: OpenCode background service (phone pairing) not started"

exec gosu aide "$@"
