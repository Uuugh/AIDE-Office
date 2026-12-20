# shellcheck shell=bash
# Messages, boxes, .env and shell aliases. Sourced by install.sh.
# CHANGED is read by install.sh.
# shellcheck disable=SC2034

# center TEXT: print TEXT in the middle of the 78-wide boxes (which start one space in).
center() {
  local text=$1 pad
  pad=$(( (78 - ${#text}) / 2 ))
  (( pad >= 0 )) || pad=0
  printf '%*s%s\n' "$((pad + 1))" '' "$text"
}

say() { printf '\n== %s\n' "$*"; }

run() {
  if (( DRY_RUN )); then
    printf '[dry-run]'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}
# Say why root is needed, once, before sudo asks for the password.
# AIDE_AS_USER pretends to be another user, for tests.
SUDO_OK=0
SUDO_WHY=''
ensure_sudo() {
  if (( ${AIDE_AS_USER:-$EUID} == 0 || DRY_RUN || SUDO_OK )); then return 0; fi
  if ! sudo -n true 2>/dev/null; then
    printf '%s\n' "Root (sudo) is needed to $1." "Your sudo password is asked next." | box
  fi
  sudo -v
  SUDO_OK=1
}
as_root() {
  if (( ${AIDE_AS_USER:-$EUID} == 0 )); then run "$@"; return; fi
  ensure_sudo "${SUDO_WHY:-finish this step}"
  run sudo "$@"
}

# Instructions the user needs at this point, in a box of stars.
box() {
  local line width=74 stars
  local -a lines=()
  while IFS= read -r line; do
    lines+=("$line")
    if [[ $line != !* ]] && (( ${#line} > width )); then width=${#line}; fi
  done
  printf -v stars '%*s' "$((width + 4))" ''
  stars=${stars// /*}
  # box '' leaves out the blank line above the box.
  printf '%s %s\n' "${1-$'\n'}" "$stars"
  # A line that starts with ! is printed bare, without stars, so that it can be copied.
  # A line that starts with ^ is centered in the box.
  for line in "${lines[@]}"; do
    if [[ $line == !* ]]; then printf '%s\n' "${line#!}"
    elif [[ $line == ^* ]]; then
      line=${line#^}
      printf ' * %*s%-*s *\n' "$(( (width - ${#line}) / 2 ))" '' "$(( width - (width - ${#line}) / 2 ))" "$line"
    else printf ' * %-*s *\n' "$width" "$line"; fi
  done
  printf ' %s\n' "$stars"
}

# Value of KEY in .env, without quotes. Empty if not set.
env_get() {
  [[ -f .env ]] || return 0
  sed -n "s/^$1=//p" .env | tail -n 1 | sed 's/[[:space:]]*#.*$//; s/^"\(.*\)"$/\1/'
}

# Set KEY in .env, replacing its commented or set line.
env_set() {
  local key=$1 value=$2 tmp
  [[ -n $value ]] || return 0
  [[ $value == "$(env_get "$key")" ]] || CHANGED=1
  case $value in *[\"\$\`\\]*) die "$key must not contain \" \$ \` or \\" ;; esac
  if (( DRY_RUN )); then printf '[dry-run] set %s in .env\n' "$key"; return 0; fi
  tmp=$(mktemp ./.env.XXXXXX)
  K=$key V=$value awk '
    BEGIN { k = ENVIRON["K"]; line = k "=\"" ENVIRON["V"] "\"" }
    !done && ($0 ~ "^(# )?" k "=") { print line; done = 1; next }
    { print }
    END { if (!done) print line }' .env > "$tmp"
  cat "$tmp" > .env
  rm -f -- "$tmp"
}

add_alias() {
  local line="alias $1='$2'"
  # Already exactly right: nothing to do.
  grep -qxsF -- "$line" "$BASHRC" && return 0
  # An older, different alias (for example the old container name) is replaced.
  local stale=0
  grep -qs "^alias $1=" "$BASHRC" && stale=1
  if (( DRY_RUN )); then
    (( stale )) && printf '[dry-run] replace in %s: %s\n' "$BASHRC" "$line" \
      || printf '[dry-run] add to %s: %s\n' "$BASHRC" "$line"
    return 0
  fi
  if (( stale )); then
    if [[ -w $BASHRC ]]; then sed -i "/^alias $1=/d" "$BASHRC"
    else
      ensure_sudo "update the aide- commands in $BASHRC"
      sudo sed -i "/^alias $1=/d" "$BASHRC"
    fi
  fi
  if [[ -w $BASHRC ]]; then printf '%s\n' "$line" >> "$BASHRC"
  else
    ensure_sudo "add the aide- commands to $BASHRC"
    printf '%s\n' "$line" | sudo tee -a "$BASHRC" >/dev/null
  fi
}
