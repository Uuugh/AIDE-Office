# shellcheck shell=bash
# Checks for the answers. Sourced by install.sh.

# One crontab field: numbers, *, lists, ranges and steps, within minimum and maximum.
# From syskit (syskit_cron_field).
valid_cron_field() {
  local field=$1 minimum=$2 maximum=$3 part base step low high
  local -a parts=()
  [[ $field =~ ^[0-9*/,-]+$ && $field != ,* && $field != *, && $field != *,,* ]] || return 1
  IFS=, read -r -a parts <<< "$field"
  for part in "${parts[@]}"; do
    base=$part
    if [[ $part == */* ]]; then
      base=${part%%/*}; step=${part#*/}
      [[ $step =~ ^[0-9]{1,2}$ ]] && ((10#$step>=1 && 10#$step<=maximum+1)) || return 1
    fi
    [[ $base == '*' ]] && continue
    if [[ $base =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]]; then
      low=$((10#${BASH_REMATCH[1]})); high=$((10#${BASH_REMATCH[2]}))
    elif [[ $base =~ ^[0-9]{1,2}$ ]]; then
      low=$((10#$base)); high=$low
    else
      return 1
    fi
    ((low>=minimum && high<=maximum && low<=high)) || return 1
  done
}

# Watchtower's six fields: second minute hour day month weekday.
valid_schedule() {
  local -a f=()
  read -r -a f <<< "$1"
  (( ${#f[@]} == 6 )) || return 1
  valid_cron_field "${f[0]}" 0 59 && valid_cron_field "${f[1]}" 0 59 &&
    valid_cron_field "${f[2]}" 0 23 && valid_cron_field "${f[3]}" 1 31 &&
    valid_cron_field "${f[4]}" 1 12 && valid_cron_field "${f[5]}" 0 6
}

# A time zone: a name from the zone database, when this computer has one.
valid_zone() {
  [[ $1 =~ ^[A-Za-z0-9._+/-]+$ && $1 != *..* ]] || return 1
  [[ ! -d /usr/share/zoneinfo ]] || [[ -f /usr/share/zoneinfo/$1 ]]
}

# A whole number, 1 or more.
valid_count() { [[ $1 =~ ^[0-9]{1,9}$ ]] && ((10#$1>=1)); }

# A number that may have decimals, above 0 (CPUs, such as 2 or 1.5).
valid_cpus() { [[ $1 =~ ^[0-9]+(\.[0-9]+)?$ ]] && [[ $1 =~ [1-9] ]]; }

# A memory size: a number with an optional b, k, m or g (4g, 512m).
valid_size() { [[ $1 =~ ^[1-9][0-9]*[bkmgBKMG]?$ ]]; }

# An email address, or none.
valid_email() { [[ $1 == none ]] || [[ $1 =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; }

valid_ipv4() {
  local IFS=. a o
  read -ra a <<<"$1"
  [[ ${#a[@]} -eq 4 ]] || return 1
  for o in "${a[@]}"; do [[ $o =~ ^[0-9]{1,3}$ ]] && ((10#$o<=255)) || return 1; done
}

valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1>=1 && 10#$1<=65535)); }

# A version: an exact tag, "latest", or "none" for a part that can be left out.
valid_version() {
  [[ $2 =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
  case $1 in
    AIDE_VERS|STAFF_VERS) [[ $2 != none ]] ;;
    *) [[ $2 != */* ]] ;;
  esac
}

# What is saved for a version: "latest" becomes the tag that exists for that part.
version_tag() {
  case $1:$2 in
    LLAMA_VERS:latest) echo server-vulkan ;;
    WHISPER_VERS:latest) echo main ;;
    FLUTTER_VERS:latest) echo stable ;;
    *) printf '%s\n' "$2" ;;
  esac
}

# Says what is wrong with an answer. Empty means "not set" and is fine.
valid_answer() {
  local key=$1 value=$2 problem=''
  [[ -n $value ]] || return 0
  case $value in *[\"\$\`\\]*) problem="must not contain \" \$ \` or \\" ;; esac
  case $key in
    PATH_SECRETS) [[ $value == /* || $value == ./* ]] || problem="must start with / or ./" ;;
    PATH_*) [[ $value == /* ]] || problem="must be a full path, starting with /" ;;
    STAFF_REPO|FLUTTER_REPO) [[ $value =~ ^(https?://|git@)[^[:space:]]+$ ]] || problem="must be a git address, such as https://github.com/owner/name" ;;
    *_REPO) [[ $value =~ ^[a-z0-9][a-z0-9._/:-]*$ ]] || problem="must be an image name such as ghcr.io/owner/name" ;;
    *_VERS) valid_version "$key" "$value" || problem="is not a version; none works only for optional parts" ;;
    TZ) valid_zone "$value" || problem="is not a time zone name, such as UTC or Europe/Paris" ;;
    RESTART) case $value in no|always|unless-stopped|on-failure) ;; *) problem="must be no, always, unless-stopped or on-failure" ;; esac ;;
    SANDBOX_TIMEOUT) valid_count "$value" || problem="must be a whole number of seconds, 1 or more" ;;
    SANDBOX_CPUS) valid_cpus "$value" || problem="must be a number above 0, such as 2 or 1.5" ;;
    SANDBOX_MEMORY) valid_size "$value" || problem="must be a size such as 4g or 512m" ;;
    GIT_USER_EMAIL) valid_email "$value" || problem="must be an email address, or none" ;;
    OPENCODE_PAIR_BIND) valid_ipv4 "$value" || problem="must be an IPv4 address such as 127.0.0.1" ;;
    *_PORT) valid_port "$value" || problem="must be a number from 1 to 65535" ;;
    WATCHTOWER_SCHEDULE) valid_schedule "$value" || problem="must be six crontab fields, each in range" ;;
  esac
  [[ -z $problem ]] && return 0
  printf '  %s %s\n' "$key" "$problem"
  return 1
}

# y, yes, n or no, in any case. Sets ANSWER to yes or no.
# shellcheck disable=SC2034  # ANSWER is read by the caller (ask_valid)
valid_yesno() {
  case ${1,,} in
    y|yes) ANSWER=yes ;;
    n|no) ANSWER=no ;;
    *) printf '  must be yes or no (y or n)\n'; return 1 ;;
  esac
}
valid_folder() { [[ -d $1 ]] || { printf '  not a folder: %s\n' "${1:-(empty)}"; return 1; }; }

# valid_choice LABEL COUNT VALUE: a number from 1 to COUNT.
valid_choice() {
  [[ $3 =~ ^[1-9]$ ]] && (($3<=$2)) && return 0
  printf '  %s must be a number from 1 to %s\n' "${1%"${1##*[![:space:]]}"}" "$2"
  return 1
}

# An empty answer, or an existing file or folder.
valid_optional_path() { [[ -z $1 || -e $1 ]] || { printf '  not found: %s\n' "$1"; return 1; }; }
