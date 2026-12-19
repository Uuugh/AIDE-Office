# Ai Integrated Development Environment

AIDE-Office (AIDE for short) is a set of shared skills, agents and scripts for AI coding assistants. It is built to work in OpenCode, Claude Code, Codex and GitHub Copilot.

## Install
You need Docker with Compose. Run as your normal user:
```sh
curl -fsSLO https://raw.githubusercontent.com/Uuugh/AIDE-Office/main/install.sh && bash install.sh
```
It asks in six steps, each value with a default: versions, folders, credentials, server and sandbox, then it starts AIDE. The stack goes in `~/aide_stack` and your files in `aide-office` inside it. **Run it again any time to change a value**; it finds the earlier install and Enter keeps each value.
Coming from an older OpenCode or AIDE setup, or merging into one that is in use? The first question of the migrate step is "Merge something from another setup into this one?". The default is **no**: nothing more is asked, copied or written. On **yes** you give the old folders and tick the kinds (sessions, logins, config, agents/skills, projects, documents, compose/.env, SSH keys/secrets, other). The installer only copies them, read-only and never overwriting, into `~/.local/state/aide/merge-staging` and writes `~/.local/state/aide/aide-merge-handoff.md`. The first agent reads that handoff and does the merge with you, one topic at a time, after a backup. AIDE-Staff must show that file at session start (`handoff.sh --agent aide-merge show`). Test: `bash tests/merge-test.sh`.
The first start takes several minutes. Then open `http://HOST:4096` and log in as `opencode` with your password.

llama.cpp (needs a GPU, on by default) and whisper speech-to-text (off by default) are optional; type `none` at their version to leave them out. Whisper has no password, so it is reachable only from the server itself and from AIDE, at `http://whisper:8081`.

**Private git email.** Commits in AIDE use `GIT_USER_EMAIL` from `.env`, applied at every start. Use your GitHub noreply address, and set the same on the server itself and on your laptop:
```sh
git config --global user.email "ID+USERNAME@users.noreply.github.com"
```
## Directory Structure

<pre>
aide_stack/                       PATH_STACK            --
├── compose.yaml                  the Docker stack      --
├── .env                          your answers          --  (some values reach them)
├── aide-migrate.sh               copies an older setup --
├── .secrets/                     PATH_SECRETS          --
│   ├── opencode_password                               r   (in their environment)
│   ├── sandbox_api_key           empty by default      --
│   ├── llama_api_key                                   --
│   └── sandbox_auth/                                   --
└── aide-office/                  PATH_HOME             rw
    ├── .config/                  settings              rw
    ├── .local/                   sessions, logs        rw
    │   └── state/aide/           decisions, handoffs   rw
    ├── .cache/                   cache                 rw
    ├── .ssh/                     GitHub key            r
    ├── staff/                    agents and skills     r   (prevents staff from breaking themselves)
    ├── projects/                 deliverables &amp; repos  rw
    │   ├── <a href="https://github.com/Uuugh/AIDE-Staff">AIDE-Staff/</a>           staff repo            rw  (you clone it; the staff updates future staff)
    │   └── AIDE-Office/          image repo            rw  (you clone it; the image's source)
    ├── sdks/                     Flutter, SDKs         rw
    ├── sandbox/                  sandbox jobs          rw
    └── models/                   models                r   (llama.cpp and whisper)

Containers
├── aide                          always                port 4096
├── llama_cpp                     optional, on          port 8080   (LLAMA_VERS, none = off)
├── sandbox_runner                optional, off                     (SANDBOX_RUNNER_VERS, starts the sandbox)
├── watchtower                    optional, on                      (WATCHTOWER_VERS, updates aide)
├── whisper                       optional, off         port 8081   (WHISPER_VERS, this server only)
└── sandbox                       on demand                         (aide-sandbox)
</pre>

> **Container Access:** `rw` = read-write · `r` = read-only · `--` = not mounted

**The sandbox runner holds the docker socket.** `sandbox_runner` (optional, off by default) is the only container with `/var/run/docker.sock`, which means host-level access. It runs one fixed command, `docker compose run --rm sandbox`, when the file `sandbox/run` appears, and runs nothing from the job. The `aide-office` container has no docker access. Install it only if you want the staff to start the sandbox. To add it to an existing stack, see `sandbox-runner/compose.yaml`.

**Your keys stay on your server.** Your SSH key is made there, in `~/aide_stack/aide-office/.ssh`, and nothing sends it to the AIDE-Office repo. Inside AIDE, `~/.ssh` and `~/models` are read-only. The image holds GitHub's public keys, which GitHub publishes, so AIDE can confirm it is really talking to GitHub. For another SSH host, add its key to `.ssh/known_hosts` on the server.

| Command | What it does |
|---|---|
| `aide-cli` | OpenCode in the terminal |
| `aide-staff-update` | gets the latest agents and skills |
| `aide-sandbox` | runs one job in a throwaway AIDE |
| `aide-sandbox login` | signs the sandbox in to ChatGPT again |

## Update
```sh
aide-staff-update                                 # Staff (alias from the install step; updates staff/)
docker compose exec -u aide aide flutter upgrade  # Flutter (stable channel only)
```

Watchtower updates the image by itself. To pin versions, set `AIDE_VERS`, `STAFF_VERS` or `FLUTTER_VERS` in `.env`. To use a different staff, set `STAFF_REPO`.

## Building your own copy
Only if you build the image yourself: [docs/build.md](docs/build.md).

## License
AIDE-Office is licensed under the PolyForm Shield License 1.0.0. See [LICENSE](LICENSE) for the full terms. It is source-available, not open source.

Required Notice: Copyright 2026 Uuugh (https://github.com/Uuugh/AIDE-Office)

Third-party material is listed in [THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md).
