#!/bin/sh
# Offline test of install.sh, in a temp folder only. Never touches the real home or stack folder.
# Always: a dry run. Only as root: a real run and a second run (install.sh needs sudo for the
# staff folder and the owner, and a non-root run cannot do that). Docker is a stub on PATH that
# answers the read-only checks and refuses everything else, so no daemon is used.
# Run: sh tests/installer/test-installer.sh
set -eu
umask 077

repo=$(cd -- "$(dirname -- "$0")/../.." && pwd)
t=$(mktemp -d)
trap 'rm -rf -- "$t"' EXIT

stack=$t/stack
home=$t/home
tmp=$t/tmp
bin=$t/bin
bashrc=$t/bashrc
docker_log=$t/docker.log
mkdir -p -- "$stack" "$home" "$tmp" "$bin"
cp -- "$repo/compose.yaml" "$stack/compose.yaml"
# The template has every PATH_ line commented out; the fixture keeps it that way.
sed 's/^PATH_/# PATH_/' "$repo/.env" > "$stack/.env"
: > "$bashrc"
: > "$docker_log"

cat > "$bin/docker" <<'EOF'
#!/bin/sh
# Stub: answers the read-only checks of install.sh. Anything else is refused and logged.
printf '%s\n' "$*" >> "$DOCKER_LOG"
case $1 in
  version) exit 0 ;;
  compose) [ "${2:-}" = version ] && exit 0 ;;
  ps) exit 0 ;;
esac
printf 'refused: %s\n' "$*" >> "$DOCKER_LOG"
exit 1
EOF
chmod 700 "$bin/docker"

# run_installer LOG [OPTION...]: one run of install.sh on the fixture, with no terminal input.
run_installer() {
  _log=$1
  shift
  env -i PATH="$bin:/usr/bin:/bin" LANG=C HOME="$home" TMPDIR="$tmp" \
    AIDE_BASHRC="$bashrc" AIDE_GPU="$t/no-gpu" DOCKER_LOG="$docker_log" \
    bash "$repo/install.sh" --base "${base:-$stack}" --source "$repo" --no-start "$@" \
    </dev/null >"$_log" 2>&1
}

oks=0
fails=0
skips=0
ok() { oks=$((oks + 1)); printf 'ok    %s\n' "$1"; }
fail() { fails=$((fails + 1)); printf 'FAIL  %s: %s\n' "$1" "$2"; }
skip() { skips=$((skips + 1)); printf 'skip  %s: %s\n' "$1" "$2"; }

# names DIR: every path under DIR, sorted.
names() { (cd -- "$1" && find . | LC_ALL=C sort); }
# tree DIR: every path under DIR, and a checksum for each file.
tree() {
  (cd -- "$1" && find . | LC_ALL=C sort | while IFS= read -r p; do
    if [ -f "$p" ]; then printf '%s ' "$p"; cksum < "$p"; else printf '%s\n' "$p"; fi
  done)
}
# sources: checksums of the repository files that install.sh reads.
sources() {
  (cd -- "$repo" && cksum install.sh compose.yaml .env scripts/common.sh scripts/prompt.sh \
    scripts/validate.sh llama.cpp/compose.yaml whisper/compose.yaml watchtower/compose.yaml \
    sandbox-runner/compose.yaml)
}

dry_run() {
  echo "== dry run"
  before_stack=$(tree "$stack")
  before_home=$(tree "$home")
  before_src=$(sources)
  dry=$t/dry.log
  rc=0
  run_installer "$dry" --dry-run || rc=$?
  if [ "$rc" -eq 0 ]; then ok "dry run exits 0"
  else fail "dry run exits 0" "exit $rc: $(tail -n 1 "$dry")"; fi
  if grep -q '^\[dry-run\]' "$dry"; then ok "dry run prints its plan"
  else fail "dry run prints its plan" "no [dry-run] line in $dry"; fi
  if [ "$(tree "$stack")" = "$before_stack" ] && [ "$(tree "$home")" = "$before_home" ]; then
    ok "dry run: no folder or file created or changed in the fixture"
  else fail "dry run: no folder or file created or changed in the fixture" "the fixture tree changed"; fi
  if [ "$(sources)" = "$before_src" ]; then ok "dry run: no repository file changed"
  else fail "dry run: no repository file changed" "a source file changed"; fi
  if [ ! -s "$docker_log" ] || ! grep -q '^refused' "$docker_log"; then
    ok "dry run: no docker command that changes state was tried"
  else fail "dry run: no docker command that changes state was tried" "see the refused lines"; fi
  if [ -z "$(ls -A -- "$tmp")" ]; then ok "dry run: its temp folder was removed"
  else fail "dry run: its temp folder was removed" "files left in $tmp"; fi
}

real_run() {
  echo "== real run"
  cp -- "$stack/.env" "$t/env-initial"
  real=$t/real.log
  rc=0
  run_installer "$real" || rc=$?
  if [ "$rc" -eq 0 ]; then ok "real run exits 0"
  else fail "real run exits 0" "exit $rc: $(tail -n 1 "$real")"; fi

  # The paths after "creating" in the installer's own output. A models.ini is a file, so -e.
  sed -n 's/^  creating *//p' "$real" | sed 's/   (.*$//' > "$t/created.txt"
  bad=''
  while IFS= read -r p; do
    case $p in
      "$t"/*) [ -e "$p" ] || bad="$bad $p" ;;
      *) bad="$bad $p(outside the fixture)" ;;
    esac
  done < "$t/created.txt"
  if [ -s "$t/created.txt" ] && [ -z "$bad" ]; then ok "real run: every folder it lists as created exists"
  else fail "real run: every folder it lists as created exists" "missing or outside:${bad:- (none listed)}"; fi

  if grep -Eq '^(LLAMA|WHISPER)_VERS=' "$t/env-initial"; then
    skip "real run: no models folder without LLAMA_VERS or WHISPER_VERS" "one of them is set"
  elif [ -n "$(find "$t" -name models -type d)" ]; then
    fail "real run: no models folder without LLAMA_VERS or WHISPER_VERS" "a models folder exists"
  else ok "real run: no models folder without LLAMA_VERS or WHISPER_VERS"; fi

  sed -n 's/^\(PATH_[A-Z_]*\)="\(.*\)"$/\1=\2/p' "$stack/.env" > "$t/paths.txt"
  bad=''
  while IFS= read -r kv; do
    v=${kv#*=}
    case $v in
      /*) case $v in "$t"/*) ;; *) bad="$bad ${kv%%=*}" ;; esac ;;
      ../*|*/../*|*/..) bad="$bad ${kv%%=*}" ;;
    esac
  done < "$t/paths.txt"
  if [ -s "$t/paths.txt" ] && [ -z "$bad" ]; then ok "real run: every PATH_ value in .env is inside the fixture"
  else fail "real run: every PATH_ value in .env is inside the fixture" "outside or none:${bad:- (none written)}"; fi

  # The staff folder: made only with the announced text, and owned by root as that text says.
  staff=$(sed -n 's/^PATH_STAFF="\(.*\)"$/\1/p' "$stack/.env" | tail -n 1)
  announced=0
  if grep -qF "  creating  $staff   (root-owned" "$real"; then announced=1; fi
  present=0
  if [ -n "$staff" ] && [ -d "$staff" ]; then present=1; fi
  if [ "$announced" -eq "$present" ]; then
    if [ "$present" -eq 0 ] || [ -n "$(find "$staff" -prune -user root -print)" ]; then
      ok "real run: staff folder created only as announced, owned by root"
    else fail "real run: staff folder created only as announced, owned by root" "not owned by root"; fi
  else fail "real run: staff folder created only as announced, owned by root" "announced=$announced, present=$present"; fi

  cp -- "$stack/.env" "$t/env-after-run1"
  names1=$(names "$stack"; names "$home")
  rc=0
  run_installer "$t/second.log" || rc=$?
  if [ "$rc" -eq 0 ]; then ok "second run exits 0"
  else fail "second run exits 0" "exit $rc: $(tail -n 1 "$t/second.log")"; fi
  if [ "$(names "$stack"; names "$home")" = "$names1" ]; then ok "second run: no new folder"
  else fail "second run: no new folder" "the folders changed"; fi
  if cmp -s -- "$stack/.env" "$t/env-after-run1"; then ok "second run: .env is byte-identical"
  else fail "second run: .env is byte-identical" "the file changed"; fi
}

# Ownership: own_home in install.sh, run by bash on a fixture home. Read-write paths go to the
# owner; the read-only staff, models and .ssh folders do not.
rw_top='projects sdks .config .local .cache .npm .pub-cache sandbox .bash_history .gitconfig'
rw_known='.local/state/opencode/locks .npm .cache/opencode/npm .cache/bun .pub-cache .config/opencode .bash_history sandbox'
ro_top='staff models .ssh'
# The $ are for the bash that runs own_home, not for this shell: the arguments are $1 (repo), $2 (home).
# shellcheck disable=SC2016
own_cmd='. "$1/scripts/common.sh"; . "$1/install.sh"; own_home "$2" "$2/staff" "$2/models" "$2/.ssh"'

# make_home DIR: an AIDE home with the read-write and read-only folders, and nested files.
make_home() {
  mkdir -p -- "$1"
  for p in projects sdks .config/opencode .local/state/opencode/locks .cache/opencode/npm \
    .cache/bun .npm .pub-cache sandbox staff models .ssh; do
    mkdir -p -- "$1/$p"
  done
  : > "$1/.config/opencode/opencode.json"
  : > "$1/.bash_history"
  : > "$1/.gitconfig"
}

ownership_stub() {
  oh=$t/own/home
  ownbin=$t/ownbin
  mkdir -p -- "$ownbin"
  # shellcheck disable=SC2016 # the stub's $* and $CHOWN_LOG expand when it runs, not here
  printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$*" >> "$CHOWN_LOG"' > "$ownbin/chown"
  chmod 700 "$ownbin/chown"
  make_home "$oh"
  : > "$t/own-chown.log"
  rc=0
  env -i PATH="$ownbin:/usr/bin:/bin" LANG=C CHOWN_LOG="$t/own-chown.log" AIDE_AS_USER=0 \
    bash -c "$own_cmd" own "$repo" "$oh" >"$t/own.log" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then ok "ownership: own_home exits 0"
  else fail "ownership: own_home exits 0" "exit $rc: $(tail -n 1 "$t/own.log")"; fi

  missing=''
  grep -qxF "1000:100 $oh" "$t/own-chown.log" || missing="$missing (home)"
  for p in $rw_top; do
    grep -qxF "1000:100 $oh/$p" "$t/own-chown.log" || missing="$missing $p"
  done
  for p in $rw_known; do
    grep -qxF -- "-R 1000:100 $oh/$p" "$t/own-chown.log" || missing="$missing $p(recursive)"
  done
  if [ -z "$missing" ]; then ok "ownership: every read-write path is changed to the owner"
  else fail "ownership: every read-write path is changed to the owner" "not changed:$missing"; fi

  bad=''
  for p in $ro_top; do
    grep -qF -- " $oh/$p" "$t/own-chown.log" && bad="$bad $p"
  done
  if [ -z "$bad" ]; then ok "ownership: staff, models and .ssh are not changed"
  else fail "ownership: staff, models and .ssh are not changed" "changed:$bad"; fi
}

# Real ownership, as root only: the folders are made root-owned, then own_home must change them.
ownership_real() {
  rh=$t/own-root/home
  make_home "$rh"
  rc=0
  env -i PATH=/usr/bin:/bin LANG=C bash -c "$own_cmd" own "$repo" "$rh" >"$t/own-root.log" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then ok "real ownership: own_home exits 0"
  else fail "real ownership: own_home exits 0" "exit $rc: $(tail -n 1 "$t/own-root.log")"; fi

  bad=''
  for p in . $rw_top .config/opencode/opencode.json .cache/bun; do
    [ "$(stat -c %u "$rh/$p")" = 1000 ] || bad="$bad $p"
  done
  if [ -z "$bad" ]; then ok "real ownership: every read-write path is owned by the owner"
  else fail "real ownership: every read-write path is owned by the owner" "not owned:$bad"; fi

  bad=''
  for p in $ro_top; do
    [ "$(stat -c %u "$rh/$p")" = 0 ] || bad="$bad $p"
  done
  if [ -z "$bad" ]; then ok "real ownership: staff, models and .ssh are not owned by the owner"
  else fail "real ownership: staff, models and .ssh are not owned by the owner" "owned by the owner:$bad"; fi
}

# The alias aide-office-update: its line in the dry run, then run for real on a stack folder
# with a space in its name. A fake curl stands in for the download.
alias_test() {
  echo "== aide-office-update alias"
  base="$t/stack with space"
  mkdir -p -- "$base"
  cp -- "$repo/compose.yaml" "$base/compose.yaml"
  sed 's/^PATH_/# PATH_/' "$repo/.env" > "$base/.env"
  rc=0
  run_installer "$t/alias.log" --dry-run || rc=$?
  base=''
  if [ "$rc" -eq 0 ]; then ok "alias: dry run with a space in the stack path exits 0"
  else fail "alias: dry run with a space in the stack path exits 0" "exit $rc: $(tail -n 1 "$t/alias.log")"; fi
  if grep -q '^  adding .*aide-office-update' "$t/alias.log"; then ok "alias: the shortcut line names aide-office-update"
  else fail "alias: the shortcut line names aide-office-update" "no such line"; fi
  if grep -q '^  aide-office-update  ' "$t/alias.log"; then ok "alias: the Aliases list names aide-office-update"
  else fail "alias: the Aliases list names aide-office-update" "no such line"; fi
  line=$(sed -n "s/^\[dry-run\] add to .*bashrc: \(alias aide-office-update=.*\)\$/\1/p" "$t/alias.log")
  if [ -n "$line" ]; then ok "alias: the dry run prints the aide-office-update alias"
  else fail "alias: the dry run prints the aide-office-update alias" "no alias line in $t/alias.log"; return 0; fi
  want='https://raw.githubusercontent.com/Uuugh/AIDE-Office/main/install.sh'
  case $line in
    *"curl -fsSLO $want && bash install.sh)'") ok "alias: it runs curl -fsSLO on the RAW install.sh and then bash install.sh" ;;
    *) fail "alias: it runs curl -fsSLO on the RAW install.sh and then bash install.sh" "$line" ;;
  esac
  case $line in
    "alias aide-office-update='(cd "*) ok "alias: it starts in a subshell with cd" ;;
    *) fail "alias: it starts in a subshell with cd" "$line" ;;
  esac
  # Run it: the fake curl records where it ran and puts a one-line install.sh there.
  fb=$t/fakebin
  mkdir -p -- "$fb" "$t/elsewhere"
  printf '%s\n' '#!/bin/sh' 'pwd > curl-ran-in.txt' "echo 'pwd > bash-ran-in.txt' > install.sh" > "$fb/curl"
  chmod 700 "$fb/curl"
  rc=0
  (cd -- "$t/elsewhere" && env -i PATH="$fb:/usr/bin:/bin" LANG=C bash -c "shopt -s expand_aliases
$line
aide-office-update
pwd > caller-after.txt") >"$t/alias-run.log" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then ok "alias: it runs with a space in the stack path"
  else fail "alias: it runs with a space in the stack path" "exit $rc: $(tail -n 1 "$t/alias-run.log")"; fi
  if [ "$(cat "$t/stack with space/curl-ran-in.txt" 2>/dev/null)" = "$t/stack with space" ] \
    && [ "$(cat "$t/stack with space/bash-ran-in.txt" 2>/dev/null)" = "$t/stack with space" ]; then
    ok "alias: curl and install.sh both ran in the stack folder"
  else fail "alias: curl and install.sh both ran in the stack folder" "see $t/stack with space"; fi
  if [ "$(cat "$t/elsewhere/caller-after.txt" 2>/dev/null)" = "$t/elsewhere" ]; then
    ok "alias: the folder of the caller does not change"
  else fail "alias: the folder of the caller does not change" "the caller moved"; fi
}

# Fix: staff and models keep their owner when PATH_STAFF and PATH_MODELS are unset in .env.
own_defaults_test() {
  echo "== own_home with unset PATH_STAFF and PATH_MODELS"
  # shellcheck disable=SC2016 # the text is searched for as written, $ and all
  if grep -qF 'own_home "$data" "$(dest STAFF "$data" staff)" "$(dest MODELS "$data" models)" "$(env_get PATH_SSH)"' "$repo/install.sh"; then
    ok "own_home defaults: main passes the default staff and models paths"
  else fail "own_home defaults: main passes the default staff and models paths" "the own_home call in install.sh changed"; fi
  dh=$t/owndef/home
  make_home "$dh"
  mkdir -p -- "$t/owndef/stack"
  : > "$t/owndef/stack/.env"
  : > "$t/owndef-chown.log"
  rc=0
  # shellcheck disable=SC2016 # the arguments are for the bash that runs this: $1 repo, $2 home
  env -i PATH="$ownbin:/usr/bin:/bin" LANG=C CHOWN_LOG="$t/owndef-chown.log" AIDE_AS_USER=0 \
    bash -c 'cd "$3" && . "$1/scripts/common.sh" && . "$1/install.sh" && own_home "$2" "$(dest STAFF "$2" staff)" "$(dest MODELS "$2" models)" "$(env_get PATH_SSH)"' \
    own "$repo" "$dh" "$t/owndef/stack" >"$t/owndef.log" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then ok "own_home defaults: exits 0"
  else fail "own_home defaults: exits 0" "exit $rc: $(tail -n 1 "$t/owndef.log")"; fi
  bad=''
  for p in staff models; do
    grep -qF -- " $dh/$p" "$t/owndef-chown.log" && bad="$bad $p"
  done
  if [ -z "$bad" ]; then ok "own_home defaults: staff and models are not changed"
  else fail "own_home defaults: staff and models are not changed" "changed:$bad"; fi
  if grep -qxF "1000:100 $dh/projects" "$t/owndef-chown.log"; then ok "own_home defaults: projects is still changed"
  else fail "own_home defaults: projects is still changed" "projects was not changed"; fi
}

dry_run
ownership_stub
alias_test
own_defaults_test

if [ "$(id -u)" -eq 0 ]; then
  ownership_real
  real_run
else
  if command -v sudo >/dev/null 2>&1; then sudo_state=present; else sudo_state='not installed'; fi
  why="needs root: install.sh makes the staff folder and changes owners with sudo (uid $(id -u); sudo $sudo_state)"
  skip "real run exits 0" "$why"
  skip "real run: every folder it lists as created exists" "$why"
  skip "real run: no models folder without LLAMA_VERS or WHISPER_VERS" "$why"
  skip "real run: every PATH_ value in .env is inside the fixture" "$why"
  skip "real run: staff folder created only as announced, owned by root" "$why"
  skip "second run exits 0" "$why; it runs after the real run"
  skip "second run: no new folder" "$why; it runs after the real run"
  skip "second run: .env is byte-identical" "$why; it runs after the real run"
  skip "real ownership: every read-write path is owned by the owner" "$why; it changes owners"
  skip "real ownership: staff, models and .ssh are not owned by the owner" "$why; it changes owners"
  skip "real ownership: own_home exits 0" "$why; it changes owners"
fi

printf 'summary: %s ok, %s FAIL, %s skipped\n' "$oks" "$fails" "$skips"
if [ "$fails" -eq 0 ]; then exit 0; fi
exit 1
