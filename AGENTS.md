# AGENTS.md

Bash-only container entrypoint for the IB Client Portal Gateway (IBCP): it
downloads the gateway, starts it, logs it in, and keeps the session up.

- `scripts/manager.sh` is the only entrypoint. The other `scripts/_*.sh` files
  are sourced libraries; the `_` prefix is the signal, and every file is
  committed mode 755, so the exec bit means nothing. `scripts/health.sh` is the
  one script anything else runs: the container's `HEALTHCHECK`.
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
compose.example.yaml    the run, with the restart policy and why
.gitignore              tmp/ is scratch: a vendored third-party copy plan/ cites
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
- `compose.example.yaml` is the same run with one addition that matters:
  `restart: "no"`. A supervisor restart resets this container's refusal count
  while IB's own counter keeps counting, so an operator, not a restart policy,
  should be the one deciding to try again.
- The one-line answer to "is it logged in?" is
  `docker inspect -f '{{.State.Health.Status}}'`, and `{{json .State.Health}}`
  shows why not. `--start-period=300s` covers the install retries plus a first
  login, so a slow start reads `starting`.

## Keeping the session up

`auth/status` is the sensor and everything else follows from it. Its
`authenticated:true` is not the same as usable: IB also answers `connected:false`
and `competing:true`, either of which means no traffic flows, and a missing flag
reads as false.

| Probe state | What the cycle does |
|---|---|
| `AUTHENTICATED` | ready, and revived early if `tickle` says the token is close to expiring; the revival is measured, and a measured no-op is not asked again |
| `NO_SESSION` | the handshake, unless the login pacing says stop |
| `COMPETING` | log out the client holding the login, then revive |
| any other answer | revive, and log in if that fails |
| `NOT_ANSWERING` | counted; after `IBCP_UNRESPONSIVE_LIMIT` cycles the gateway is recycled |

| Endpoint | For |
|---|---|
| `GET /v1/api/iserver/auth/status` | the sensor; the only verdict the cycle acts on |
| `POST /v1/api/tickle` | keeps the session alive and reports what lifetime is left |
| `POST /v1/portal/iserver/reauthenticate?force=true` | the revival, which spends no password |
| `POST /v1/api/logout` | drops the client that holds a competing login |
| `GET /v1/portal/sso/validate` | read-only expiry, answered even after a logout; written, not called |

Two rules hold the order together. The revival is tried before a restart, because
a restart destroys the upstream session the revival needs. And the revival is
never gated by the login pacing: it carries no password, so it cannot lock an
account, and a container that stopped spending passwords still recovers the
sessions it holds.

The cycle ends the gateway, and lets a fresh one start, on exactly three
conditions: the pid is gone, `IBCP_RECOVERY_LIMIT` recoveries failed, or
`IBCP_UNRESPONSIVE_LIMIT` cycles got no answer at all. The last one is what a pid
check cannot see: a JVM that is alive and serving nothing.

## Environment

- `IB_*` is operator input: `IB_USERNAME`, `IB_PASSWORD`, `IB_LOGINTYPE`,
  `IB_TIMEZONE`. Never defaulted, never logged, read raw where used.
- `IBCP_*` is install paths and internal knobs, each defaulted in
  `scripts/_env.sh`; a new knob gets a default there too.

| Knob | Default | Read by | Added |
|---|---|---|---|
| `IBCP_DIR` | `/home/ibcp` | install, run | |
| `IBCP_DOWNLOAD_URL` | IB's `clientportal.gw.zip` | install | |
| `IBCP_CONF_PATH` | `/tmp/ibcpa.conf.yaml` | run | |
| `IBCP_LISTEN_PORT` | `5001`, the gateway, localhost only | run, socat, session | |
| `IBCP_PORT` | `5000`, the published port; `off` disables the proxy | socat, session | |
| `IBCP_URL` | `http://localhost:$IBCP_LISTEN_PORT` | session | |
| `IBCP_COOKIE_JAR` | `/tmp/ibcpa.cookies.txt` | run | |
| `IBCP_LOGIN_JAR` | `../java/ibcp-login.jar` next to `scripts/` | run | |
| `IBCP_JAVA_BIN` / `IBCP_JAVA_OPTS` | `java` / `-Xmx64m` | run | |
| `IBCP_CURL_TIMEOUT` | `30` | session | |
| `IBCP_LOGIN_POLL_INTERVAL` | `5` | run, session | |
| `IBCP_SESSION_POLL_INTERVAL` | `60` | run, session | |
| `IBCP_STATUS_RETRIES` | `2` | session | 01 |
| `IBCP_REAUTH_WAIT` | `15` | session | 02 |
| `IBCP_RECOVERY_LIMIT` | `3` | session | 03 |
| `IBCP_UNRESPONSIVE_LIMIT` | `3` | session | 04 |
| `IBCP_SESSION_REFRESH_AHEAD` | `120`, must sit inside the lifetime it anticipates; `0` never | session | 05 |
| `IBCP_LOGOUT_ON_COMPETING` | `true`; `off` leaves a competing session alone | run | 06 |
| `IBCP_COMPETING_WAIT` | `5` | session | 06 |
| `IBCP_PROXY_LIMIT` | `3`, proxy restarts before the port is given up on; `0` never | session | 08 |
| `IBCP_LOGIN_RETRY_INTERVAL` | `900`, and where the doubling after a refusal starts | session | 09 |
| `IBCP_LOGIN_RETRY_MAX` | `7200`, the longest one refusal can make the loop wait | session | 09 |
| `IBCP_LOGIN_MAX_ATTEMPTS` | `5`, refusals before automated login stops; `0` never | session | 09 |
| `IBCP_2FA_RETRY_INTERVAL` | `3600`, after a password IB accepted but cannot use yet | session | 09 |
| `IBCP_LOG_TIMESTAMPS` | `true`; `off` drops the time from every message | `_utils.sh` | |
| `IBCP_SESSION_LOG_INTERVAL` | `3600`, how often a ready session's countdown is repeated; `0` never | session | |
| `IBCP_HEALTH_FILE` | `/tmp/ibcpa.state` | session writes, `health.sh` reads | 10 |
| `IBCP_HEALTH_MAX_AGE` | `180`, how stale that file may get | `health.sh` | 10 |

- Intervals, timeouts and waits are safe to tune per environment. Three are
  load-bearing: `IBCP_RECOVERY_LIMIT` and `IBCP_UNRESPONSIVE_LIMIT` count cycles,
  so they are how long a session stays broken and how fast a wedged JVM is
  replaced, and `IBCP_LOGIN_MAX_ATTEMPTS` sits under IB's own lockout counter, so
  raising it trades a lockout for a slower stop.
- `IBCP_SESSION_REFRESH_AHEAD` has to be smaller than the lifetime it anticipates.
  A live gateway runs the SSO token down in about ten minutes, so a fifteen minute
  margin made every ready cycle due: a revival asked every poll, none of them
  moving the countdown, and a log that read like a session in trouble. The default
  is two polls; `_ibcp_refresh_session` measures the ask and retires it if the
  lifetime did not grow.
- `IBCP_HEALTH_MAX_AGE` is three `IBCP_SESSION_POLL_INTERVAL` cycles. Changing one
  without the other makes the healthcheck page over two lost polls.
- The countdown reaches the log on its edges, not every poll: a session the log has
  not named yet, a window inside `IBCP_SESSION_REFRESH_AHEAD`, and one line per
  `IBCP_SESSION_LOG_INTERVAL` on top of those two. The live reading is
  `sso_expires_at` in the state file, so the quiet loses nothing an operator can ask
  about the session; `0` leaves only the two edges.
- A cycle can wait as long as a login cooldown, which is only bearable because
  every wait in that path is `_sleep` and `docker stop` interrupts it. That is the
  one invariant the table cannot carry.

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
  `\n` and need working terminfo data. Each one stamps the message with the time
  and only the first line of it, so a message that wants its continuation lines
  unstamped is one call with `\n` in it, not several calls.
- What a repeating check prints is an edge, not a reading. `_ibcp_report_deadline`
  prints the countdown for a session the log has not named, for a window that fell
  inside the refresh margin, and once per `IBCP_SESSION_LOG_INTERVAL`; a refresh
  prints the measurement it was asked for, and `_ibcp_mark_ready` prints ready once
  per recovery. A per-poll `_info` in a sensor path is how a healthy day reaches
  fourteen hundred lines and the handful that meant something become unreadable.
- The ahead-of-expiry revival is measured against the lifetime it was asked to
  stretch, and a measured no-op is retired for that gateway. Do not retire
  anything else on that evidence: the ladder's revival is the same call on a
  session that has actually dropped, and that one still runs every cycle.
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
- `authenticated:true` alone is not a usable session: IB also answers
  `connected:false` and `competing:true`, and either means no traffic flows. A
  missing flag reads as false, so an answer that omits one is not a pass.
- Transport is classified before the body. A refused connection leaves
  `%{http_code}` at `000` with curl exiting 7 (28 timed out, 52 empty reply), and
  curl leaves the previous poll's body in `$G_RESPONSE`, so reading the body first
  turns a stale answer into a live session.
- `auth/status` is the probe; `tickle` only contributes the countdown. Its two
  fields are top level and read with `sed`, which is exactly what
  `iserver.authStatus` is not, so do not move the probe there.
- The published port belongs to socat, not to the gateway, and a dead forward is
  invisible to every session check there is. `_ibcp_check_proxy` runs only on the
  ready branch, where a gateway that answers and a port that does not can only be
  the forward; it restarts the proxy, returns 0 whatever happens, and goes quiet
  after `IBCP_PROXY_LIMIT` failures. Recycling a logged-in gateway to fix a
  forwarding rule would drop a good session to fix a pipe.
