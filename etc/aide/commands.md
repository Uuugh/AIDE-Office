# AIDE commands
Run on the host, not in the container. You cannot run them: the container has no docker.

| Command | What it does |
|---|---|
| `aide-staff-update` | Updates `staff` from `STAFF_REPO` at `STAFF_VERS`. Run it after a staff change is pushed. It updates only the agents and skills. |
| `aide-office-update` | Host alias. Downloads the newest `install.sh` into the stack folder and runs it again: this updates the installer and `compose.yaml`. It keeps the `.env` values and saves the old `compose.yaml` as `compose.yaml.bak`. Run it after an installer or compose change is pushed. In the container the same name is only a link to `aide-staff-update`. |
| `aide-cli` | Opens the OpenCode TUI in this container, as `aide`. |
| `aide-sandbox` | Runs the job in `AIDE_HOME/sandbox` in a fresh throwaway AIDE. |

If the host runs the sandbox runner (installed by default), you can start the sandbox yourself: put the job in `AIDE_HOME/sandbox`, create the empty file `sandbox/run`, and read `sandbox/out-runner.log` and `sandbox/out/`. The runner starts within 2 seconds. If it is not installed, nothing happens: ask the user to run `aide-sandbox`.

These are the only user commands now. Do not name others.
