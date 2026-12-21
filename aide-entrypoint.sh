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

# Staff (AIDE-Staff, /home/aide/staff): root owns it, mode 755, so aide reads it and cannot edit it.
# STAFF_REPO and STAFF_VERS choose the staff. A failure never stops the container:
# it starts with the existing copy.
aide-staff-update || log "WARN: could not update the staff; using the existing copy"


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
