# AIDE-Office layout
The memory file for how aide is laid out. Decided with the user on 2026-12-16.

## Three parts
| Part | What | Updated by |
|---|---|---|
| AIDE | the container | `docker pull` |
| AIDE-Staff | agents and skills | git |
| Projects | the code | git |

## Rules
- **Staff** is the installed AIDE-Staff at `/home/aide/staff` (an older install may still mount it at `/home/aide/office`; the update script then uses that path). Root owns it, so `aide` can read the rules and cannot edit them. Root updates it when the container starts (`aide-staff-update`: `git pull --ff-only` for `latest`, a pinned checkout otherwise). `STAFF_REPO` and `STAFF_VERS` choose the staff.
- **Entrypoint:** the Debian image starts as root, pulls the staff, then drops to `aide` with `gosu`. Every session starts in `staff`. The same staff serves all projects.
- **Projects** are at `/home/aide/projects/NAME` and hold code only. No agent files are in them. The agents edit them by path.
- **Editing the staff:** edit the source clone at `projects/AIDE-Staff`, merge fast-forward only, push. `staff` picks the change up when the user runs `aide-staff-update`.
- **Writable state:** decisions and handoffs cannot live in `staff` (read-only to `aide`). They go in `.local/state/aide`, outside every git repo.
- **Home:** `AIDE_HOME` is `/home/aide`. `.config`, `.local`, `.cache`, `.ssh`, `staff`, `projects` and `sdks` are mounted from `~/aide-office/...` on the host.

## Host folders (install step)
```sh
mkdir -p ~/aide-office/{.config,.local,.cache,projects,sdks,.ssh,staff}
chmod 700 ~/aide-office/.ssh
```

## OpenCode layout (observed)
| Variable | Default | Path | Holds |
|---|---|---|---|
| `XDG_CONFIG_HOME` | `~/.config` | `~/.config/opencode` | `opencode.jsonc`, private `service.json`, `package.json`, `node_modules` (plugins) |
| `XDG_DATA_HOME` | `~/.local/share` | `~/.local/share/opencode` | `opencode.db` (plus `-shm`, `-wal`, `.bak`), `log/`, `repos/`, `shell`, `tool-output` |
| | | `~/.local/share/opencode/log` | `opencode.log`, heap and CPU profiles |
| | | `~/.local/share/opencode/repos` | cloned git repos for references |
| | | `~/.local/share/opencode/worktree` | git worktrees |
| `XDG_STATE_HOME` | `~/.local/state` | `~/.local/state/opencode` | `service.json` (service registry), locks, pty |
| `XDG_CACHE_HOME` | `~/.cache` | `~/.cache/opencode` | `bin/`, `npm/` (files that can be rebuilt) |
| | | `/tmp/opencode` | temp files |
| | | `/etc/opencode` | system-wide managed config: `opencode.json`, `agents/`, `commands/`, `skills/`, `plugins/`; highest precedence |

Compose sets `HOME` and the four `XDG_*` variables from `AIDE_HOME`, so OpenCode finds these paths with no links.

## Optional parts
- Each optional container has its own folder with a `compose.yaml`, listed under `include:` in the top-level `compose.yaml`: `llama.cpp/`, `whisper/`, `watchtower/`, `sandbox-runner/`.
- `sandbox_runner` is the only container with the docker socket. It mounts the stack folder read-only at the same path as on the host and the sandbox folder, and runs one fixed command when `sandbox/run` appears. The log is `sandbox/out-runner.log`. `aide-office` has no docker access.

## Merge (install.sh, migrate step)
One question, default no: "Merge something from another setup into this one?". On yes: old folders, a checklist of kinds, optional extra paths.
`merge_stage` copies read-only into `<state>/aide/merge-staging/old/<kind>/` (never overwrites; DB as sqlite snapshot; secrets chmod go-rwx).
`mig_handoff` fills `scripts/merge/handoff.tmpl.md` into `<state>/aide/aide-merge-handoff.md` and puts the tools of `scripts/merge/` in `merge-staging/merge-tools/`.
The installer merges nothing; the first agent does. AIDE-Staff must read the handoff at session start (not edited here).
