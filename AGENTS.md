# AGENTS.md

Bash-only container entrypoint skeleton for the IB Client Portal (IBCP).
`scripts/manager.sh` is the only entrypoint; `_env.sh`, `_utils.sh`, and
`_run_ibcp.sh` are sourced libraries (the `_` prefix is the signal — every
file is committed mode 755, so the exec bit means nothing).

No source code, Dockerfile, CI, tests, or dependency manifest lives here. The
IBCP install itself is external: the scripts expect `$IBCP_DIR` (default
`/home/ibcp`) to already contain `bin/run.sh`. The gateway config is generated
at runtime by `_generate_ibcp_conf` into `$IBCP_CONF_PATH` (default
`/tmp/ibcpa.conf.yaml`), so the bundled `root/conf.ibcpa.yaml` is unused.

## Commands

No build/test/lint tooling exists. The only check available:

```bash
bash -n scripts/manager.sh
```

The entrypoint cannot run on a dev laptop — it needs `sudo`, Debian's
`dpkg-reconfigure`/`/usr/share/zoneinfo`, and the IBCP tree. Treat a
Debian-based container as the only execution environment.

## Gotchas

- **Crash recovery does not exist.** `_run_ibcp`
  (`scripts/_run_ibcp.sh:62-83`) backgrounds the gateway and records `IBG_PID`,
  but nothing waits on or checks that pid. Both nested `while true` loops only
  call `_maintenance_cycle`, an infinite `sleep 5`, so the outer loop can never
  iterate. If the gateway dies the container stays "up" with a dead process.
- **Log helpers emit no newline.** `_info`/`_succeeded`/`_err`
  (`scripts/_utils.sh:1-15`) use `printf '%b'`, so call sites must pass their
  own literal `\n` and every escape in the argument is interpreted. They also
  require working `tput`/terminfo data.
- **`_wait_for_pid` is misnamed and unused**: it waits for a *file* then echoes
  its contents (a pidfile reader), and its unquoted `$*` breaks on paths with
  spaces. `repl` is likewise unused. Both are scaffolding for supervision logic
  that is not wired in yet.
- **Keep `$IBCP_ARGS` unquoted** (`"$IBCP_EXEC" $IBCP_ARGS`) — it must
  word-split into multiple arguments.
- **The generated config is rewritten only when it differs.**
  `_generate_ibcp_conf` compares the rendered heredoc against the existing
  `$IBCP_CONF_PATH` by string equality, so `$(<file)` normalizes trailing
  newlines: a file that differs only in trailing blank lines is treated as
  up to date. Changing `IB_LISTEN_PORT` is what forces a rewrite.
- Env var convention: `IB_*` for runtime input, `IBCP_*` for install paths.
