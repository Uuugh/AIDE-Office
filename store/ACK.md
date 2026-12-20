# ack-task: spec for todo.sh (not implemented here)

`todo.sh` lives in `/home/aide/staff/.agents/skills/aide-assistant-skill-todo/scripts/` and in
`AIDE-Staff`. Neither is in AIDE-Office, so this change was not made. Apply it where the script lives.

## Command

    todo.sh ack-task TASK

- TASK: one task id (letters, digits, dot, dash, underscore). Refuse with exit 1 when missing.
- Calls the store command `ack` through the same store call that the other subcommands use:
  `{"argv": ["ack", TASK]}` to `POST /cmd` on the store.
- Exit 0 and print the store's stdout when it succeeds. Exit 1 and print the store's stderr
  when the store refuses (not complete, already acknowledged, no such task).
- Usage error (exit 2) for a missing or extra argument.

## Why

The dashboard (`store/make-dashboard.py`) shows an Acknowledge button on each completed task.
The button copies this command, so the person runs it in a terminal. The page never calls the store.

## Store side (done)

- `staffdb.py`: `ack(c, task)` refuses unless the task exists, every todo step is `ok`, and it is
  not acknowledged yet. It sets `task.acked_at` and writes a history row with event `ack`.
- `staffdb.py main`: `ack TASK` dispatches to `ack()`.
- `store-server.py`: `ack` is in `ALLOWED`. No new route.

## Test

`test-store-api.py` covers the store side: open task refused, ack after the steps are ok, second ack refused.
