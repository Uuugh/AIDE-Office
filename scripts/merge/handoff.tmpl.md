# AIDE merge handoff (for aide-assistant)
Written by install.sh on @DATE@. Read this first. Delete it when the merge is done and the user agrees.

## Task
The user chose to merge material from another setup into this AIDE. The installer only COPIED it, read-only,
into a staging folder. It merged nothing. You do the merge, one topic at a time.
Picked kinds: @KINDS@    Extra sources ("other"): @OTHER@

## Real paths
- Container: @CONTAINER@    Old stack folder (host, untouched): @OLD_STACK@    Old data folder (host, untouched): @OLD_DATA@
- New AIDE home (host): @NEW_HOME@    New staff folder (container): @NEW_STAFF@
- Staging: host @STAGING_HOST@ = container @STAGING@. Copies are in old/<kind>/:
  sessions (OpenCode data incl. opencode.db snapshot, artifacts), transcripts, logins, config, agents, projects/<name>,
  documents, stack (compose.yaml, .env), secrets, other/<n>-<name>. Only the picked kinds exist.
- Tools: @STAGING@/merge-tools/prepare-merge.py, import-sessions.py, swap-db.sh

## Rules
- Never overwrite or delete anything live without a fresh backup AND the user's yes. Never touch the source folders.
- Never overwrite the live DB while the service runs. Never move or delete a session without a fresh backup.
  A move once broke AIDE because the rest of the app was not configured to match the DB.
- Secrets (logins, keys, .env, credential rows): keep them EXACTLY, never print values, chmod 600, never drop them
  from copies you hand to the user. Compare them by name/label only.
- Verify after every step (count, diff, list, a request to the service). Say what you checked and what you could not.
- User style: short answers, ONE topic at a time: topic, material, list, recommendation, options. Complete commands with
  real paths, no placeholders.

## Playbook
1. Inventory old/: list each kind with file counts and sizes. Show it, then stop and ask which topic first.
2. Backup before any change: ONE zip (live DB via the sqlite backup API, config, state, projects touched) in
   @STAGING@/../aide-before-merge.zip. Tell the user the path.
3. For each item compare with what is live by hash/diff: unique (only in old), identical (skip), conflicting (differs).
   Report counts per class. Unique items are copied (cp -an). Conflicts: show the diff, recommend, ask. Identical: skip.
4. One backup zip and one copy-paste command with no placeholders at the end. Then ask whether to delete this file and staging.

## Per kind
### sessions / history
Old DBs may be corrupt or truncated: work on a read-only copy, run `pragma integrity_check`; if it fails use saved JSON
exports (ses_<id>.json: {info, messages, location}). Claude .jsonl transcripts (old/transcripts): copy unique files only.
1. Bring sessions in through the RUNNING service: `python3 -I @STAGING@/merge-tools/import-sessions.py <export dir>`
   (POST /api/experimental/session/import with {info, messages, location}; Basic auth user opencode, password from
   $OPENCODE_PASSWORD, ~/.config/opencode/service.json or ~/.local/state/opencode/service.json). Parents before children;
   409 = exists, skipped. It repairs older exports (parts text/reasoning/tool; tool parts id/name/state.content; assistant
   agent/model/finish enum, rawFinish string; time.created on user and parts). A session that exists with FEWER messages
   than the old copy is reported PARTIAL: after a fresh backup, delete the partial one via the API (a parent's delete
   deletes its children) and import again.
2. Folders: old sessions point to /home/aide/office (and /workspace). Rewrite them to @NEW_STAFF@ in a COPY of the live DB:
   `python3 -I @STAGING@/merge-tools/prepare-merge.py LIVE_DB OLD_DB OUT_DB @NEW_STAFF@ PROJECT_ID /home/aide/office /workspace`.
   Verify OUT_DB in a sandbox `opencode serve` on another port with separate XDG_CONFIG_HOME, XDG_DATA_HOME,
   XDG_STATE_HOME. Then give the user ONE host command: `MERGED=<OUT_DB on the host> MIN=<expected count> bash @STAGING_HOST@/merge-tools/swap-db.sh --dry-run @CONTAINER@`,
   then the same without --dry-run. It stops the container, keeps opencode.db.bak-<time>, installs the copy, starts,
   checks the count, and rolls back by itself on failure.
### logins / credentials
Compare credential rows by integration_id and label (names only). Add only the missing ones from the old DB
(prepare-merge.py does it in the copy); keep the working ones. Claude login (old/logins/claude_auth): copy only if missing.
### config
Diff old/config/opencode.jsonc against ~/.config/opencode/opencode.jsonc. Missing experimental flags, MCPs, plugins,
providers may be added. Never replace the new file. Ask per difference, one topic at a time.
### agents / skills / rules
List old/agents by name. Unique ones are copied. Same name, different content: show the diff and ask. Decisions
(decisions.tsv) and handoffs: append-merge only after the user agrees.
### projects / repos
Per repo: `git -C <repo> remote -v`, `git status --short`, `git log @{u}..` (unpushed commits), stashes. Never discard a repo
with unpushed commits or uncommitted changes without the user's yes. Copy missing repos; for a repo that exists in both,
compare HEAD and report.
### documents / artifacts / deliverables
Copy the files (cp -an). Then check registration: artifact records live in the DB and may need re-registering; open the
web page and confirm they are listed.
### ssh keys and other secrets
Copy only missing keys, chmod 600 (private) / 644 (public), keep file content byte-identical (compare sha256).
Never print a key. Check the key is the one GitHub knows before replacing any working key.
### stack: compose / .env
The old compose mounts the old office folder. Compare with the new compose.yaml and .env; check PATH_* and working_dir
before any restart; never replace the new files. A container created before a folder rename has a dead working dir
(`chdir ... /home/aide/office: no such file`): aide-staff-update then fails until the container is recreated, or run
`docker exec -w / -u root @CONTAINER@ aide-staff-update`. The Claude agent then fails with the misleading "native binary
failed to launch".
### other
Inventory it, say what it looks like, ask where it should go. Copy, never move.
