#!/bin/sh
# Entrypoint of the sandbox service: run one agent job in a fresh container, then exit.
# Folder $AIDE_HOME/sandbox: job.md (the prompt), code/ (what is tested), out/ (results).
# Cleanup: job.md, code/ and any links are removed when the run ends. Only out/ stays.
set -eu

AIDE_HOME=${AIDE_HOME:-/home/aide}
BOX=${AIDE_SANDBOX_DIR:-$AIDE_HOME/sandbox}
KEY_FILE=${SANDBOX_KEY_FILE:-/run/secrets/sandbox_api_key}
KEY_ENV=${SANDBOX_KEY_ENV:-OPENCODE_API_KEY}
LIMIT=${SANDBOX_TIMEOUT:-900}
AUTH=${SANDBOX_AUTH_FILE:-$AIDE_HOME/.sandbox-auth/openai.json}
signed_in=0

die() { printf 'aide-sandbox-run: %s\n' "$*" >&2; exit 1; }

case $KEY_ENV in ""|[0-9]*|*[!A-Z0-9_]*) die "bad SANDBOX_KEY_ENV: $KEY_ENV" ;; esac
case $LIMIT in ""|*[!0-9]*) die "bad SANDBOX_TIMEOUT: $LIMIT" ;; esac

# A ChatGPT sign-in changes each time it is renewed, so it is saved back after use.
save_auth() {
  new=$(mktemp "$AUTH.XXXXXX")
  if opencode auth export openai --standalone > "$new" 2>/dev/null && grep -q refresh "$new"; then
    mv -f -- "$new" "$AUTH"
  else
    rm -f -- "$new"
    printf 'aide-sandbox-run: could not save the ChatGPT sign-in; run: aide-sandbox login\n' >&2
    return 1
  fi
}

if [ "${1:-}" = login ]; then
  [ "$KEY_ENV" = OPENAI_CHATGPT ] || die "login is for a ChatGPT subscription; run install.sh"
  opencode auth login openai --method chatgpt-token-sharing --standalone
  save_auth
  echo "Signed in."
  exit 0
fi
[ -s "$BOX/job.md" ] || die "no job: $BOX/job.md"
if [ "$KEY_ENV" = OPENAI_CHATGPT ]; then
  [ -s "$AUTH" ] || die "not signed in to ChatGPT; run: aide-sandbox login"
  # Two runs at once would spoil the sign-in.
  exec 9> "$AUTH.lock"
  flock -n 9 || die "another sandbox run is using the ChatGPT sign-in"
elif [ "$KEY_ENV" != OPENCODE_API_KEY ]; then
  [ -s "$KEY_FILE" ] || die "no key or token in the sandbox_api_key secret file"
fi

# The job may leave anything behind. Links go too: a link in out/ could point a
# later reader in aide at one of aide's own secrets.
# shellcheck disable=SC2329  # called by the trap below
cleanup() {
  [ "$signed_in" = 0 ] || save_auth || true
  rm -rf -- "$BOX/code" "$BOX/job.md"
  find "$BOX" -type l -exec rm -f -- {} +
}

rm -rf -- "$BOX/out"
mkdir -p "$BOX/code"
# With no key, OpenCode uses its free models.
if [ "$KEY_ENV" != OPENAI_CHATGPT ] && [ -s "$KEY_FILE" ]; then export "$KEY_ENV=$(cat "$KEY_FILE")"; fi
cd "$BOX/code"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [ "$KEY_ENV" = OPENAI_CHATGPT ]; then
  opencode auth import --standalone "$AUTH" >/dev/null || die "cannot load the ChatGPT sign-in"
  signed_in=1
fi

# A Claude subscription token works only with Claude Code; API keys run OpenCode.
if [ "$KEY_ENV" = CLAUDE_CODE_OAUTH_TOKEN ]; then
  agent=claude
  set -- -p --dangerously-skip-permissions
  [ -n "${SANDBOX_MODEL:-}" ] && set -- "$@" --model "${SANDBOX_MODEL#anthropic/}"
else
  agent=opencode
  set -- run --standalone --auto
  [ -n "${SANDBOX_MODEL:-}" ] && set -- "$@" --model "$SANDBOX_MODEL"
fi
log=$(mktemp)
status=0
timeout "$LIMIT" "$agent" "$@" "$(cat "$BOX/job.md")" > "$log" 2>&1 || status=$?
cd "$BOX"
# out/ is made new here, so nothing the job put there is followed.
rm -rf -- "$BOX/out"
mkdir -p "$BOX/out"
cp -- "$log" "$BOX/out/result.log"
# The model calls of this run, so the office can count them against its daily limits.
# This container is new, so its database holds only this run.
python3 -I - "${XDG_DATA_HOME:-$AIDE_HOME/.local/share}/opencode/opencode.db" > "$BOX/out/usage.tsv" 2>/dev/null <<'PY' || rm -f -- "$BOX/out/usage.tsv"
import collections, json, sqlite3, sys
c = sqlite3.connect('file:%s?mode=ro' % sys.argv[1], uri=True)
n = collections.Counter()
for (data,) in c.execute("SELECT data FROM session_message WHERE type = 'assistant'"):
    model = (json.loads(data).get('model') or {}).get('id')
    if model:
        n[model] += 1
for model, count in sorted(n.items()):
    print(model, count)
PY
# If status is non-zero, or the log has "RESULT: FAIL", or the log lacks "RESULT: PASS", status becomes 1.
if [ "$status" -eq 0 ]; then
  if grep -q '^RESULT: FAIL$' "$log" || ! grep -q '^RESULT: PASS$' "$log"; then
    status=1
  fi
else
  status=1
fi
printf '%s\n' "$status" > "$BOX/out/status"
cat "$log"
printf 'aide-sandbox-run: exit %s, results in %s/out\n' "$status" "$BOX" >&2
exit "$status"
