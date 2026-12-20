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
    bash "$repo/install.sh" --base "$stack" --source "$repo" --no-start "$@" \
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

dry_run

if [ "$(id -u)" -eq 0 ]; then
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
fi

printf 'summary: %s ok, %s FAIL, %s skipped\n' "$oks" "$fails" "$skips"
if [ "$fails" -eq 0 ]; then exit 0; fi
exit 1
