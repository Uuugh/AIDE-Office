# Design: the sandbox runner and PATH_SECRETS (job 163)

## Fault

The runner container runs `docker compose ... run --rm sandbox` itself. The compose CLI reads a
`file:` secret on the runner's own filesystem, then sends that path to the daemon as a host path.
The runner mounts only `PATH_STACK` (read-only, same path as on the host). If `PATH_SECRETS` is an
absolute path outside `PATH_STACK` (for example `/mnt/SSD/docker/.secrets`), the CLI cannot see
`sandbox_api_key`, warns "secret file ... does not exist", and the sandbox starts with no key.
Volume sources such as `${PATH_SECRETS}/sandbox_auth` are not read by the CLI. The daemon resolves
them on the host, so they already work.

## Does `PATH_SECRETS` set to the in-stack path already work? Yes, with no code change

Example: `PATH_STACK=/home/taichi/stacks/aide_stack`, `PATH_SECRETS=/home/taichi/stacks/aide_stack/.secrets`,
and `.secrets` is a host bind mount (same files as `/mnt/SSD/docker/.secrets`). The runner sees the key
through its `PATH_STACK` mount, and the daemon sees the same host path.

What must hold:

- The bind mount exists on the host before the runner container starts. A Docker bind mount of a
  folder is recursive, so a mount that already exists inside `PATH_STACK` at start is visible in the
  runner. A mount made after the runner started is not visible (mount propagation is private). Restart
  the runner after you mount.
- The mount is the same at the host path the daemon uses. That is true for a host bind mount.
- `PATH_SECRETS` is set in the stack's `.env`. The runner reads it from `$PATH_STACK/.env` through
  `--project-directory`, not from your shell.

Status: from the Docker docs and the code. Not run here, because this container has no docker.

## Options

### A. Mount all of `PATH_SECRETS` into the runner, read-only, at the same path

Fixes the fault. It gives the container that holds the docker socket the `opencode_password`, the
`llama_api_key`, and the `sandbox_auth` login tokens. Most extra access. **Rejected.**

### B. Mount only the file `sandbox_api_key` into the runner, at the same absolute path

The runner reads one file, so the compose CLI finds it. Risks:

- The runner now holds the key, in addition to the socket.
- If the file is missing when the runner starts, Docker creates a root-owned directory at that host
  path. The installer's `[[ ! -e ]]` check then never recreates the file, and the break stays.
- `PATH_SECRETS` must be passed to the runner and must be absolute. A mount point nested in the
  read-only `PATH_STACK` mount is awkward.

### C. Chosen: mount the key as a volume of the `sandbox` service, not as a compose file secret

In `compose.yaml` the `sandbox` service drops `secrets: [sandbox_api_key]` and the top-level
`sandbox_api_key` secret. It gets a long-syntax bind volume instead:

```yaml
      - type: bind
        source: ${PATH_SECRETS:-./.secrets}/sandbox_api_key
        target: /run/secrets/sandbox_api_key
        read_only: true
        bind:
          create_host_path: false
```

- A non-swarm file secret is a bind mount of the same file, so the sandbox sees the same file at the
  same path (`/run/secrets/sandbox_api_key`). `aide-sandbox-run.sh` is unchanged.
- The daemon resolves the source on the host. The runner reads nothing of `PATH_SECRETS`. **The
  runner gets no extra access, and `sandbox-runner/compose.yaml` and `aide-sandbox-runner.sh` do not change.**
- It works the same when `PATH_SECRETS` is unset (`./.secrets` is resolved by compose against
  `PATH_STACK`), inside `PATH_STACK`, or an absolute path outside it. A host bind mount is invisible,
  because the daemon uses the host path. For the in-stack case the runner does not need the mount
  to exist before it starts.
- Missing file: `create_host_path: false` makes Docker fail the run with "bind source path does not
  exist" instead of creating a directory. The error goes to `out-runner.log`. Nothing is created at the
  path, so a later install writes the file as normal. Today a missing file only warns and the sandbox
  starts without a key. The installer always creates the file, so this is only for a deleted file.
- Mode and owner are the host file's, as before (installer: mode 600, owner of the user, sandbox runs
  as 1000:100).
- No secret value is read, printed or stored by this change.

Risks of C:

- `create_host_path` is in the Compose spec. I did not run it here, so run the tests below on a
  host with docker.
- The unused top-level `opencode_password` secret is still declared. If the runner's compose still
  warns about it when `PATH_SECRETS` is outside the stack, the warning is harmless: the `sandbox`
  service does not use that secret. To check on a host with docker.

## Tests (to run on a host with docker; cannot run in this container)

1. `PATH_SECRETS` unset, key file present: `docker compose --profile sandbox config` shows the bind
   source under the stack; `run --rm sandbox` starts with the key.
2. `PATH_SECRETS` absolute and outside `PATH_STACK`, runner mounts only `PATH_STACK`: sandbox starts with the key, no
   "does not exist" warning for `sandbox_api_key`.
3. `PATH_SECRETS` is the in-stack path of a bind mount made before the runner started: works.
4. `sandbox_api_key` removed: the run fails with a bind error, and no directory appears at the path.
