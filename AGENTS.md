# AGENTS.md

Bash-only container entrypoint for the IB Client Portal (IBCP). Only
`scripts/manager.sh` is an entrypoint; `_env.sh`, `_utils.sh`,
`_install_ibcp.sh`, and `_run_ibcp.sh` are sourced libraries (the `_` prefix is
the signal; every file is committed mode 755, so the exec bit means nothing).

No Dockerfile, CI, tests, or dependency manifest lives here. The IBCP install is
external: `$IBCP_DIR` (default `/home/ibcp`) must already contain `bin/run.sh`.
The gateway config is rendered at startup by `_generate_ibcp_conf` into
`$IBCP_CONF_PATH` (default `/tmp/ibcpa.conf.yaml`), plus a copy the gateway can
load inside `$IBCP_DIR`, so the bundled `root/conf.ibcpa.yaml` is unused.

## Commands

The only check available (no build/test/lint tooling):

```bash
bash -n scripts/manager.sh
```

With a JVM and an extracted tree, the gateway does boot on a dev laptop, which
is the quickest way to exercise login:

```bash
IBCP_DIR=~/clientportal.gw IB_USERNAME=... IB_PASSWORD=... \
  IB_LOGINTYPE="Paper Trading" scripts/manager.sh
```

Everything else assumes the container: `sudo`, plus Debian's
`dpkg-reconfigure`/`/usr/share/zoneinfo` when `IB_TIMEZONE` is set.

## Login

`IB_USERNAME`, `IB_PASSWORD`, and `IB_LOGINTYPE` are operator-supplied
environment variables (Compose `environment:`): never defaulted, never logged,
read raw where used. `IB_LOGINTYPE` is exactly `Live Trading` or
`Paper Trading` (gateway `login_type` 1/2); blank omits the parameter. Blank
credentials are not fatal, the gateway still starts for a browser login.

`_maintenance_cycle` concludes a login is needed when `GET $IBCP_URL/` (302 to
`/sso/Login?...`, body carrying `<title>Login</title>` / `loginformWrapper`)
matches, or when `GET /v1/api/online-session/state` answers 401. That endpoint
answers 200 once authenticated and anything else while the gateway is still
starting. Login is a POST to `/v1/api/online-session/formlogin`.

## Gotchas

- Never echo `$IB_PASSWORD`; report username, status, and body only. A 401/403
  or a `pending2fa` body sets `G_LOGIN_FAILED`, which stalls retries for
  `$IBCP_LOGIN_RETRY_INTERVAL` so attempts cannot lock the account, and stays
  set across a gateway restart on purpose.
- Body-less POSTs need `Content-Length: 0`, otherwise IB's edge answers 411, and
  `GET /` needs `-L` to reach the login page behind the 302.
- The gateway only loads a real config file inside `$IBCP_DIR`: `bin/run.sh`
  forwards `--conf ../$1`, and a path outside that tree, or a symlink to one,
  dies at startup with `IOException: Stream closed`. So `_generate_ibcp_conf`
  renders to `IBCP_CONF_ABS` wherever it is and, when that is outside the tree,
  keeps a loadable copy at `$IBCP_DIR/root/$IBCP_CONF_NAME` and hands that to
  `run.sh` as `IBCP_CONF_ARG`. Files are rewritten only when the rendered text
  differs, where `$(<file)` ignores trailing blank lines.
- Supervision is pid-only: `_maintenance_cycle` returns 1 once `IBG_PID` is gone
  and `_run_ibcp` restarts the gateway. A wedged but living JVM goes unnoticed.
- `_info`/`_succeeded`/`_err` use `printf '%b'`, so call sites pass their own
  `\n`, every escape is interpreted, and working `tput`/terminfo data is needed.
- `_wait_for_pid` and `repl` are unused scaffolding. `_wait_for_pid` waits for a
  file rather than a pid and breaks on paths with spaces.
- Keep `$IBCP_ARGS` unquoted (`"$IBCP_EXEC" $IBCP_ARGS`) so it word-splits.
- Env names: `IB_*` is runtime input, `IBCP_*` is install paths and internal
  knobs such as `IBCP_URL`, timeouts, and poll intervals.
