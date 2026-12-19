#!/usr/bin/env bash
# Install AIDE on a Docker host. It asks for a few values, then does the rest.
# Run it again any time to change a value: Enter keeps the current one. Data is never deleted.
set -euo pipefail

RAW=https://raw.githubusercontent.com/Uuugh/AIDE-Office/main
# Where this file is, before any cd. Empty when it is not a file (bash <(curl ...)).
SELF=$(realpath -- "${BASH_SOURCE[0]}" 2>/dev/null || true)
STACK=
BASE=
MIG=no
OLD_STACK=
OLD_DATA=
MIG_ITEMS=()
# Without a GPU, llama.cpp runs its CPU image. AIDE_GPU names another folder, for tests.
GPU=${AIDE_GPU:-/dev/dri}
TMP1=
TYPED_KEYS=()
SECRETS_BEFORE=
KEY_DIR=
SOURCE=
BASHRC=${AIDE_BASHRC:-/etc/bash.bashrc}
START=1
DRY_RUN=0
CHANGED=0
OWNER=1000:100

usage() {
  cat <<'EOF'
Usage: bash install.sh [options]

  --base DIR     the stack folder offered as PATH_STACK
  --source DIR   copy compose.yaml and .env from DIR instead of downloading
  --no-start     set up only; do not start the containers
  --dry-run      print what would be done; change nothing
  -h, --help     this text

It shows the .env settings section by section, and asks about a section only if
you want to change it. Then the web password.
Run it again any time to change one of them.
Exit: 0 ok, 1 runtime problem, 2 usage error.
EOF
}
die() { printf 'install: %s\n' "$*" >&2; exit 1; }
# The shared parts: from --source, or downloaded to a temporary folder.
load_parts() {
  local dir name
  if [[ -n $SOURCE ]]; then
    dir=$SOURCE/scripts
  else
    SCRIPTS_TMP=$(mktemp -d)
    trap 'rm -rf -- "$SCRIPTS_TMP"' EXIT
    dir=$SCRIPTS_TMP
    for name in common validate prompt; do
      curl -fsSL -o "$dir/$name.sh" "$RAW/scripts/$name.sh" || die "cannot download scripts/$name.sh"
    done
    mkdir -p "$dir/merge"
    for name in handoff.tmpl.md prepare-merge.py import-sessions.py swap-db.sh; do
      curl -fsSL -o "$dir/merge/$name" "$RAW/scripts/merge/$name" || die "cannot download scripts/merge/$name"
    done
  fi
  MERGE_DIR=$dir/merge
  # shellcheck source=scripts/common.sh
  source "$dir/common.sh"
  # shellcheck source=scripts/validate.sh
  source "$dir/validate.sh"
  # shellcheck source=scripts/prompt.sh
  source "$dir/prompt.sh"
}

usage_error() { printf 'install: %s\n' "$*" >&2; usage >&2; exit 2; }
# fetch NAME [TO]: get NAME from the repository (or --source) into TO, which is NAME by default.
fetch() {
  local to=${2:-$1}
  if [[ $to == */* ]]; then run mkdir -p -- "$(dirname -- "$to")"; fi
  if [[ -n $SOURCE ]]; then run cp -- "$SOURCE/$1" "$to"; else run curl -fsSL -o "$to" "$RAW/$1" || die "cannot download $RAW/$1"; fi
}

# The .env of this folder gets the comments of this version, and keeps every value that is set.
# The old file is kept as .env.bak when anything changed.
refresh_env() {
  [[ -f .env ]] || return 0
  if (( DRY_RUN )); then printf '[dry-run] refresh the comments of .env\n'; return 0; fi
  local keep=$CHANGED key value
  cp -- .env .env.old
  fetch .env .env.new
  mv -f -- .env.new .env
  while IFS= read -r key; do
    value=$(sed -n "s/^$key=//p" .env.old | tail -n 1 | sed 's/[[:space:]]*#.*$//; s/^"\(.*\)"$/\1/')
    case $value in *[\"\$\`\\]*) continue ;; esac
    env_set "$key" "$value"
  done < <(sed -n 's/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' .env.old | awk '!seen[$0]++')
  CHANGED=$keep
  if cmp -s .env .env.old; then rm -f -- .env.old
  else mv -f -- .env.old .env.bak; echo "Updated the comments of .env; your values are kept. The old file is .env.bak"; fi
}

# The optional containers: one compose file each, listed under include: in compose.yaml.
PARTS=(llama.cpp:LLAMA_VERS whisper:WHISPER_VERS watchtower:WATCHTOWER_VERS sandbox-runner:SANDBOX_RUNNER_VERS)

# Put a # in front of the include line of every part that is not installed, and remove it from the others.
# With no part left, include: itself is commented out, as an empty list is not valid.
set_includes() {
  local part dir key any=0
  [[ -f compose.yaml ]] || return 0
  for part in "${PARTS[@]}"; do
    dir=${part%%:*} key=${part#*:}
    if wanted "$key"; then
      any=1
      act including "$dir" "$key is on"
      run sed -i "s|^[# ]*\\(- { path: ./$dir/compose.yaml\\)|  \\1|" compose.yaml
    else
      act leaving "$dir out" "$key is none"
      run sed -i "s|^[# ]*\\(- { path: ./$dir/compose.yaml\\)|#  \\1|" compose.yaml
    fi
  done
  if (( any )); then run sed -i 's|^#*include:|include:|' compose.yaml; else run sed -i 's|^#*include:|#include:|' compose.yaml; fi
}

# Older installs wrote NAME_VERSION; the names are NAME_VERS now. Rename them in the .env of this folder.
rename_old_names() {
  [[ -f .env ]] || return 0
  if (( DRY_RUN )); then return 0; fi
  sed -i -E 's/^(# ?)?STAFF_REPO_VERS(ION)?=/\1STAFF_VERS=/; s/^(# ?)?(AIDE|FLUTTER|WATCHTOWER|LLAMA|WHISPER)_VERSION=/\1\2_VERS=/; s/^(# ?)?(AIDE|WATCHTOWER|LLAMA|WHISPER)_IMAGE=/\1\2_REPO=/' .env
}

# A part that is not installed must not keep running: remove its container if it is ours.
drop_container() {
  local name=$1 dir
  docker container inspect "$name" >/dev/null 2>&1 || return 0
  dir=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$name" 2>/dev/null || true)
  [[ $(realpath -m -- "$dir" 2>/dev/null || echo "$dir") == "$(realpath -- "$PWD")" ]] || return 0
  act removing "container $name" "not installed"
  run docker container rm -f "$name" >/dev/null
}

# Make the GitHub SSH key once, in the folder that becomes ~/.ssh inside AIDE.
github_key() {
  local dir=$1 x=as_root
  PUBKEY=
  SUDO_WHY="make the GitHub key and give it to user $OWNER"
  # User 1000 in a folder that is theirs needs no root.
  if [[ -w $dir ]] && (( $(id -u) == 1000 )); then x=run; fi
  if (( DRY_RUN )); then printf '[dry-run] make a key in %s\n' "$dir"; return 0; fi
  if ! command -v ssh-keygen >/dev/null 2>&1; then echo "ssh-keygen is missing: no GitHub key made"; return 0; fi
  if ! $x test -f "$dir/id_ed25519"; then
    $x ssh-keygen -q -t ed25519 -N '' -C aide -f "$dir/id_ed25519"
  fi
  if ! $x test -e "$dir/config"; then
    printf '%s\n' 'Host github.com' '  IdentityFile ~/.ssh/id_ed25519' '  IdentitiesOnly yes' \
      '  StrictHostKeyChecking yes' | $x tee "$dir/config" >/dev/null
  fi
  # ssh refuses a config that the group can write to, so a run also repairs an older file.
  $x chmod 600 "$dir/config"
  PUBKEY=$($x cat "$dir/id_ed25519.pub")
  local file
  if [[ $x == as_root ]]; then
    for file in "$dir/id_ed25519" "$dir/id_ed25519.pub" "$dir/config"; do as_root chown "$OWNER" "$file"; done
  fi
  SUDO_WHY=''

}

github_help() {
  [[ -n ${PUBKEY:-} ]] || return 0
  box <<EOF
To permit AIDE to upload code to your GitHub, add its key there (one time)
   github.com -> profile icon (upper rt) -> Settings -> SSH and GPG keys
   -> New SSH key
      Title        AIDE
      Key type     Authentication Key
      Key          copy & paste the following line
!$PUBKEY
      -> Add SSH key

This key reaches all your repos. For one repo only, use instead:
   the repo -> Settings -> Deploy keys -> Add deploy key
   -> "Allow write access"
EOF
}

# The steps of an install: the .env sections, then the last step.
steps() {
  variables | sed -n 's/^#//p'
  printf '%s\n' "Set up and start"
}

# What a step is about, in plain words.
about() {
  case $1 in
    Folders*) echo "stack folder, bind mounts and paths inside AIDE" ;;
    Credentials) echo "web login, git name and email, GitHub key" ;;
    Server) echo "time zone, restarts, sandbox, updates" ;;
    Containers) echo "select containers, repos, versions & ports" ;;
    Migrate*) echo "copy sessions and files from an old setup" ;;
    Set*) echo "creates the folders and commands, starts AIDE" ;;
  esac
}

overview() {
  local n=0 title
  cat <<'EOF'
This script installs AIDE, an OpenCode CLI and web page with:
  - Claude Code
  - Flutter and Dart
  - Playwright with Chromium (browser testing)
  - git, pandoc, ripgrep, ShellCheck, Node, Python
  - AIDE-Staff agents and skills
Overview of Steps:
EOF
  local width=0 shown
  while IFS= read -r title; do
    shown=$title; [[ $title == Migrate ]] && shown='Migrate (optional)'
    if (( ${#shown} > width )); then width=${#shown}; fi
  done < <(steps)
  while IFS= read -r title; do
    n=$((n + 1))
    shown=$title; [[ $title == Migrate ]] && shown='Migrate (optional)'
    printf '  %2d. %-*s   %s\n' "$n" "$width" "$shown" "$(about "$title")"
  done < <(steps)
}

# Header of a step: its number, its name and what it is about.
step() {
  local title=$1 n=0 total=0 found=0 line
  while IFS= read -r line; do
    total=$((total + 1))
    if [[ $line == "$title" ]]; then found=1; n=$total; fi
  done < <(steps)
  (( found )) || die "unknown step: $title"
  local hint=' (Enter accepts the [default])'
  if [[ $title == Containers ]]; then hint=' (Enter accepts the [default])'; fi
  # The last step asks nothing.
  if (( n == total )); then hint=''; fi
  # The overview uses the short title; the header says what the step does.
  [[ $title == Migrate ]] && title="Migrate from an old OpenCode or AIDE setup"
  printf '\n[%s/%s] %s%s\n' "$n" "$total" "$title" "$hint"
}

# NAME|default shown|what it is. The order is the order of the questions.
# A variable that is not set in .env gets the default that compose.yaml holds.
variables() {
  cat <<'EOF'
#Containers
AIDE_REPO|ghcr.io/uuugh/aide-office|AIDE-Office repo
AIDE_VERS|latest|AIDE-Office version
OPENCODE_PORT|4096|OpenCode port
STAFF_REPO|https://github.com/Uuugh/AIDE-Staff|agents/skills repo
STAFF_VERS|latest|agents/skills version
?FLUTTER_VERS|Flutter
FLUTTER_REPO|https://github.com/flutter/flutter.git|Flutter repo
FLUTTER_VERS|stable|Flutter version
?SANDBOX_RUNNER_VERS|Sandbox runner
?WATCHTOWER_VERS|Watchtower
WATCHTOWER_REPO|ghcr.io/nicholas-fedor/watchtower|Watchtower repo
WATCHTOWER_VERS|latest|Watchtower version
?WHISPER_VERS|Whisper
WHISPER_REPO|ghcr.io/ggml-org/whisper.cpp|Whisper repo
WHISPER_VERS|latest|Whisper version
WHISPER_PORT|8081|Whisper port
?LLAMA_VERS|Llama.cpp
LLAMA_REPO|ghcr.io/ggml-org/llama.cpp|Llama.cpp repo
LLAMA_VERS|server-vulkan|Llama.cpp version
LLAMA_PORT|9931|Llama.cpp port
#Folders & docker files
#Credentials
GIT_USER_NAME|none|git name (git config)
GIT_USER_EMAIL|none|git email
#Server
=AIDE
TZ|UTC|time zone
OPENCODE_PAIR_PORT|49374|phone pairing port
OPENCODE_PAIR_BIND|0.0.0.0|pairing address
RESTART|unless-stopped|restart policy
=Sandbox
SANDBOX_MODEL|OpenCode default|sandbox model
SANDBOX_TIMEOUT|900|sandbox seconds
SANDBOX_MEMORY|4g|sandbox memory
SANDBOX_CPUS|2|sandbox CPUs
=Watchtower
WATCHTOWER_SCHEDULE|0 0 4 * * *|Watchtower schedule
#Migrate
EOF
}

# The llama.cpp image for this computer.
llama_default() { if [[ -e $GPU ]]; then echo server-vulkan; else echo server; fi; }

# The default of an optional part; "none" means it is not installed.
wanted() {
  local value default=none
  case $1 in
    FLUTTER_VERS) default=stable ;;
    WATCHTOWER_VERS) default=latest ;;
    LLAMA_VERS) default=$(llama_default) ;;
  esac
  value=$(env_get "$1")
  [[ ${value:-$default} != none ]]
}

# Sets current and shown for one variable. data is the AIDE home folder.
lookup() {
  local key=$1 def=$2
  current=$(env_get "$key")
  shown=${current:-$def}
  case $key in
    LLAMA_VERS) # Without a GPU the CPU image is saved, since compose.yaml defaults to Vulkan.
      if [[ ! -e $GPU ]]; then current=${current:-server}; shown=$current; fi ;;
    GIT_USER_NAME) current=${current:-$(git config --global user.name 2>/dev/null || true)}; shown=${current:-none} ;;
    GIT_USER_EMAIL) # A personal address from this computer is never offered: it would be in every commit.
      if [[ -z $current ]]; then
        current=$(git config --global user.email 2>/dev/null || true)
        [[ $current == *@users.noreply.github.com ]] || current=''
      fi
      shown=${current:-none} ;;
    TZ) current=${current:-$(cat /etc/timezone 2>/dev/null || true)}; shown=${current:-$def} ;;
    PATH_SECRETS) ;;
    PATH_*) if [[ -z $current ]]; then shown=$data${def#\$PATH_HOME}; fi ;;
  esac
}

# A question that is left out: the part it belongs to is not installed.
row_skipped() {
  case $1 in
    FLUTTER_REPO|FLUTTER_VERS) ! wanted FLUTTER_VERS ;;
    WATCHTOWER_REPO|WATCHTOWER_VERS|WATCHTOWER_SCHEDULE) ! wanted WATCHTOWER_VERS ;;
    LLAMA_REPO|LLAMA_VERS|LLAMA_PORT) ! wanted LLAMA_VERS ;;
    WHISPER_REPO|WHISPER_VERS|WHISPER_PORT) ! wanted WHISPER_VERS ;;
    *) return 1 ;;
  esac
}

# key_note KEY: the box of help shown above the question for KEY, if it has one.
key_note() {
  case $1 in
    OPENCODE_PAIR_BIND) box '' <<'EOF'
Host address that the phone pairing port listens on:
    127.0.0.1       this computer only (use with a reverse proxy)
    192.168.0.109   one address of this computer, such as its LAN address
    0.0.0.0         every address (the password is still required)
The pairing service always requires your web password.
EOF
      ;;
    LLAMA_VERS) box '' <<'EOF'
llama.cpp version. Type one, or none to skip it:
    server-vulkan         GPU through Vulkan (AMD, Intel or NVIDIA)
    server                no GPU, runs on the CPU
    server-vulkan-b13409  the same, pinned to one build
    Other builds need extra compose settings. All of them:
    https://github.com/ggml-org/llama.cpp/pkgs/container/llama.cpp
EOF
      ;;
    GIT_USER_EMAIL) box '' <<'EOF'
git email "none" is on purpose. A personal address found on this computer
is never offered, because it would show in every commit.
Every commit shows your email, also in public repos. Use your private one:
    github.com -> Settings -> Emails -> "Keep my email addresses private"
    The result looks like  ID+USERNAME@users.noreply.github.com
EOF
      ;;
    WATCHTOWER_SCHEDULE) box '' <<'EOF'
The scheduler crontab has six fields, in this order (* means every one):
    second  minute  hour  day-of-month  month  day-of-week (0 = Sunday)
    0 0 4 * * *     every day at 04:00
    0 30 3 * * 0    every Sunday at 03:30
    0 0 */6 * * *   every 6 hours
EOF
      ;;
  esac
}

# ask_install ?KEY|Name: ask whether an optional container is installed. No saves "none" as its version.
ask_install() {
  local key name
  IFS='|' read -r key name <<<"${1#\?}"
  local now=no text right prompt
  if wanted "$key"; then now=yes; fi
  case $key in
    SANDBOX_RUNNER_VERS) printf '%s%s\n' "$indent" "Starts the sandbox for the staff. It holds the docker socket (host access)." ;;
  esac
  # The ":" ends in the same column as the other questions of this group.
  text="Would you like $name installed?" right="[$now]:"
  printf -v prompt '%s%s%*s%s ' "$indent" "$text" "$(( width + 1 + ${col:-0} - ${#text} - ${#right} ))" '' "$right"
  ask_valid "$prompt" "$now" valid_yesno
  if [[ $ANSWER == yes ]]; then
    wanted "$key" || env_set "$key" latest
  else
    env_set "$key" none
  fi
}

# Ask for one variable and save it. Enter keeps the value in [ ].
# col is set by ask_group: the width of "(NAME) [default]:", so that every ":" lines up.
ask_one() {
  local key def help value='' current shown prompt left right
  IFS='|' read -r key def help <<<"$1"
  if row_skipped "$key"; then return 0; fi
  lookup "$key" "$def"
  if (( ${col:-0} )); then
    left="($key)" right="[$shown]:"
    printf -v prompt '%s%-*s %s%*s%s ' "$indent" "$width" "$help" "$left" "$((col - ${#left} - ${#right}))" '' "$right"
  else
    printf -v prompt '%s%-*s (%s) [%s]: ' "$indent" "$width" "$help" "$key" "$shown"
  fi
  key_note "$key"
  ask_valid "$prompt" "$current" valid_answer "$key"
  value=$ANSWER
  if [[ -n $REPLIED ]]; then TYPED_KEYS+=("$key"); fi
  if [[ $key == LLAMA_VERS && $value == latest ]]; then value=$(llama_default); fi
  if [[ $key == *_VERS && -n $value ]]; then value=$(version_tag "$key" "$value"); fi
  env_set "$key" "$value"
}

# One layout for every step: labels are LABEL_W wide, and the ":" ends in column COL_W after them.
LABEL_W=21
COL_W=43
MINCOL=$COL_W

# group_col ROW...: the column where the ":" of this group ends, counted from "(NAME)".
group_col() {
  local row key def help current shown need col=${MINCOL:-0}
  for row in "$@"; do
    IFS='|' read -r key def help <<<"$row"
    [[ $key == =* || $key == \?* ]] && continue
    lookup "$key" "$def"
    need=$(( ${#key} + 2 + 1 + ${#shown} + 3 ))
    (( need > col )) && col=$need
  done
  printf '%s' "$col"
}

# ask_group INDENT WIDTH ROW...
# The ":" of every question in the group ends in one column.
ask_group() {
  local indent=$1 width=$2 row col
  shift 2
  col=$(group_col "$@")
  local -a rows=("$@")
  local i j k
  for i in "${!rows[@]}"; do
    row=${rows[i]}
    if [[ $row == \?* ]]; then
      ask_install "$row"
    elif [[ $row == =* ]]; then
      # A heading is shown only when at least one question under it is asked.
      for (( j = i + 1; j < ${#rows[@]}; j++ )); do
        [[ ${rows[j]} == =* ]] && break
        k=${rows[j]%%|*}
        if ! row_skipped "$k"; then center "*** ${row#=} ***"; break; fi
      done
    else
      ask_one "$row"
    fi
  done
}

# Use this stack folder: its .env and compose.yaml. Answers typed so far go with it.
use_stack() {
  local dir=$1 key value
  local -a keys=() values=()
  for key in "${TYPED_KEYS[@]}"; do keys+=("$key"); values+=("$(env_get "$key")"); done
  run mkdir -p -- "$dir"
  if (( DRY_RUN )) && [[ ! -d $dir ]]; then
    printf '[dry-run] the rest needs that folder; stopping here\n'; exit 0
  fi
  if [[ ! -f $dir/.env && -f .env ]]; then run cp -- .env "$dir/.env"; fi
  cd -- "$dir"
  STACK=$PWD
  rename_old_names
  if [[ -f .env ]]; then refresh_env; else fetch .env; fi
  refresh_compose
  local i
  for i in "${!keys[@]}"; do env_set "${keys[i]}" "${values[i]}"; done
  env_set PATH_STACK "$STACK"
}

# The settings only work with the matching compose.yaml. A changed one is kept as .bak.
refresh_compose() {
  local part
  # The included files belong to the same version of the repository.
  for part in "${PARTS[@]}"; do fetch "${part%%:*}/compose.yaml"; done
  if [[ ! -f compose.yaml ]]; then fetch compose.yaml; return 0; fi
  if (( DRY_RUN )); then printf '[dry-run] update compose.yaml\n'; return 0; fi
  cp -- compose.yaml compose.yaml.bak
  fetch compose.yaml
  if cmp -s compose.yaml compose.yaml.bak; then rm -f -- compose.yaml.bak
  else echo "Updated compose.yaml; the old one is compose.yaml.bak"; CHANGED=1; fi
}

# Step 2: where the stack is, then the folders.
# The $PATH_HOME and $AIDE_HOME in the rows are shown as text.
# shellcheck disable=SC2016
# The bind mount questions. all=1 also lists the models folder, whatever is installed.
BIND_ROWS=()
# The $PATH_HOME in the rows is shown as text.
# shellcheck disable=SC2016
make_bind_rows() {
  BIND_ROWS=('PATH_CONFIG|$PATH_HOME/.config|settings' 'PATH_LOCAL|$PATH_HOME/.local|sessions and logs'
    'PATH_CACHE|$PATH_HOME/.cache|cache' 'PATH_SECRETS|./.secrets|password files' 'PATH_SSH|$PATH_HOME/.ssh|SSH key'
    'PATH_STAFF|$PATH_HOME/staff|agents and skills' 'PATH_PROJECTS|$PATH_HOME/projects|your code'
    'PATH_SANDBOX|$PATH_HOME/sandbox|sandbox jobs' 'PATH_SDKS|$PATH_HOME/sdks|SDKs')
  if [[ ${1:-} == all ]] || wanted LLAMA_VERS || wanted WHISPER_VERS; then BIND_ROWS+=('PATH_MODELS|$PATH_HOME/models|local models'); fi
}

# Steps 1 and 2 share one colon column: the one of the longest question in either.
BIGCOL=0
big_column() {
  local data=$STACK/aide-office
  make_bind_rows all
  BIGCOL=$(group_col "${BIND_ROWS[@]}")
}

# The $AIDE_HOME in the rows is shown as text.
# shellcheck disable=SC2016
folders_step() {
  local dir col data=$STACK/aide-office
  make_bind_rows
  # The PATH_STACK line uses the colon column of the bind mounts below it.
  col=$(MINCOL=$BIGCOL group_col "${BIND_ROWS[@]}")
  printf '  What would you like as the full path to your AIDE docker stack?\n'
  ask_valid "$(printf '  %-*s (PATH_STACK)%*s[%s]: ' "$LABEL_W" '' "$((col - 12 - ${#STACK} - 3))" '' "$STACK")" "$STACK" valid_answer PATH_STACK
  dir=${ANSWER%/}
  use_stack "$dir"
  data=$(home_folder)
  # An older install keeps its folder: write it down, so compose.yaml uses it too.
  if [[ -z $(env_get PATH_HOME) && $data == "$STACK/aide" ]]; then
    printf '  Using your existing AIDE folder %s (PATH_HOME).\n' "$data"
    env_set PATH_HOME "$data"
  fi
  # An older install has an office folder (or PATH_OFFICE) and no staff folder: it stays in use.
  if [[ -z $(env_get PATH_STAFF) ]]; then
    local old
    old=$(env_get PATH_OFFICE)
    [[ -n $old || ( -d $data/office && ! -e $data/staff ) ]] && {
      old=${old:-$data/office}
      printf '  Using your existing staff folder %s (PATH_STAFF). Nothing is moved.\n' "$old"
      env_set PATH_STAFF "$old"
    }
  fi
  SECRETS_BEFORE=${SECRETS_BEFORE:-$(env_get PATH_SECRETS)}
  SECRETS_BEFORE=${SECRETS_BEFORE:-./.secrets}
  KEY_DIR=${KEY_DIR:-$(ssh_folder)}

  printf '  Bind mounts \n'
  ask_group '    ' $((LABEL_W - 2)) "${BIND_ROWS[@]}"

  printf '  OpenCode paths inside AIDE (Enter accepts the [default])\n'
  box '' <<'EOF'
^These paths are inside the AIDE container, not on your computer.
! !!!     Keep the defaults unless you know why you need to change them.     !!!
EOF
  ask_group '    ' $((LABEL_W - 2)) 'AIDE_HOME|/home/aide|home' \
    'XDG_CONFIG_HOME|$AIDE_HOME/.config|settings' \
    'XDG_DATA_HOME|$AIDE_HOME/.local/share|data' \
    'XDG_STATE_HOME|$AIDE_HOME/.local/state|state' \
    'XDG_CACHE_HOME|$AIDE_HOME/.cache|cache'
}

# A later run may choose another password folder: the files go with it.
move_secrets() {
  local before=$SECRETS_BEFORE after file
  after=$(env_get PATH_SECRETS); after=${after:-./.secrets}
  [[ $before != "$after" ]] || return 0
  run mkdir -p -- "$after"
  run chmod 700 "$after"
  for file in opencode_password sandbox_api_key llama_api_key; do
    if [[ -e $before/$file ]]; then run mv -- "$before/$file" "$after/$file"; fi
  done
  if [[ -d $before/sandbox_auth && ! -e $after/sandbox_auth ]]; then
    as_root mv -- "$before/sandbox_auth" "$after/sandbox_auth"
  fi
}

# One step: ask each of its values.
section() {
  local title=$1
  shift
  step "$title"
  MINCOL=$COL_W
  case $title in Containers|Folders*) (( BIGCOL )) || big_column; MINCOL=$BIGCOL ;; esac
  case $title in
    Folders*) folders_step; move_secrets ;;
    Migrate*) migrate_questions ;;
    Credentials) passwords; ask_group '  ' "$LABEL_W" "$@"; github_step ;;
    # every "(" sits in one column: LABEL_W is the longest label
    *) ask_group '  ' "$LABEL_W" "$@" ;;
  esac
}

# confirm TEXT: ask a yes question; yes unless the answer starts with n.
confirm() {
  local answer=''
  read -r -p "    $1 [yes]: " answer || true
  [[ $answer != [nN]* ]]
}

# act VERB WHAT [NOTE]: show one thing the script does.
act() { printf '  %-9s %s%s\n' "$1" "$2" "${3:+   ($3)}"; }

# Docker works, and no other stack already uses a container name that this one needs.
check_system() {
  local name state dir
  local -a names=(aide aide_sandbox)
  act ok "docker and docker compose found"
  if wanted LLAMA_VERS; then names+=(llama_cpp); fi
  if wanted WHISPER_VERS; then names+=(whisper); fi
  if wanted WATCHTOWER_VERS; then names+=(watchtower); fi
  if wanted SANDBOX_RUNNER_VERS; then names+=(aide_sandbox_runner); fi
  for name in "${names[@]}"; do
    state=$(docker ps -a --filter "name=^${name}\$" --format '{{.Status}}' 2>/dev/null | head -n 1 || true)
    [[ -n $state ]] || continue
    dir=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$name" 2>/dev/null || true)
    [[ $(realpath -m -- "$dir" 2>/dev/null || echo "$dir") == "$(realpath -- "$PWD")" ]] && continue
    printf '  There is already a "%s" (%s), from another stack.\n' "$name" "$state"
    printf '  Would you like this new container to replace it?\n'
    if confirm "docker container stop $name"; then run docker container stop "$name"; fi
    if confirm "docker container rm $name"; then
      run docker container rm "$name" || printf '  Could not remove %s: stop it first.\n' "$name"
    fi
  done
  old_containers_check
}

# The address of this server, for the last lines.
web_line() {
  local host ip
  host=$(hostname 2>/dev/null || true)
  ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
  printf 'Web page: http://%s:%s' "${host:-localhost}" "$1"
  if [[ -n $ip ]]; then printf '  or  http://%s:%s' "$ip" "$1"; fi
  printf '  (user name: opencode)\n'
}

# Phone pairing help, printed after the web line (8 lines).
pair_lines() {
  local port bind
  port=$(env_get OPENCODE_PAIR_PORT | grep . || echo 49374)
  bind=$(env_get OPENCODE_PAIR_BIND | grep . || echo 0.0.0.0)
  [[ -n $port ]] || return 0
  printf 'Phone pairing listens on %s:%s (OPENCODE_PAIR_BIND, OPENCODE_PAIR_PORT).\n' "$bind" "$port"
  printf '  Behind a reverse proxy (NPM): add a custom location /pair to HOST:%s with\n' "$port"
  printf '  websockets on, and in its advanced box this line:\n'
  # shellcheck disable=SC2016
  printf '    rewrite ^/pair/?(.*)$ /$1 break;\n'
  printf '  Make the QR code (run on this server):\n'
  printf '    docker exec -it -u aide aide-office opencode pair --url https://YOUR-HOST/pair\n'
  printf '  A pairing link works once and expires in 5 minutes.\n'
}

# A migration question: its ":" sits in the column of the other steps (2 + LABEL_W + 1 + COL_W).
# A longer line just gets one space.
mig_ask() {
  local label=$1 default=$2 check=$3 end pad
  end="[${default:-none found}]:"
  pad=$((2 + LABEL_W + 1 + COL_W - 2 - ${#label} - ${#end}))
  (( pad >= 1 )) || pad=1
  local prompt
  printf -v prompt '  %s%*s%s ' "$label" "$pad" '' "$end"
  ask_valid "$prompt" "$default" "$check"
}

old_env() { sed -n "s/^$1=//p" "$OLD_STACK/.env" 2>/dev/null | tail -n 1 | sed 's/^"\(.*\)"$/\1/'; }
dusize() { local n; n=$(du -sh -- "$1" 2>/dev/null | cut -f1 || true); printf '%s' "${n:-size unknown}"; }

# An old setup's folder: from its containers, else a compose.yaml under home that uses OpenCode.
find_old_stack() {
  local n wd f
  for n in opencode aide; do
    wd=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$n" 2>/dev/null || true)
    if [[ -n $wd && -d $wd && $(realpath -- "$wd") != "$(realpath -- "$STACK")" ]]; then printf '%s' "$wd"; return 0; fi
  done
  while IFS= read -r f; do
    if grep -q '/.local/share/opencode' "$f" 2>/dev/null; then dirname -- "$f"; return 0; fi
  done < <(find "$HOME" -maxdepth 3 -name compose.yaml -not -path "$STACK/*" 2>/dev/null)
}

# The kinds of material a merge can bring. KEY|label|source (the sources are in the old folders).
merge_kinds() {
  printf '%s\n' \
    "sessions|Sessions and history (OpenCode DB, exports, Claude transcripts)|$OLD_DATA/opencode/data" \
    "logins|Logins and credentials (OpenCode, Claude, GitHub)|$OLD_DATA/opencode/config/claude_auth" \
    "config|Config (opencode.jsonc, MCPs, plugins, providers)|$OLD_DATA/opencode/config" \
    "agents|Agents, skills and rules|$OLD_STACK/workspace/.agents" \
    "projects|Projects and code repos|$OLD_STACK/workspace/repo" \
    "documents|Documents, artifacts and deliverables|$OLD_STACK/workspace/deliverables" \
    "stack|Compose, .env and stack files|$OLD_STACK/compose.yaml" \
    "secrets|SSH keys and other secrets|$OLD_STACK/secrets"
}

# Step 5: only questions. Nothing is copied until the last step.
# One question decides everything: on "no" (the default) nothing else is asked, staged or written.
migrate_questions() {
  local key label src line
  MIG_ITEMS=()
  MIG_OTHER=()
  mig_ask "Merge something from another setup into this one? (copy only)" no valid_yesno
  MIG=$ANSWER
  [[ $MIG == yes ]] || return 0
  mig_ask "Old stack folder" "$(find_old_stack || true)" valid_folder
  OLD_STACK=${ANSWER%/}
  mig_ask "Old data folder (MNT_DOCKER in its .env)" "$(old_env MNT_DOCKER)" valid_folder
  OLD_DATA=${ANSWER%/}
  while IFS='|' read -r key label src; do
    [[ -e $src ]] || continue
    mig_ask "$label ($(dusize "$src"))" yes valid_yesno
    if [[ $ANSWER == yes ]]; then MIG_ITEMS+=("$key"); fi
  done < <(merge_kinds)
  mig_ask "Other, not listed: a folder or file to stage (empty = none)" "" valid_optional_path
  line=${ANSWER%/}
  while [[ -n $line ]]; do
    if [[ -e $line ]]; then MIG_OTHER+=("$line"); MIG_ITEMS+=(other); else printf '  not found: %s\n' "$line"; fi
    mig_ask "Another one (empty = done)" "" valid_optional_path
    line=${ANSWER%/}
  done
}

# Folders that sudo created on the way to $1 (below the AIDE home folder) belong to the user, not root.
own_parents() {
  local d
  d=$(dirname -- "$1")
  while [[ -n ${data:-} && $d == "$data"/* ]]; do
    as_root chown "$OWNER" "$d"
    d=$(dirname -- "$d")
  done
}

# mig_copy SRC DST [NAME...]: copy what is inside SRC into DST, leave out NAME, never overwrite.
# Old containers wrote as root, so this may need sudo.
mig_copy() {
  local src=$1 dst=$2 n
  local -a skip=()
  shift 2
  for n in "$@"; do skip+=(! -name "$n"); done
  mig_cp "$src" "$dst" "${skip[@]}"
}

# mig_cp SRC DST FIND-TEST...: copy what find selects inside SRC into DST, never overwrite.
mig_cp() {
  local src=$1 dst=$2
  shift 2
  act copying "$src -> $dst" "$(dusize "$src")"
  as_root mkdir -p -- "$dst"
  as_root find "$src" -mindepth 1 -maxdepth 1 "$@" -exec cp -an -- {} "$dst/" ';'
  as_root chown -R "$OWNER" "$dst"
  own_parents "$dst"
}

# Names of running containers that have the folder $1 mounted.
containers_using() {
  local id
  while IFS= read -r id; do
    docker inspect -f '{{.Name}}|{{range .Mounts}}{{.Source}}|{{end}}' "$id" 2>/dev/null
  done < <(docker ps -q 2>/dev/null) | awk -F'|' -v p="$1" '{ for (i = 2; i <= NF; i++) if ($i == p) { sub(/^\//, "", $1); print $1; break } }'
}

# The three files of the OpenCode database; they always go together.
DB_FILES=(opencode.db opencode.db-wal opencode.db-shm)

# The destination folder of a PATH_ setting, or its default inside the AIDE home folder.
dest() { local d; d=$(env_get "PATH_$1"); printf '%s' "${d:-$2/$3}"; }

# Last step: stage what was picked in step 5 and write the handoff. Only after a "yes".
migrate_copy() {
  local data=$1 local_dir
  [[ $MIG == yes && ${#MIG_ITEMS[@]} -gt 0 ]] || return 0
  local_dir=$(dest LOCAL "$data" .local)
  echo "Staging the old setup for the merge"
  SUDO_WHY="copy files that the old containers wrote as root"
  merge_stage "$local_dir"
  mig_handoff "$data" "$local_dir"
  SUDO_WHY=''
}

# The picked kinds are only COPIED (never overwritten) into a staging folder inside the home.
# The source is read, never changed. The old database goes as a consistent snapshot.
# Layout: merge-staging/old/<kind>/...  The agent merges later.
merge_stage() {
  local stage=$1/state/aide/merge-staging key r n=0 d
  as_root mkdir -p -- "$stage/old"
  for key in "${MIG_ITEMS[@]}"; do
    case $key in
      sessions)
        stage_db "$OLD_DATA/opencode/data" "$stage/old/sessions"
        for d in "$OLD_DATA/claude" "$OLD_DATA/opencode/.claude" "$OLD_STACK/.claude"; do
          if [[ -d $d ]]; then mig_copy "$d" "$stage/old/transcripts/${d##*/}"; fi
        done ;;
      logins)
        mig_copy "$OLD_DATA/opencode/config/claude_auth" "$stage/old/logins/claude_auth"
        if [[ -d $OLD_DATA/opencode/config/github_ssh ]]; then mig_copy "$OLD_DATA/opencode/config/github_ssh" "$stage/old/logins/github_ssh"; fi
        stage_db "$OLD_DATA/opencode/data" "$stage/old/sessions" ;;
      config) mig_copy "$OLD_DATA/opencode/config" "$stage/old/config" claude_auth github_ssh ;;
      agents) mig_copy "$OLD_STACK/workspace/.agents" "$stage/old/agents" ;;
      projects)
        for r in "$OLD_STACK"/workspace/repo/*/; do
          if [[ -d $r ]]; then mig_copy "${r%/}" "$stage/old/projects/$(basename -- "$r")"; fi
        done ;;
      documents) mig_copy "$OLD_STACK/workspace/deliverables" "$stage/old/documents" ;;
      stack)
        as_root mkdir -p -- "$stage/old/stack"
        for r in compose.yaml .env; do
          if [[ -e $OLD_STACK/$r ]]; then as_root cp -an -- "$OLD_STACK/$r" "$stage/old/stack/$r"; fi
        done ;;
      secrets) mig_copy "$OLD_STACK/secrets" "$stage/old/secrets" ;;
      other)
        for r in "${MIG_OTHER[@]}"; do n=$((n + 1)); mig_copy_any "$r" "$stage/old/other/$n-$(basename -- "$r")"; done ;;
    esac
  done
  # Secrets keep their content exactly; only the permissions are tightened.
  for d in logins secrets stack sessions; do
    if as_root test -d "$stage/old/$d"; then as_root chmod -R go-rwx "$stage/old/$d"; fi
  done
  as_root chown -R "$OWNER" "$stage"
  CHANGED=1
}

# One file or one folder to dst (never overwrites).
mig_copy_any() {
  if [[ -d $1 ]]; then mig_copy "$1" "$2"; else as_root mkdir -p -- "$2"; as_root cp -an -- "$1" "$2/"; fi
}

# The old OpenCode data folder: a snapshot of the database (safe while it runs), the rest copied.
stage_db() {
  local src=$1 dst=$2
  [[ -d $src ]] || return 0
  as_root mkdir -p -- "$dst"
  if [[ -e $src/opencode.db && ! -e $dst/opencode.db ]] && command -v python3 >/dev/null 2>&1; then
    act snapshot "$src/opencode.db" "a consistent copy while it runs"
    as_root python3 -I -c 'import sqlite3, sys
s = sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True)
d = sqlite3.connect(sys.argv[2])
s.backup(d)
d.close()' "$src/opencode.db" "$dst/opencode.db" || act failed "the snapshot; the agent will have to copy it"
    mig_copy "$src" "$dst" "${DB_FILES[@]}"
  else
    mig_copy "$src" "$dst"
  fi
}

# Write the merge handoff for the first agent, and the tools it uses, into the AIDE state folder.
mig_handoff() {
  local data=$1 local_dir=$2 stage=$2/state/aide/merge-staging out container home
  out=$local_dir/state/aide/aide-merge-handoff.md
  home=$(env_get AIDE_HOME); home=${home:-/home/aide}
  container=aide-office
  as_root mkdir -p -- "$stage/merge-tools"
  as_root cp -f -- "$MERGE_DIR/prepare-merge.py" "$MERGE_DIR/import-sessions.py" "$MERGE_DIR/swap-db.sh" "$stage/merge-tools/"
  as_root chmod 755 "$stage"/merge-tools/*
  if as_root test -e "$out"; then act skipped "the merge handoff exists: $out"; return 0; fi
  act writing "$out" "the first agent reads it and merges"
  sed -e "s|@DATE@|$(date +%F)|g" -e "s|@CONTAINER@|$container|g" \
      -e "s|@OLD_STACK@|${OLD_STACK//|/\\|}|g" -e "s|@OLD_DATA@|${OLD_DATA//|/\\|}|g" \
      -e "s|@KINDS@|${MIG_ITEMS[*]}|g" -e "s|@OTHER@|${MIG_OTHER[*]:-none}|g" \
      -e "s|@NEW_HOME@|$data|g" -e "s|@STAGING_HOST@|$stage|g" \
      -e "s|@STAGING@|$home/.local/state/aide/merge-staging|g" -e "s|@NEW_STAFF@|$home/staff|g" \
      "$MERGE_DIR/handoff.tmpl.md" | as_root tee "$out" >/dev/null
  as_root chown "$OWNER" "$out"
  own_parents "$out"
  CHANGED=1
}

# The old setup's containers may hold its database and ports. Offer to stop them.
old_containers_check() {
  local name
  [[ $MIG == yes ]] || return 0
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    printf '  WARNING   the old "%s" is running. It may hold your sessions database and ports.\n' "$name"
    if confirm "docker container stop $name"; then run docker container stop "$name"; fi
  done < <(docker ps --filter "label=com.docker.compose.project.working_dir=$OLD_STACK" --format '{{.Names}}' 2>/dev/null)
}

# The last lines: delete this installer, look for a newer one, or leave it.
finish_menu() {
  local self=${1:-} tmp
  printf '\nA new installer may always be downloaded with:\ncurl -fsSLO %s/install.sh && bash install.sh\n' "$RAW"
  [[ -f $self && ( -t 0 || -n ${AIDE_MENU:-} ) ]] || return 0
  # Inside a git checkout, this file is the repository's own: never delete or replace it.
  if git -C "$(dirname -- "$self")" ls-files --error-unmatch -- "$(basename -- "$self")" >/dev/null 2>&1; then return 0; fi
  cat <<'MENU'

Would you like to
  1. delete this installer?
  2. check for a newer installer and run if available?
  3. nothing. leave the installer where it is
MENU
  ask_valid "  Choice [1]: " 1 valid_choice Choice 3
  case $ANSWER in
    1)
      if [[ -n $SOURCE ]]; then echo "  Not deleted: --source."; else rm -f -- "$self"; echo "  Deleted $self"; fi ;;
    2)
      tmp=$(mktemp)
      if ! curl -fsSL -o "$tmp" "$RAW/install.sh"; then echo "  Could not download the installer."; rm -f -- "$tmp"; return 0; fi
      if cmp -s "$tmp" "$self"; then
        echo "  This is already the newest installer."
      elif [[ -n $SOURCE ]]; then
        echo "  A newer installer was found. Not replaced: --source."
      else
        echo "  A newer installer was found. Replacing this one and running it."
        cat "$tmp" > "$self.new"; chmod --reference="$self" "$self.new" 2>/dev/null || true
        mv -f -- "$self.new" "$self"
        rm -f -- "$tmp"
        exec bash "$self"
      fi
      rm -f -- "$tmp" ;;
  esac
}

# The stack folder of an earlier install: its container, this folder, or a search under home.
find_stack() {
  local dir f
  # The container is aide-office now; an install from before the rename is still called aide.
  for c in aide-office aide; do
    dir=$(docker inspect "$c" --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' 2>/dev/null || true)
    if [[ -n $dir && -f $dir/.env ]]; then printf '%s' "$dir"; return 0; fi
  done
  if [[ -f compose.yaml && -f .env ]] && grep -q '^PATH_STACK=' .env; then printf '%s' "$PWD"; return 0; fi
  # An .env that this installer wrote has a PATH_STACK line.
  while IFS= read -r f; do
    if grep -q '^PATH_STACK=' "$f" 2>/dev/null; then dirname -- "$f"; return 0; fi
  done < <(find "$PWD" "$HOME" -maxdepth 3 -name .env -path '*aide*' 2>/dev/null)
  printf '%s' "$HOME/aide_stack"
}

# The AIDE home folder on this computer: PATH_HOME, or PATH_STACK/aide-office.
# An older install used PATH_STACK/aide with no PATH_HOME: that folder stays in use.
home_folder() {
  local dir
  dir=$(env_get PATH_HOME)
  [[ -n $dir ]] || { [[ -d $STACK/aide && ! -e $STACK/aide-office ]] && dir=$STACK/aide; }
  [[ -n $dir ]] || dir=$STACK/aide-office
  printf '%s' "$dir"
}

# The folder that becomes ~/.ssh inside AIDE, from what .env holds now.
ssh_folder() {
  local dir
  dir=$(env_get PATH_SSH)
  [[ -n $dir ]] || dir=$(home_folder)/.ssh
  printf '%s' "$dir"
}

# Make the key and say where to add it.
github_step() {
  KEY_DIR=$(ssh_folder)
  run mkdir -p -- "$KEY_DIR"
  github_key "$KEY_DIR"
  github_help
}

# A later step may change the folder. Only a key made here (comment "aide") is moved.
move_key() {
  local new=$1 file
  [[ -n ${KEY_DIR:-} && $KEY_DIR != "$new" ]] || return 0
  as_root test -e "$new/id_ed25519" && return 0
  as_root grep -qs ' aide$' "$KEY_DIR/id_ed25519.pub" || return 0
  for file in id_ed25519 id_ed25519.pub; do as_root mv -- "$KEY_DIR/$file" "$new/$file"; done
  echo "Moved the GitHub key to $new"
}

# Web password, sandbox key and llama key, as files.
passwords() {
  local secrets
  secrets=$(env_get PATH_SECRETS); secrets=${secrets:-./.secrets}
  run mkdir -p -- "$secrets"
  run chmod 700 "$secrets"
  # Printed like a question, but nothing is asked: OpenCode only accepts this user name.
  printf '  %-*s %s%*s[opencode]: opencode\n' "$LABEL_W" "opencode user name" "(hardcoded by OpenCode)" "$((COL_W - 23 - 11))" ''
  secret "$secrets/opencode_password" "$(printf '  %-*s ' "$LABEL_W" "opencode password")" "auto-generated" random "(opencode_password)" "$COL_W"
  if (( ! DRY_RUN )) && [[ ! -s $secrets/opencode_password ]]; then
    rm -f -- "$secrets/opencode_password"
    die "the web password cannot be empty"
  fi
  # The sandbox runs OpenCode, which needs no key for its free models. Compose needs the file.
  [[ -n $(env_get SANDBOX_KEY_ENV) ]] || env_set SANDBOX_KEY_ENV OPENCODE_API_KEY
  run mkdir -p -- "$secrets/sandbox_auth"
  if [[ ! -e $secrets/sandbox_api_key ]]; then
    if (( DRY_RUN )); then printf '[dry-run] write %s\n' "$secrets/sandbox_api_key"
    else (umask 077; : > "$secrets/sandbox_api_key"); fi
  fi
  if [[ ! -e $secrets/llama_api_key ]]; then
    if (( DRY_RUN )); then printf '[dry-run] write %s\n' "$secrets/llama_api_key"
    else head -c 24 /dev/urandom | base64 > "$secrets/llama_api_key"; fi
  fi
  local file
  for file in "$secrets/opencode_password" "$secrets/sandbox_api_key" "$secrets/llama_api_key"; do
    if [[ -O $file ]]; then run chmod 600 "$file"; fi
  done
  # The sandbox runs as uid 1000 and must read its own key.
  SUDO_WHY="give the password files to user $OWNER"
  (( $(id -u) == 1000 )) || as_root chown "$OWNER" "$secrets/sandbox_api_key" "$secrets/sandbox_auth"
  SUDO_WHY=''
}

questions() {
  local line title='' data
  data=$(home_folder)
  local -a rows=()
  # The list is read on fd 3, so that the answers still come from the keyboard.
  while IFS= read -r -u 3 line; do
    if [[ $line == '#'* ]]; then
      if [[ -n $title ]]; then section "$title" "${rows[@]}"; fi
      title=${line#\#}
      rows=()
    else
      rows+=("$line")
    fi
  done 3< <(variables)
  section "$title" "${rows[@]}"
}

main() {
  while (( $# )); do
    case $1 in
      --base) [[ $# -ge 2 ]] || usage_error "--base needs a value"; BASE=$2; shift 2 ;;
      --source) [[ $# -ge 2 ]] || usage_error "--source needs a value"; SOURCE=$2; shift 2 ;;
      --no-start) START=0; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      -h|--help) usage; return 0 ;;
      *) usage_error "unknown argument: $1" ;;
    esac
  done
  if [[ -n $SOURCE ]]; then
    [[ -d $SOURCE ]] || die "not a folder: $SOURCE"
    SOURCE=$(cd "$SOURCE" && pwd)
  fi
  load_parts
  command -v docker >/dev/null 2>&1 || die "docker is not installed"
  docker compose version >/dev/null 2>&1 || die "docker compose is not available"

  echo "AIDE (AI Integrated Development Environment) Installation Script"
  echo "  - You may rerun this script again at any time to change your answers."
  echo "  - Enter accepts the [default]."
  echo "  - A new AIDE home folder does not move your old files."
  overview

  # Step 1 is asked before the stack folder is chosen, so it works on a copy.
  STACK=${BASE:-$(find_stack)}
  STACK=${STACK/#\~/$HOME}
  [[ $STACK == /* ]] || STACK=$PWD/${STACK#./}
  TMP1=$(mktemp -d)
  trap 'rm -rf -- "${SCRIPTS_TMP:-}" "$TMP1"' EXIT
  if [[ -f $STACK/.env ]]; then
    echo "Found an install in $STACK: your values are the defaults."
    cp -- "$STACK/.env" "$TMP1/.env"
    cd -- "$TMP1"
    rename_old_names
  else
    cd -- "$TMP1"
    fetch .env
  fi

  questions

  local data
  data=$(home_folder)
  if wanted LLAMA_VERS; then
    # compose.yaml passes the GPU to llama.cpp; without one, a harmless device takes its place.
    # The groups that own the GPU nodes on this computer (not fixed numbers).
    if [[ -e $GPU ]]; then
      local card render
      card=$(find "$GPU" -maxdepth 1 -name 'card*' 2>/dev/null | sort | head -n 1 || true)
      render=$(find "$GPU" -maxdepth 1 -name 'renderD*' 2>/dev/null | sort | head -n 1 || true)
      [[ -z $card ]] || env_set LLAMA_GID_VIDEO "$(stat -c %g "$card")"
      [[ -z $render ]] || env_set LLAMA_GID_RENDER "$(stat -c %g "$render")"
      env_set LLAMA_GIDLIST "$(env_get LLAMA_GID_VIDEO),$(env_get LLAMA_GID_RENDER)"
      # compose rejects equal group_add items: the extra group is the render group only if it differs
      if [[ $(env_get LLAMA_GID_RENDER) != "$(env_get LLAMA_GID_VIDEO)" ]]; then
        env_set LLAMA_GID_EXTRA "$(env_get LLAMA_GID_RENDER)"
      else env_set LLAMA_GID_EXTRA 65534; fi
    fi
    if [[ ! -e $GPU ]]; then env_set LLAMA_DEVICE /dev/null
    elif [[ $(env_get LLAMA_DEVICE) == /dev/null ]]; then env_set LLAMA_DEVICE /dev/dri; fi
  fi
  # Older installs used compose profiles for these parts; the include lines replace them.
  if [[ -f .env && -z ${DRY_RUN##0} ]]; then sed -i '/^COMPOSE_PROFILES=/d' .env; fi

  step "Set up and start"
  echo "Checking"
  check_system
  echo "Optional containers"
  set_includes
  echo "Creating folders"
  local key sub dir
  local -a dirs=()
  for key in CONFIG:.config LOCAL:.local CACHE:.cache PROJECTS:projects SDKS:sdks SSH:.ssh MODELS:models SANDBOX:sandbox; do
    sub=${key#*:}; key=${key%%:*}
    dir=$(env_get "PATH_$key"); dir=${dir:-$data/$sub}
    dirs+=("$dir")
    if [[ $key == SSH ]]; then act creating "$dir" "mode 700"; else act creating "$dir"; fi
    run mkdir -p -- "$dir"
    if [[ $key == SSH ]]; then run chmod 700 "$dir" 2>/dev/null || as_root chmod 700 "$dir"; fi
  done
  local staff
  staff=$(env_get PATH_STAFF); staff=${staff:-$data/staff}
  if (( ${AIDE_AS_USER:-$EUID} != 0 )); then
    box '' <<'EOF'
The remaining items need root (sudo) to create:
  - the staff folder (root-owned, so agents cannot edit their rules)
  - models.ini
  - the owner of the folders, if you are not user 1000
EOF
    SUDO_OK=1
    (( DRY_RUN )) || sudo -v
  fi
  act creating "$staff" "root-owned, read-only for agents"
  as_root mkdir -p -- "$staff"
  as_root chown root:root "$staff"
  act chown "$staff" "root:root"
  if (( $(id -u) != 1000 )); then
    for dir in "${dirs[@]}" "$data"; do
      act chown "$dir" "$OWNER"
      as_root chown "$OWNER" "$dir"
    done
  fi
  if wanted LLAMA_VERS; then
    dir=$(env_get PATH_MODELS); dir=${dir:-$data/models}
    # llama.cpp is started with this preset file.
    if [[ ! -e $dir/models.ini ]]; then
      act creating "$dir/models.ini" "root"
      as_root touch "$dir/models.ini"
    fi
  fi

  local ssh_dir
  ssh_dir=$(ssh_folder)
  move_key "$ssh_dir"
  github_key "$ssh_dir"

  migrate_copy "$data"

  echo "Adding shortcuts"
  act adding "aide-cli, aide-staff-update, aide-sandbox" "to $BASHRC"
  if grep -qs '^alias aide-move-staff=' "$BASHRC"; then
    act removing "the old alias aide-move-staff" "its script is gone"
    SUDO_WHY="remove the old alias from $BASHRC"
    as_root sed -i '/^alias aide-move-staff=/d' "$BASHRC"
    SUDO_WHY=''
  fi
  add_alias aide-cli "docker exec -it -u aide aide-office opencode"
  add_alias aide-staff-update "docker exec -u root aide-office aide-staff-update"
  add_alias aide-sandbox "docker compose -f $PWD/compose.yaml run --rm sandbox"

  if (( START )); then
    echo "Starting AIDE"
    # Turning one off must also remove its container.
    wanted LLAMA_VERS || drop_container llama_cpp
    wanted WHISPER_VERS || drop_container whisper
    wanted WATCHTOWER_VERS || drop_container watchtower
    wanted SANDBOX_RUNNER_VERS || drop_container aide_sandbox_runner
    act running "docker compose pull"
    run docker compose pull
    # A changed password or value needs new containers. This ends running sessions.
    if (( CHANGED )); then
      act running "docker compose up -d --force-recreate"
      run docker compose up -d --force-recreate
    else
      act running "docker compose up -d"
      run docker compose up -d
    fi
  fi
  say "Done"
  web_line "$(env_get OPENCODE_PORT | grep . || echo 4096)"
  pair_lines
  printf 'To load the bashrc aliases created during installation either open a new shell or run:\n  source %s\n' "$BASHRC"
  cat <<'LIST'
Aliases:
  aide-cli           OpenCode in the terminal
  aide-staff-update  update the agents and skills
  aide-sandbox       try code you do not trust
LIST
  finish_menu "$SELF"
}

# Run main only when this file is run, so that a test can load the functions.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
