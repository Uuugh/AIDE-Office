# Ai Integrated Development Environment

AIDE-Office (AIDE for short) is a set of shared skills, agents and scripts for AI coding assistants. It is built to work in OpenCode, Claude Code, Codex and GitHub Copilot.

## Install
You need Docker with Compose. Run as your normal user:
```sh
curl -fsSLO https://raw.githubusercontent.com/Uuugh/AIDE-Office/main/install.sh && bash install.sh
```
It asks in six steps, each value with a default: versions, folders, credentials, server and sandbox, then it starts AIDE. The stack goes in `~/aide_stack` and your files in `aide-office` inside it. **Run it again any time to change a value**; it finds the earlier install and Enter keeps each value.
Coming from an older setup? The first question of the migrate step is "Merge something from another setup into this one?" (default **no**: nothing more is asked or written). On **yes**, first put the old data in a folder inside your projects folder, then give that folder. The installer copies it read-only into `~/.local/state/aide/merge-staging` (never overwrites; the old database as a snapshot; owner-only permissions) and writes a short `aide-merge-handoff.md`. At the next container start the logins and the missing config/MCPs are added (nothing replaced). Then start AIDE, connect one provider with `/connect` and tell the assistant: run the migration (skill `aide-core-skill-migrate`). Test: `bash tests/merge-test.sh`.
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
├── sandbox_runner                optional, on                      (SANDBOX_RUNNER_VERS, none = off; starts the sandbox)
├── watchtower                    optional, on                      (WATCHTOWER_VERS, updates aide)
├── whisper                       optional, off         port 8081   (WHISPER_VERS, this server only)
└── sandbox                       on demand                         (aide-sandbox)
</pre>

> **Container Access:** `rw` = read-write · `r` = read-only · `--` = not mounted

**The sandbox runner holds the docker socket.** `sandbox_runner` (optional, on by default; answer `none` at "Would you like Sandbox runner installed?" to leave it out) is the only container with `/var/run/docker.sock`, which means host-level access. It runs one fixed command, `docker compose run --rm sandbox`, when the file `sandbox/run` appears, and runs nothing from the job. The `aide-office` container has no docker access. The runner does not read `PATH_SECRETS`: the sandbox mounts `sandbox_api_key` from that folder through the Docker daemon, so `PATH_SECRETS` may be any absolute path, inside the stack or not (a bind mount too). The file must exist, or the run fails with an error in `sandbox/out-runner.log`. To add it to an existing stack, see `sandbox-runner/compose.yaml`.

**Your keys stay on your server.** Your SSH key is made there, in `~/aide_stack/aide-office/.ssh`, and nothing sends it to the AIDE-Office repo. Inside AIDE, `~/.ssh` and `~/models` are read-only. The image holds GitHub's public keys, which GitHub publishes, so AIDE can confirm it is really talking to GitHub. For another SSH host, add its key to `.ssh/known_hosts` on the server.

| Command | What it does |
|---|---|
| `aide-cli` | OpenCode in the terminal |
| `aide-staff-update` | gets the latest agents and skills (only these) |
| `aide-office-update` | host alias: downloads the newest `install.sh` into the stack folder and runs it again. Your `.env` values are kept and the old `compose.yaml` is saved as `compose.yaml.bak`. Inside the container this name is only a link to `aide-staff-update` |
| `aide-sandbox` | runs one job in a throwaway AIDE |
| `aide-sandbox login` | signs the sandbox in to ChatGPT again |

## Update
```sh
aide-staff-update                                 # Staff (alias from the install step; updates staff/)
aide-office-update                                # AIDE-Office itself (host alias): re-runs the newest installer in the stack folder; keeps .env values, saves the old compose.yaml as compose.yaml.bak
docker compose exec -u aide aide flutter upgrade  # Flutter (stable channel only)
```

Watchtower updates the image by itself. To pin versions, set `AIDE_VERS`, `STAFF_VERS` or `FLUTTER_VERS` in `.env`. To use a different staff, set `STAFF_REPO`.

## Building your own copy
Only if you build the image yourself: [docs/build.md](docs/build.md).

## License
AIDE-Office is licensed under the PolyForm Shield License 1.0.0. See [LICENSE](LICENSE) for the full terms. It is source-available, not open source.

Required Notice: Copyright 2026 Uuugh (https://github.com/Uuugh/AIDE-Office)

Third-party material is listed in [THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md).
