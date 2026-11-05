# AGENTS.md

Bash-only container entrypoint for the IB Client Portal Gateway (IBCP): it
downloads the gateway, starts it, logs it in, and keeps the session up.

- `scripts/manager.sh` is the only entrypoint. The other `scripts/_*.sh` files
  are sourced libraries; the `_` prefix is the signal, and every file is
  committed mode 755, so the exec bit means nothing.
- `java/` is the one non-bash part: IB's login is an SRP handshake, so it is a
  jar built by `java/build.sh`, run by the same JRE the gateway runs on.
- The gateway itself is external. `$IBCP_DIR` (default `/home/ibcp`) is
  downloaded and unpacked at container start, not baked into the image.
- The gateway config is rendered at startup, so the config files that ship
  inside `$IBCP_DIR/root` are unused.
- No CI, dependency manifest, or unit framework lives here. `support/` is a
  host-only harness that fakes the gateway; nothing in it ships in the image,
  and nothing in it is sourced by `scripts/` in either direction.

**How the manager, login, and the maintenance loop work, and why each rule
below exists: [docs/HOW_IT_WORKS.md](docs/HOW_IT_WORKS.md).** Rationale for the
session machinery as ranked notes: [plan/README.md](plan/README.md).

## Layout

```
scripts/
  manager.sh            entrypoint: timezone, proxy, install, hand off
  _env.sh               every default in the repo, in one place
  _utils.sh             printing, interruptible _sleep, process tree kill
  _session.sh           probe, expiry, revival, ladder, bounds, state file
  health.sh             HEALTHCHECK probe: reads the state file, sources nothing
  _run_socat.sh         published port -> localhost-only gateway
  _install_ibcp.sh      download, verify, unpack the gateway
  _run_ibcp.sh          config, start/stop, login, maintenance loop, cleanup
java/
  src/ibcpa/IbcpLogin.java   the SRP handshake
  build.sh                   -> ibcp-login.jar (bytecode 1.8)
dockerfile              two stages on debian:bookworm-slim
build.sh                buildx for linux/arm64 and linux/amd64
docs/HOW_IT_WORKS.md    manager, login, maintenance: how and why
plan/                   ranked notes on the session machinery
support/                host-only harness: fake gateway, scenarios, log assertions
```

`ibcp-login.jar` is a build product and is not committed, so whatever assembles
the image has to build it first.

## Commands

The checks available:

```bash
support/lint.sh                         # bash -n over scripts/*.sh and support/*.sh
bash -n scripts/manager.sh              # one file at a time
```

The session machinery is state transitions IB will not reproduce on demand, so
they are driven against a fake gateway with a scripted scenario, on the host's
`python3`, with no credentials, JVM, docker, or sudo:

```bash
support/run_case.sh happy 20            # NAME [SECONDS]: prints PASS, exits 0
```

The health probe needs no harness: it only reads the state file.

```bash
printf 'status=AUTHENTICATED\nupdated=%s\n' "$(date +%s)" >/tmp/h1
TERM= IBCP_HEALTH_FILE=/tmp/h1 scripts/health.sh          # ready, exits 0
```

```bash
./build.sh                              # image; single-arch: docker build -f dockerfile -t ibcpa .
java/build.sh                           # login jar; needs a JDK, or ECJ_JAR=/path/to/ecj.jar on a JRE
```

With a JVM and an extracted `$IBCP_DIR` tree the gateway boots on a dev laptop,
which is the quickest way to exercise login:

```bash
IBCP_DIR=~/clientportal.gw IB_USERNAME=... IB_PASSWORD=... \
  IB_LOGINTYPE="Paper Trading" scripts/manager.sh
```

Everything else assumes the container: `sudo`, plus Debian's
`dpkg-reconfigure`/`/usr/share/zoneinfo` when `IB_TIMEZONE` is set.

## Run

```bash
docker run -d -p 15000:5000 -e TERM=xterm -e IB_TIMEZONE="America/New York" \
  -e IB_USERNAME=... -e IB_PASSWORD=... -e IB_LOGINTYPE="Paper Trading" ibcpa
```

- Publish 5000, the proxied port; 5000 is AirPlay on macOS, hence the 15000.
- `IB_LOGINTYPE` is exactly `Live Trading` or `Paper Trading`; blank omits it.
- Missing credentials, or a missing jar, is not fatal: the gateway starts and
  waits for a browser login.
- The image carries Temurin 8 (the gateway ships no JRE and its classes are
  bytecode 1.8), scripts at `/opt/ibcpa/scripts`, the jar at `/opt/ibcpa/java`,
  and user `ibcp` (uid 2000, passwordless sudo). The entrypoint is exec form, so
  the manager is PID 1 and `docker stop` reaches its traps.

## Environment

- `IB_*` is operator input: `IB_USERNAME`, `IB_PASSWORD`, `IB_LOGINTYPE`,
  `IB_TIMEZONE`. Never defaulted, never logged, read raw where used.
- `IBCP_*` is install paths and internal knobs, each defaulted in
  `scripts/_env.sh`; a new knob gets a default there too.

| Knob | Default |
|---|---|
| `IBCP_DIR` | `/home/ibcp` |
| `IBCP_DOWNLOAD_URL` | IB's `clientportal.gw.zip` |
| `IBCP_CONF_PATH` | `/tmp/ibcpa.conf.yaml` |
| `IBCP_LISTEN_PORT` | `5001`, the gateway, localhost only |
| `IBCP_PORT` | `5000`, the published port; `off` disables the proxy |
| `IBCP_PROXY_LIMIT` | `3`, proxy restarts tried before the published port is given up on; `0` never gives up |
| `IBCP_URL` | `http://localhost:$IBCP_LISTEN_PORT` |
| `IBCP_COOKIE_JAR` | `/tmp/ibcpa.cookies.txt` |
| `IBCP_HEALTH_FILE` | `/tmp/ibcpa.state`, what the cycle publishes for `health.sh` |
| `IBCP_HEALTH_MAX_AGE` | `180`, how stale that file may get before the probe fails |
| `IBCP_LOGIN_POLL_INTERVAL` | `5` |
| `IBCP_SESSION_POLL_INTERVAL` | `60` |
| `IBCP_SESSION_REFRESH_AHEAD` | `900` |
| `IBCP_LOGIN_RETRY_INTERVAL` | `900`, and the start of the doubling |
| `IBCP_LOGIN_RETRY_MAX` | `7200`, the most one refusal can make the loop wait |
| `IBCP_LOGIN_MAX_ATTEMPTS` | `5`, refusals before automated login stops; `0` never stops |
| `IBCP_2FA_RETRY_INTERVAL` | `3600`, after a password IB accepted but cannot use yet |
| `IBCP_CURL_TIMEOUT` | `30` |
| `IBCP_STATUS_RETRIES` | `2` |
| `IBCP_REAUTH_WAIT` | `15` |
| `IBCP_LOGOUT_ON_COMPETING` | `true`; `off` leaves a competing session alone |
| `IBCP_COMPETING_WAIT` | `5` |
| `IBCP_RECOVERY_LIMIT` | `3` |
| `IBCP_UNRESPONSIVE_LIMIT` | `3` |
| `IBCP_LOGIN_JAR` | `../java/ibcp-login.jar` next to `scripts/` |
| `IBCP_JAVA_BIN` / `IBCP_JAVA_OPTS` | `java` / `-Xmx64m` |

## Rules that break silently

Each one has bitten before; docs/HOW_IT_WORKS.md has the mechanics.

- Never echo `$IB_PASSWORD`, and never pass it through argv or a URL. Probe and
  login bodies are never logged either.
- Every wait in the supervising path is `_sleep <secs>`, never a foreground
  `sleep`, and `_sleep` waits on a pid rather than with a bare `wait`.
- A body-less POST needs `Content-Length: 0`; a POST with a body must not declare
  it, and must not use `-G`.
- Never follow a redirect out of `/sso/Dispatcher`, `/v1/portal/*`, or
  `/v1/api/logout`: that chain ends in a logout for a client that is not a browser.
- The gateway can only load a config file inside `$IBCP_DIR`; a path outside the
  tree, or a symlink to one, dies at startup.
- Read pids with `$(cat file 2>/dev/null)`, never `$(<file 2>/dev/null)`.
- `_info`/`_succeeded`/`_err` are `printf '%b'`, so call sites pass their own
  `\n` and need working terminfo data.
- Keep `$IBCP_ARGS` unquoted: `"$IBCP_EXEC" $IBCP_ARGS`.
- `_maintenance_cycle` writes the state file on every branch, before the wait, so
  a stopped loop goes stale instead of reporting the last good reading forever.
  `scripts/health.sh` reads that file and nothing else: it sources no library (no
  terminal, so no `tput`), repeats the two `IBCP_HEALTH_*` defaults by hand, and
  only ever sees state words, codes, a pid and a session id.
- `_maintenance_cycle` recycles the gateway only by returning 1: a dead pid, an
  exhausted recovery ladder, or `IBCP_UNRESPONSIVE_LIMIT` cycles with no answer at
  all. Anything new that watches the session belongs in `_session.sh`, not in a pid
  check, and recycling a living JVM needs `_kill_ibcp` first or the replacement
  cannot bind `listenPort`.
- Only probe state `NOT_ANSWERING` counts toward that limit. An answered 500/503 or
  401 means the gateway is fine and IB or the session is not, so counting it would
  recycle a healthy JVM straight through an IB outage.
- Revival, then login, then a restart, in that order. A restart destroys the
  upstream session `reauthenticate` needs, and `_ibcp_login_blocked` gates logins
  only: a stopped password never stops a revival, which cannot lock anything.
- Only helper exit 1 is a refusal. Exit 2 is a password IB accepted and exit 3
  means nothing was answered, so neither counts toward `IBCP_LOGIN_MAX_ATTEMPTS`.
  The pacing lives in the supervising shell, so recycling the gateway resets the
  session and not the cooldown or the refusal count.
- A competing session is cleared by `POST /v1/api/logout`, which disconnects
  whoever else holds that login: that is deliberate, so `IBCP_LOGOUT_ON_COMPETING=off`
  turns it off, and a clear that did not work backs off for
  `IBCP_LOGIN_RETRY_INTERVAL` instead of spending another login.
- `auth/status` is the probe; `tickle` only contributes the countdown. Its two
  fields are top level and read with `sed`, which is exactly what
  `iserver.authStatus` is not, so do not move the probe there.
- The published port belongs to socat, not to the gateway, and a dead forward is
  invisible to every session check there is. `_ibcp_check_proxy` runs only on the
  ready branch, where a gateway that answers and a port that does not can only be
  the forward; it restarts the proxy, returns 0 whatever happens, and goes quiet
  after `IBCP_PROXY_LIMIT` failures. Recycling a logged-in gateway to fix a
  forwarding rule would drop a good session to fix a pipe.
