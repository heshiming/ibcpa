# How it works

The mechanics behind [AGENTS.md](../AGENTS.md): what the manager does from
start to stop, how login reaches IB, how the maintenance loop decides whether
the session is usable, and the reasoning behind each rule an agent has to
follow. Function names are the anchors here, not line numbers, since the line
numbers move.

- [Startup](#startup)
- [Files and what each owns](#files-and-what-each-owns)
- [Reachability](#reachability)
- [Install](#install)
- [Config rendering](#config-rendering)
- [Login](#login)
- [Pacing the handshakes](#pacing-the-handshakes)
- [Maintenance and supervision](#maintenance-and-supervision)
- [Session state](#session-state)
- [The recovery ladder](#the-recovery-ladder)
- [Refreshing before the session drops](#refreshing-before-the-session-drops)
- [Clearing a competing session](#clearing-a-competing-session)
- [Recycling a gateway that stopped answering](#recycling-a-gateway-that-stopped-answering)
- [Reporting what the session is doing](#reporting-what-the-session-is-doing)
- [Signals, waits, and shutdown](#signals-waits-and-shutdown)
- [Driving the loop without IB](#driving-the-loop-without-ib)
- [Gotchas, with the reason for each](#gotchas-with-the-reason-for-each)

## Startup

```
manager.sh
  ├── IB_TIMEZONE set? → ln -fs /usr/share/zoneinfo/… + dpkg-reconfigure tzdata
  ├── source _env, _utils, _session, _run_socat, _install_ibcp, _run_ibcp
  ├── _run_socat ................ fails soft: no proxy means localhost only
  ├── _install_ibcp ............. up to 10 trials, 60s apart; gives up and exits
  └── _run_ibcp
        ├── _check_login_args ... missing/odd IB_* → G_LOGIN_DISABLED, not fatal
        ├── _generate_ibcp_conf
        ├── trap INT TERM HUP → _shutdown_ibcp (exit 130)
        ├── trap EXIT         → _cleanup_ibcp
        └── while true: bin/run.sh $IBCP_ARGS &  IBG_PID=$!
                          └── _maintenance_cycle ……… runs until it returns 1
                                                    (pid gone, or ladder out of
                                                    rungs), then state resets
```

Two things are deliberately not fatal at startup: no proxy, and no usable
credentials. In both cases the gateway still starts and a human can log in
through a browser, which is the only path left when IB wants a second factor.

Sources are loaded in one order and every library also sources `_env.sh` and
`_utils.sh` itself, so any file can be read on its own. Function bodies resolve
names at call time, so `_session.sh` may call `_ibcp_request` even though
`_run_ibcp.sh` is sourced after it.

## Files and what each owns

| File | Owns |
|---|---|
| `scripts/manager.sh` | timezone, sourcing, start socat, install retries, hand off to `_run_ibcp` |
| `scripts/_env.sh` | every default in the repo, and `$IBCP_SCRIPT_DIR` used to find the jar |
| `scripts/_utils.sh` | `_info`/`_succeeded`/`_err` and the time stamp on them, `_sleep`, `_kill_process_tree` |
| `scripts/_session.sh` | the status probe, its classification, the credential-free revival, the competing-session logout, the recovery ladder, and the login pacing |
| `scripts/_run_socat.sh` | the published port, started and restarted under `start-stop-daemon` |
| `scripts/_install_ibcp.sh` | download, verify, unpack the gateway |
| `scripts/_run_ibcp.sh` | conf rendering, process start/stop, login, maintenance loop, cleanup |
| `scripts/health.sh` | the container healthcheck: reads the state file, sources nothing |
| `java/…/IbcpLogin.java` | the SRP handshake and everything IB's login page does |
| `java/build.sh` | the jar, pinned to bytecode 1.8 so a JRE is enough |
| `support/` | the host-only harness: fake gateway, scenarios, log assertions |

`_wait_for_pid` and `repl` in `_utils.sh` are unused scaffolding.
`_wait_for_pid` waits for a file rather than a pid and breaks on paths with
spaces, so prefer `$(cat …)` loops like the one in `_run_socat.sh`.

`$IBCP_DIR` is the gateway tree, not this repo. `$HOME_DIR` is a constant, and
`IBCP_EXEC`, `IBCP_ZIP_FN`, `IBCP_CONF_NAME`, `SOCAT_PIDFILE` are plain
assignments: they are not overridable from the environment on purpose.

## Reachability

The gateway binds localhost, and a container has to answer on a published port.
socat bridges the gap without changing what the gateway thinks its client is.

```
   operator / client
          │
          ▼  docker -p 15000:5000
   ┌──────────────────┐   socat TCP-LISTEN:$IBCP_PORT,fork,reuseaddr
   │ container :5000  │──────────┐
   └──────────────────┘          ▼
                        localhost:5001  the gateway, still a localhost client
```

- `_run_socat` runs before installation, so the port is up before the gateway is.
- Started with `sudo start-stop-daemon --background --make-pidfile`, because the
  manager is PID 1 and must not own the proxy as a child.
- `IBCP_PORT=off`, or `IBCP_PORT` equal to `IBCP_LISTEN_PORT`, turns the proxy
  off, which is the right choice when something else publishes the port.
- No socat on the host is a warning, not an error: `$IBCP_URL` still works from
  inside the host.
- The proxy is supervised from the ready branch of the cycle, the only moment the
  gateway behind it is known good: `_ibcp_proxy_ok` asks the gateway's own status
  endpoint *through* the proxy, and any HTTP answer at all (including a 401) is a
  working forward. A missing answer is not.
- `_restart_socat` removes the pidfile first, because `start-stop-daemon` will not
  start over a pidfile that names a pid, and a frozen proxy's pid is exactly that.
- After `IBCP_PROXY_LIMIT` failed restarts the cycle says the published port is
  unavailable and stops trying. That is today's degraded behavior, one loud error
  instead of a restart hammer every interval.
- The pidfile read loops with `cat` because a pid read the other way can come
  back empty (see Gotchas), and waits with `_sleep` because a restart happens
  inside the maintenance loop, where a blocking sleep would hold `docker stop`.

## Install

`_install_ibcp` is idempotent and safe to retry, which is why `manager.sh`
calls it up to ten times:

```
bin/run.sh exists? ── yes → done, nothing else runs
        │ no
        ▼
sudo mkdir -p $IBCP_DIR; chown ibcp:ibcp
        ▼
zip already there? ── yes → reuse it        (a mount or a previous trial)
        │ no
        ▼
curl -kfL $IBCP_DOWNLOAD_URL → $IBCP_DIR/clientportal.gw.zip
        ▼
unzip -tq  ── corrupt → delete the archive, return 1 → next trial re-downloads
        ▼
unzip -oq  ── failure → delete the archive, return 1
        ▼
bin/run.sh exists? ── yes → 0     no → 1
```

Ten trials sixty seconds apart is a network tolerance, not a restart policy:
after the tenth the manager exits rather than start a gateway it cannot find.

Side effect worth knowing: `_install_ibcp` `cd`s into `$IBCP_DIR` and never
restores it. `_run_ibcp` cds there again on every loop, so it does not matter.

## Config rendering

`_generate_ibcp_conf` writes the gateway config from scratch, so the config
files that ship inside the gateway tree are never used, and neither is any
template in this repo.

```
IBCP_CONF_PATH (default /tmp/ibcpa.conf.yaml)
        │
        ├── absolute → used as-is
        └── relative → taken under $IBCP_DIR
        ▼
IBCP_CONF_ABS ──────────────── the file an operator edits and inspects
        │
        │  is it inside $IBCP_DIR?
        │     yes → it is also the gateway's copy
        │     no  → IBCP_GATEWAY_CONF = $IBCP_DIR/root/$IBCP_CONF_NAME
        ▼
IBCP_CONF_ARG = the gateway copy, relative to $IBCP_DIR
        ▼
bin/run.sh forwards "--conf ../$IBCP_CONF_ARG"
```

Why the second copy: `bin/run.sh` turns the argument into `--conf ../ARG`, so
the gateway can only open a real file inside its own tree. A path outside
`$IBCP_DIR`, or a symlink to one, dies at startup with
`IOException: Stream closed`. Both copies always carry identical text.

Both files are compared against the rendered text and rewritten only when
something differs, so a restart of a container with a mounted config does not
touch mtimes. The comparison reads with `$(<file)`, which drops trailing blank
lines: a file differing only in trailing blank lines is considered up to date.
`_write_conf_text` writes directly and falls back to `sudo tee`, because the
target can be owned by root.

Rendered keys: `ip2loc`, `proxyRemoteSsl`, `proxyRemoteHost`, `listenPort`,
`listenSsl`, `ccp`, `svcEnvironment`, `authDelay`, `portalBaseURL`,
`serverOptions`, `cors`, `webApps`, `ips`. Only `listenPort` is derived from an
environment variable.

Whether a config value could keep a session alive instead of the poll loop was
checked against an extracted gateway tree, and the check is worth keeping because
the obvious form of it does not work: the shipped templates indent every key, so
`grep -E '^[a-zA-Z0-9]+:'` finds nothing.

```bash
# keys the shipped templates actually know (every one of them is indented)
grep -hoE '^[[:space:]]*[a-zA-Z0-9]+:' "$IBCP_DIR"/root/conf*.yaml | sort -u
# keys the gateway itself knows, read off the classes it ships
cd "$IBCP_DIR" && unzip -qo dist/ibgroup.web.core.iblink.router.clientportal.gw.jar \
  'ibgroup/web/core/clientportal/gw/*' -d /tmp/gwjar
grep -aoE 'get[A-Z][A-Za-z]+' \
  /tmp/gwjar/ibgroup/web/core/clientportal/gw/Config.class | sort -u
```

The templates know the thirteen keys above plus `sslCert`, `sslPwd`, `deny`,
`allow`, `allowCredentials`, `blockedThreadCheckInterval`, `eventLoopPoolSize`,
`internalBlockingPoolSize`, `maxWorkerExecuteTime`, `workerPoolSize` and `index`,
and not one of them is about session lifetime. `Config` has four getters the
templates never use: `getSsoPing`, `getTickleDelay`, `getTst` and `getTwsBaseURL`.
The first three are read by a `SsoService` that has a `tickleSession` method and
logs `sso tst complete url status={}`, which says the gateway can ping the SSO
session itself. What they default to is not readable without a `javap`, and
nothing renders them, so whether one of them would extend the token's life from
the gateway's side is [an open plan item](../plan/README.md) rather than an
answer, and `_generate_ibcp_conf` is the only place it could belong.

## Login

### What the manager does

`_check_login_args` validates before anything starts: both credentials present,
and `IB_LOGINTYPE` exactly `Live Trading` or `Paper Trading` (gateway
`login_type` 1/2), where blank means "omit the parameter" and anything else is
refused. A failure sets `G_LOGIN_DISABLED` and the gateway still boots.

`_login_ibcp` then runs the helper:

```
printf '%s\n%s\n' "$IB_USERNAME" "$IB_PASSWORD" | java $IBCP_JAVA_OPTS \
    -jar "$IBCP_LOGIN_JAR" --url … --login-type … --timeout …
```

- Credentials on stdin only. In argv they sit in the process listing; in a URL
  they land in the gateway log.
- The helper's combined output is echoed line by line through `_info`, so the
  log shows what IB answered. The helper only ever prints username, status, and
  response bodies.
- A missing jar is reported and sets `G_LOGIN_DISABLED`: browser login stays
  available. That is why the image builds the jar with `java/build.sh` and ships
  it at the path `IBCP_LOGIN_JAR` defaults to (`../java/` next to `scripts/`).

| Exit | Meaning | Counts toward the cap | Wait |
|---|---|---|---|
| 0 | logged in | resets the counters and the cooldown | `IBCP_LOGIN_POLL_INTERVAL`, then re-probe |
| 1 | credentials refused (IB's own `reached_max_login_attempts` arrives here too) | yes | doubling from `IBCP_LOGIN_RETRY_INTERVAL` to `IBCP_LOGIN_RETRY_MAX` |
| 2 | password accepted, second factor wanted | no | fixed `IBCP_2FA_RETRY_INTERVAL`, since retrying cannot supply a factor |
| 3 | could not tell (transport, parsing, missing endpoint) | no | `IBCP_LOGIN_POLL_INTERVAL` × attempts, up to `IBCP_LOGIN_RETRY_INTERVAL` |

Only exit 1 is evidence about the password, so only exit 1 is paced as something
that can lock an account: exit 2 means the password worked, and exit 3 means
nothing at all was answered.

### What the helper does

`ibcpa.IbcpLogin` replays, in order, exactly what the gateway's own login page
does in a browser:

```
 1  GET  /sso/Login?forwardTo=22&RL=1&ip2loc=US
        opens the SSO session the handshake runs in
 2  POST /sso/Authenticator  ACTION=INIT&USER&A&RESP_TYPE=JSON&LOGIN_TYPE
        A = g^a mod N, padded to a multiple of 8 hex digits
        ← N, g, B, s, hash, proto, rsapub, paper
        (a has to survive to step 3; hash must be SHA-1)
 3  POST /sso/Authenticator  ACTION=COMPLETEAUTH&USER&M1&EKX&…
        M1 = SRP proof, SHA-1 over hex text
        EKX = session key, RSA/PKCS#1 v1.5 under rsapub (exponent 3)
        ← M2, which must equal the locally computed proof
 4  store XYZAB, XYZAB_AM.LOGIN, XYZAB_IBG.LOGIN = SHA1(pad(B,2)|pad(K,2))
        Path=/sso, kept in memory
 5  POST /sso/Dispatcher  loginType
        the call the gateway itself logs as "Client login succeeds"
 6  GET /v1/api/iserver/auth/status  up to 10 times, 2s apart
        authenticated:true → exit 0
```

The load-bearing details:

- **The cookies in step 4 are the session.** Without them the dispatcher answers
  with the login page and nothing logs in.
- **The dispatcher's redirect is never followed.** It runs out through the
  portal and ends in a logout for anything that is not a browser.
- **The digests are picky**, so the arithmetic mirrors `$IBCP_DIR/root/webapps`
  (the login bundle) string for string: lowercase hex, `pad()` to multiples of
  2 or 8 digits, SHA-1 over the hex *characters* rather than their byte values,
  and the `N`/`g` the server sent rather than the built-in group. `multiplier`
  depends on the `proto` the server sent.
- A `paper:true` answer with `loginType=1` is refused locally, which is the
  friendliest possible answer for that mistake.
- HTTP 401/403 on the proof is read as "could not tell" (exit 3), not as a bad
  password, because a 401 from IB's edge says nothing about credentials.
- Step 6 exists because the dispatcher's success line is not the gateway's
  verdict; the process is only ready when its own status endpoint agrees.
- `IbcpLogin.java --debug` traces every request, cookie header, and response
  body to stderr. IB's edge answers every path under `/v1/api/` with an empty
  401 while no session exists, so a 401 there is not a credential failure.

## Pacing the handshakes

One question, asked once per cycle: would another handshake be wasted or
harmful? `_ibcp_login_blocked` answers it and is the only writer of
`G_LOGIN_FAILED`, so a cooldown that has run out cannot leave the flag stuck
set. It gates the handshake rung and nothing else.

| Global | Written by | Meaning |
|---|---|---|
| `G_LOGIN_REFUSALS` | `_ibcp_note_refusal`, `_ibcp_note_login_ok` | refusals this container lifetime, bounded by `IBCP_LOGIN_MAX_ATTEMPTS` |
| `G_LOGIN_COOLDOWN_UNTIL` | `_ibcp_note_refusal` | when the next handshake may run, as a deadline, so a long sleep cannot fall behind it |
| `G_LOGIN_ATTEMPTS` | `_login_ibcp` | every attempt, counted only to grow the exit 3 wait |
| `G_LOGIN_DISABLED` | `_check_login_args`, `_login_ibcp` | nothing can log in here at all: no credentials, no helper, an unusable login type |
| `G_LOGIN_COOLDOWN` | `_ibcp_note_refusal` | how long the last refusal asked for, and what gets doubled next time |

- **The cooldown doubles and is capped**, `IBCP_LOGIN_RETRY_INTERVAL` up to
  `IBCP_LOGIN_RETRY_MAX`: a growing pause rather than a hammer, and never
  silence. `IBCP_LOGIN_MAX_ATTEMPTS=0` keeps the doubling and never stops, which
  is what this did before there was a cap.
- **The refusal count belongs to the account, not to the process**, so it
  survives a gateway restart, which is why the reset block in `_run_ibcp` leaves
  the pacing alone. It does not survive a container restart, deliberately: IB's
  own counter only a manual login resets, so the human restarting the container
  is the human who should decide to try again. `compose.example.yaml` says so.
- **A stopped password never stops a revival.** It carries no credential, so it
  cannot lock anything, and a container that got a password wrong once still
  recovers every session it holds. After the cap the ladder keeps running it,
  saying once that a browser login is what resets IB's counter and then going
  quiet.
- **No handshake is ever attempted against a gateway that is not answering.**
  That state has its own branch and cannot reach the ladder, so an attempt that
  could not possibly be accepted never inflates a counter.
- **The wait is asked for after the branch ran,** at the bottom of the loop, so
  the refusal that just happened sets the sleep that follows it rather than
  leaving the loop to notice a minute later.

## Maintenance and supervision

`_maintenance_cycle` is the whole supervisor. It returns 1 in three cases and
`_run_ibcp` starts another gateway each time: the pid is gone, the ladder below is
out of rungs, or the gateway went `IBCP_UNRESPONSIVE_LIMIT` cycles without answering
at all. `_kill_ibcp` precedes the last two, since `_run_ibcp` only ever *starts* a
gateway and a JVM being replaced still holds `listenPort`.

```
        ┌───────────────────────── one cycle ──────────────────────────┐
        │                                                              │
 pid gone? ─ yes → return 1 → _run_ibcp starts another gateway         │
        │ no                                                           │
        ▼                                                              │
 _ibcp_probe  GET /v1/api/iserver/auth/status                          │
        │  _wait unset: a branch that knows better sets it             │
        │                                                              │
        ├── AUTHENTICATED → ready once, read the countdown ────────────┤
        │   ├─ under IBCP_SESSION_REFRESH_AHEAD left → revive, measure  │
        │   ├─ is the published port still forwarding? restart it      │
        │   └─ otherwise wait IBCP_SESSION_POLL_INTERVAL ──────────────┤
        ├── NO_SESSION → report, _login_ibcp unless logins are blocked─┤
        │       wait whatever that login outcome asked for             │
        ├── COMPETING → report, logout unless it is turned off ────────┤
        │   ├─ hold gone → revival, else handshake ────────────────────┤
        │   └─ still held → say so, wait IBCP_LOGIN_RETRY_INTERVAL ────┤
        ├── NOT_ANSWERING → report, count it ──────────────────────────┤
        │   ├─ IBCP_UNRESPONSIVE_LIMIT reached → _kill_ibcp, return 1  │
        │   └─ otherwise wait IBCP_LOGIN_POLL_INTERVAL ────────────────┤
        └── any other state → report, then _ibcp_recover:              │
                │  revival accepted? probe again                       │
                ├─ session back → ready, wait ─────────────────────────┤
                │    IBCP_SESSION_POLL_INTERVAL                        │
                ├─ IBCP_RECOVERY_LIMIT reached → _kill_ibcp, return 1  │
                └─ _login_ibcp unless logins are blocked ──────────────┘
                        wait whatever that login outcome asked for

 _wait still unset → _ibcp_wait_interval: the remaining login cooldown, the
 retry interval while logins are capped, or G_LOGIN_WAIT; then
 _write_state_file publishes this cycle to $IBCP_HEALTH_FILE
```

"Report" is `_ibcp_mark_unusable`: state, HTTP code, curl exit code, never the body.

- **Why the loop is not just a pid check.** A gateway can be alive and useless:
  logged out, `connected:false`, blocked by a competing session, or serving no HTTP
  at all. The first three get a report and a rung; only the last one ends the process.
- **The probe runs even while logins are blocked.** Skipping it used to block
  the credential-free revival too, and meant a browser login by an operator was
  never noticed.
- **The ladder is ordered by cost.** The revival spends no credential and goes
  first; the handshake waits for it to fail; the restart is last because it destroys
  the upstream session the revival needs.
- **A ready session is revived before its token runs out.** `tickle` reports how
  much lifetime the SSO token has left, and under `IBCP_SESSION_REFRESH_AHEAD` of
  it the ready branch spends that revival while the session still works, so the
  drop becomes a scheduled event rather than the next poll's surprise. The ask is
  measured against the lifetime it was meant to stretch, and a revival that left
  it where it was is not asked again. No countdown, no action: see
  [Refreshing before the session drops](#refreshing-before-the-session-drops).
- **One wait per cycle, read in one place.** A branch that knows what the next
  poll is for sets `_wait`; the rest get it from `_ibcp_wait_interval` at the
  bottom of the loop, after the branch ran, so a refusal's cooldown applies to
  the cycle that earned it. That function alone reads the pacing: a cooldown
  still running, the retry interval while logins are capped, otherwise
  `G_LOGIN_WAIT` (a healthy session `IBCP_SESSION_POLL_INTERVAL`, an accepted
  login `IBCP_LOGIN_POLL_INTERVAL`). `NOT_ANSWERING` takes the short one even
  with logins blocked, so the unresponsive counter keeps a predictable clock: three
  cycles at `IBCP_LOGIN_POLL_INTERVAL` is 15s of no answers, and the same three at
  `IBCP_SESSION_POLL_INTERVAL` is 3 minutes.
- **The published port is checked on the ready branch only.** It is the one
  moment the gateway behind the proxy is known good, which is the difference
  between "socat stopped forwarding" and "nothing is answering yet". A broken
  forward is never a reason to recycle a logged-in session: `_ibcp_check_proxy`
  restarts the proxy, returns 0 whatever happens, and goes quiet after
  `IBCP_PROXY_LIMIT` failures. See [Reachability](#reachability).
- **`G_READY_REPORTED` makes "gateway is ready" an edge:** one line per recovery,
  none during a healthy hour.
- **The counters count one gateway, not one container.** Both reset when a session
  is confirmed working and again when `_run_ibcp` starts a replacement, so a slow
  start on a cold container cannot accumulate across restarts. `G_UNANSWERING` is
  kept apart from `G_RECOVERY_ATTEMPTS` so a wedged JVM reads differently from an IB
  refusal, and only the unresponsive one can fire on a gateway that never answered.
- **The body of a probe is never logged.** It carries `userInfo` and the session id.

### The probe

`_ibcp_probe` is the only sensor, and `_ibcp_classify` turns one response into
exactly one code. `GET /v1/api/iserver/auth/status` is the endpoint to trust:
401 while the gateway holds no session, 200 carrying `authenticated`,
`connected`, and `competing` once it holds one. Nothing else can tell those two
apart: an authenticated gateway still answers 302 to `/sso/Login?...` for a
client that carries no SSO cookies, which is exactly what a fresh poll looks
like, and the documented `/v1/api/online-session/state` is gone (401
unauthenticated, 404 authenticated).

| Code | State | Means |
|---|---|---|
| 0 | `AUTHENTICATED` | usable: authenticated, connected, no competing session |
| 1 | `NOT_AUTHENTICATED` | 200 without `authenticated:true`: a session IB no longer considers usable |
| 2 | `COMPETING` | another client holds the session, so nothing this container sends gets through |
| 3 | `NOT_CONNECTED` | authenticated upstream but not connected: already dead to traffic |
| 4 | `NO_SESSION` | HTTP 401: nothing to log in over, and nothing to revive |
| 5 | `EDGE_ERROR` | 500/502/503 from IB's edge: the upstream session is gone |
| 6 | `NOT_ANSWERING` | curl itself failed, or no complete response (refused, timeout, empty reply) |
| 7 | `UNEXPECTED` | any other HTTP code |

Ordering in `_ibcp_classify` is load-bearing, transport first, then session,
then IB's flags: curl leaves the body of the last successful poll in
`$G_RESPONSE` when a later connection is refused, so a stale body would
otherwise be read back as a live session.

A missing flag counts as false, so a body that never carried one can only ever
read as not ready. `_ibcp_probe` retries the request `IBCP_STATUS_RETRIES`
times, a second apart, before reporting `NOT_ANSWERING`, so the worst case is
two `IBCP_CURL_TIMEOUT` windows, which stays inside
`IBCP_SESSION_POLL_INTERVAL`.

`_ibcp_request` (the shared curl wrapper) follows redirects for `/v1/api/*`,
carries the cookie jar, writes the body to `$G_RESPONSE`, and prints only the
HTTP code. It adds `Content-Length: 0` to non-GET calls, and `-G` only when
query parameters were passed, because `-G` on a POST would move the parameters
into the URL and empty the body.

## Session state

| Global | Set by | Meaning |
|---|---|---|
| `IBG_PID` | `_run_ibcp` | the gateway's pid; the only thing supervision checks for liveness |
| `G_RESPONSE` | `_run_ibcp` (a `mktemp` file) | where every curl writes its body, so bodies stay out of the log and out of argv |
| `G_READY_REPORTED` | `_ibcp_mark_ready`, `_ibcp_mark_not_ready` | "ready" was logged for this session, so the line is an edge and not a status |
| `G_RECOVERY_ATTEMPTS` | `_ibcp_recover`, `_ibcp_mark_ready` | failed rungs spent on this gateway, bounded by `IBCP_RECOVERY_LIMIT` |
| `G_UNANSWERING` | `_ibcp_note_unanswering`, `_ibcp_mark_ready`, `_run_ibcp` | consecutive cycles with no answer at all, bounded by `IBCP_UNRESPONSIVE_LIMIT` |
| `G_LOGIN_DISABLED` | `_check_login_args`, `_login_ibcp` | no handshake is possible here: no credentials, no jar, or a bad `IB_LOGINTYPE` |
| `G_LOGIN_FAILED` | `_ibcp_login_blocked` | the last answer to "would a handshake be wasted or harmful?", read by log lines and the state file |
| `G_LOGIN_WAIT` | the `_ibcp_note_*` functions, the `COMPETING` branch | how long the last login outcome or a failed clear asked the loop to wait |
| `G_LOGIN_REFUSALS`, `G_LOGIN_ATTEMPTS`, `G_LOGIN_COOLDOWN*` | see [Pacing the handshakes](#pacing-the-handshakes) | the refusal counter, the attempt counter, and the cooldown deadline |
| `G_HTTP_CODE`, `G_PROBE_RC`, `G_PROBE_CODE`, `G_PROBE_STATE` | `_ibcp_probe` | the last probe, human-readable and machine-readable twins |
| `G_SESSION_COOKIE` | nothing yet | see below |
| `G_SSO_EXPIRES_AT` | `_ibcp_session_deadline`, `_run_ibcp` | when the SSO token runs out, as a deadline on this clock; empty means the gateway does not say |
| `G_SESSION_ID` | `_ibcp_session_deadline`, `_run_ibcp` | the session that countdown belongs to, for the log line |
| `G_LOGGED_SESSION_ID`, `G_LOGGED_DEADLINE_AT`, `G_LOGGED_LOW` | `_ibcp_report_deadline`, `_ibcp_mark_not_ready` | what the countdown line already said, so a repeat is recognisable as one and the line stays an edge; see [What the log gets](#what-the-log-gets) |
| `G_PROXY_STATE`, `G_PROXY_FAILURES` | `_ibcp_check_proxy` | whether the published port is forwarding (`unknown`/`off`/`ok`/`restarting`/`unavailable`), and how many restarts it took to get there; both survive a gateway restart, because the forward is not the gateway's |

## The recovery ladder

`_ibcp_recover` in `_session.sh` connects the sensor to the actuators: one rung per
cycle, cheapest first. It never sleeps and never touches a process, so the loop owns
waiting and `_run_ibcp` owns the gateway. It answers "the session came back", "keep
the usual wait", or "the rungs are gone, recycle the gateway".

| Rung | Cost | Function | What it risks |
|---|---|---|---|
| revival | one body-less POST | `_ibcp_reauthenticate` | nothing: no credential, no lockout |
| handshake | a password | `_login_ibcp` | the account, if repeated |
| restart | the upstream session | `_kill_ibcp` then `return 1` | the revival, for this drop-off |

`_ibcp_login_blocked` gates the handshake and nothing else, so a container sitting on a
bad password still recovers the sessions it holds. The restart comes only after the
revival failed `IBCP_RECOVERY_LIMIT` times, and that counter counts one gateway, so
a restart cannot farm attempts against a session that is already gone.

`NO_SESSION` is not a rung: IB's 401 says there is nothing to revive, so it goes
straight to the handshake. `COMPETING` is not one either: no rung clears another
client's hold, so that state has an actuator of its own rather than a rung. See
[Clearing a competing session](#clearing-a-competing-session).

The two portal calls behind the rungs, one still uncalled:

| Function | Call | What it answers |
|---|---|---|
| `_ibcp_revalidate` | `GET /v1/portal/sso/validate` | read-only, answers even after a logout; `RESULT` is a status *string* (`success`), so `_ibcp_json_positive` matches by value. Still uncalled: `plan/05` read the expiry from `tickle` instead |
| `_ibcp_reauthenticate` | `POST /v1/portal/iserver/reauthenticate?force=true` | rung one: IB keeps the upstream session alive after the gateway logged the client out |

Rules for anyone adding a rung:

- Both go through `_ibcp_portal_request`, which never follows redirects and never
  uses the cookie jar: the answer is a redirect into the portal, and that chain ends
  in a logout for a client that is not a browser. A 2xx or 3xx is the whole signal.
  `_ibcp_logout` is an api path and uses the same wrapper for the same reason.
- `reauthenticate` is accepted *before* IB restores the session, so success is only
  ever what `_ibcp_probe` says after `$IBCP_REAUTH_WAIT`. It has to be tried before
  recycling the JVM, which is what destroys the session it depends on.
- A 401 from `reauthenticate` is the expected answer when nothing is left to revive,
  so it is logged as information rather than as a failure.
- A rung that spends a credential goes behind `_ibcp_login_blocked`; one that spends
  nothing must not, or the container goes passive over something that cannot lock an
  account.
- `_ibcp_portal_request` sends no cookies today, on the assumption that the gateway
  authorises `/v1/portal/*` from the session it holds itself. `G_SESSION_COOKIE` is
  the hook for that assumption: empty until a live gateway answers 401, and if it
  ever carries the digest from step 4 of the handshake it stays in the shell's memory
  and never in a file, because it is a bearer credential. A restart clears it.

## Refreshing before the session drops

The ladder repairs a session that is already broken. `_ibcp_session_deadline` is
what makes the break predictable instead: `POST /v1/api/tickle` answers with
`ssoExpires`, how much lifetime the SSO token still has, and the ready branch
turns that into a deadline on its own clock. Under `IBCP_SESSION_REFRESH_AHEAD`
seconds of lifetime left, `_ibcp_refresh_session` spends `_ibcp_reauthenticate`
on a session that still works, which is the same call rung one uses and costs the
same nothing. It then reads the lifetime again and compares, because a call that
does not extend anything is not a refresh, and an ask that is not a refresh does
not get repeated every poll.

| Field | Where it sits in the body | Read by | Why |
|---|---|---|---|
| `ssoExpires` | top level | `_ibcp_session_deadline` | the deadline, and flat, so `sed` is enough |
| `session` | top level | `_ibcp_session_deadline` | the log line, so a countdown is attributable |
| `iserver.authStatus` | nested | `_ibcp_probe`, from `auth/status` | the flags, which cannot be read this way |

- **`auth/status` stays the sensor.** One endpoint keeps `_ibcp_classify` down to
  one code per cycle, and `tickle` cannot answer the flags with a flat read. It
  contributes the countdown and nothing else.
- **No countdown is a normal gateway, not a broken one.** `ssoExpires` absent, a
  `tickle` that 401s or 5xxs, a curl that reaches nothing: all leave the deadline
  empty and the cycle waits like it did before this existed, so the ladder still
  discovers the drop. Nothing else reads the two globals.
- **`ssoExpires` is a duration, and it counts down between reads.** The `tickle`
  body IBind, IB's sibling web client, recorded from a live gateway carries a
  six-figure value where an epoch in milliseconds would have eleven digits, so the
  deadline is `now + ssoExpires`. A live paper account settled the rest: the value
  falls by exactly the seconds since the last read, the whole lifetime is about ten
  minutes, and at the end of a window it re-anchors to a fresh one on its own.
  Which is what the margin is for, and why it is small: a margin wider than the
  whole countdown makes every ready cycle due.
- **`reauthenticate` does not reset it, on the gateway that was measured.** The
  revival was accepted every cycle for an hour and the lifetime moved exactly as
  if it had been skipped. That is why the ask is measured rather than trusted, and
  why the measurement reads the lifetime again in the same cycle instead of the
  next one: a window re-anchoring at its own deadline ten minutes later must not be
  credited to a call made now. A real extension returns a lifetime far larger than
  the one it was asked for, which no clock drift explains away.
- **A measured no-op is retired, not retried.** `_ibcp_refresh_session` sets
  `G_REFRESH_INEFFECTIVE`, says so once, and `_ibcp_refresh_due` is false for the
  rest of that gateway, so a working session's steady-state log is a countdown at its
  edges and nothing else. The verdict is thrown away when `_run_ibcp` starts a
  replacement, which is a new session to measure. `refresh` in the state file
  carries the verdict where an operator can read it, and the ladder's revival is
  untouched: same call, different session, one that has actually dropped.
- **`tickle` goes through `_ibcp_request` with no extra arguments**, which is what
  gives a body-less POST its `Content-Length: 0` without `-G`, and the cookie jar
  is what makes it answer 200 instead of 401. It is only ever called on a cycle
  whose probe just said `AUTHENTICATED`.
- **The wait stays interruptible.** The refresh ends in
  `_ibcp_reauthenticate`'s `_sleep "$IBCP_REAUTH_WAIT"`, so a `docker stop`
  arriving mid-refresh still lands at once.
- **A failed refresh is not reported as one.** The next probe reports the real
  state and the ladder takes over from there, which is why the branch ignores the
  return value: the alternative is two places describing one session.
- **Only the countdown and the session id are ever logged.** The body also carries
  account and server info. A session id is safe where a cookie value is not.

## Clearing a competing session

`COMPETING` is the one state where the gateway is healthy, IB answers, and the
connection is still useless: another client holds the login, `authenticated` says
true, and nothing this container sends gets through. Re-logging in does not help,
because the handshake is answered by the account that is already held. So the branch
has its own actuator, `_ibcp_clear_competing`, and it is the only place that ends
another client's hold.

| Step | Call | What it decides |
|---|---|---|
| logout | `POST /v1/api/logout` | nothing on its own: the body is `{"status":true}`, so `_ibcp_json_true` reads the flag rather than comparing the body |
| wait, probe | `_sleep "$IBCP_COMPETING_WAIT"`, `_ibcp_probe` | everything: the branch succeeds on `G_PROBE_STATE` no longer `COMPETING` |
| revival, else handshake | `_ibcp_reauthenticate \|\| _login_ibcp` | the usual ordering, cheapest first, on a session the logout left behind |

- **The logout is the deliberate half.** It keeps the SSO session and drops the
  client, which is what makes a fresh handshake accepted at all, and it disconnects
  whoever else is logged in with these credentials: a second gateway, a second
  terminal, or an operator's own session. Hence `IBCP_LOGOUT_ON_COMPETING=off`, and
  hence the `_err` lines say what was done and to whom rather than reporting a retry.
- **The back-off is the important half.** A hold that survives a logout means
  something else is keeping the login, which is an operator problem and not a retry
  problem. The branch sets `G_LOGIN_WAIT` to `IBCP_LOGIN_RETRY_INTERVAL` and stops,
  instead of looping login after login over a state no login can change. That loop is
  what costs the account.
- **The back-off starts in the cycle that decided it.** The branch sets `_wait` as
  well as `G_LOGIN_WAIT`, so nothing shorter can win the cycle that just logged the
  other client out.
- **The probe is the verdict, not the logout's answer.** The call is answered before
  the competing hold is gone, and a gateway that refuses the call can still have
  dropped the client. So neither the HTTP code nor the status flag ends the branch,
  and both are still reported, because a 401 here is the open question about whether
  `logout` needs the session cookie.
- **A competing session is not a refused password.** The branch never touches the
  login pacing, so a hold that clears can log in on the same cycle, and it spends
  neither `G_RECOVERY_ATTEMPTS` nor `G_UNANSWERING`: this state gets an actuator, not
  a rung against a limit.

## Recycling a gateway that stopped answering

`_ibcp_note_unanswering` is the other actuator, and the only one that ends a process
without the session being at fault. A living JVM that stopped serving HTTP is
indistinguishable from one that is still starting, so the bound is what tells them
apart: `NOT_ANSWERING` once is a start in progress, `NOT_ANSWERING` for
`IBCP_UNRESPONSIVE_LIMIT` cycles is a JVM to replace.

| Probe state | Gateway | Counts toward | Outcome |
|---|---|---|---|
| `NOT_ANSWERING` | not serving HTTP | `G_UNANSWERING` | restart after the limit |
| `EDGE_ERROR` | answering, IB is not | `G_RECOVERY_ATTEMPTS` | the ladder, never a restart |
| `NO_SESSION` | answering, logged out | neither | login pacing |
| `COMPETING` | answering, blocked | neither | the logout, then revival or handshake |

- **The limit is in cycles, not seconds.** One knob stays right at either poll
  interval, and the arithmetic cannot disagree with itself about which interval
  applies.
- **An IB outage never recycles the gateway.** 500 and 503 mean the gateway answered,
  which is all liveness asks, so counting them would restart a healthy JVM through an
  outage and destroy the session on the far side of that restart. "Not answering" and
  "IB refused" are deliberately different log lines.
- **The kill before the return is not optional.** `_run_ibcp` only ever starts a
  gateway, which is right after a dead pid and wrong after a wedge: the old JVM holds
  `listenPort`, so the replacement fails to bind and the loop spins. `_kill_ibcp` is
  reused for its TERM, 10s grace, KILL sequence and for clearing `IBG_PID`, which is
  what stops `_cleanup_ibcp` killing twice on exit.
- **A frozen JVM is killed, not thawed.** No supported IB state looks like a
  `SIGSTOP`ed process, and `_kill_ibcp` already has a KILL fallback for a JVM that
  ignores TERM.
- **Nothing caps the recycles.** A JVM that wedges every ten minutes restarts
  forever, visible only as the same line repeating. Item 09 put a cap on logins and
  not here on purpose: every login attempt spends the account, a recycle spends a
  session that is already gone.

## Reporting what the session is doing

The cycle knows the truth every interval, so an operator asking "is it logged in
right now?" gets a file rather than a log search. `_write_state_file` runs at the
bottom of every branch, before the wait, writing `status`, `http`, `session`,
`sso_expires_at`, `login_refusals`, `login_stopped`, `gateway_pid`, `proxy`,
`refresh` and an `updated` epoch to `$IBCP_HEALTH_FILE.tmp` and moving it into
place, so a reader never sees a half file. A write that fails is ignored: the
cycle's job is the session, not the report.

- **Freshness before state.** `scripts/health.sh` fails on a file older than
  `IBCP_HEALTH_MAX_AGE` (three session polls) before it looks at `status`, because
  a loop that stopped is not a healthy container however good its last reading.
  Exit 1 is the only non-zero exit; the reason is the printed line, which
  `docker inspect` shows.
- **It never probes IB.** A second prober would race the cycle for the same
  session and double the request rate.
- **The dockerfile's `--start-period=300s`** covers the install retries in
  `manager.sh` plus a first login, so a slow start reports `starting`.
- **Nothing secret.** State words, codes, a pid and IB's own session id: no
  cookie, no body, no username, nothing derived from `$IB_PASSWORD`, because
  `docker inspect` output ends up in tickets.

### What the log gets

The log carries edges, not readings, because a ready session has one fact and an
interval per minute to repeat it in. `_ibcp_mark_ready` reports readiness once per
recovery, `_ibcp_check_proxy` reports the published port when what it is doing
changes, and `_ibcp_report_deadline` reports the countdown when it names a session
the log has not seen, when the window falls inside `IBCP_SESSION_REFRESH_AHEAD`, and
once per `IBCP_SESSION_LOG_INTERVAL` besides. A refresh reports its own measurement,
since that is the one moment the number answers a question that was asked. What the
session thinks it is right now, as opposed to what changed, is `sso_expires_at` and
`session` in the state file: a file is read, a log is scrolled.

- **The countdown used to be one line per poll.** Over a live paper account that was
  sixty lines an hour of one window read a minute poorer, and it buried the four
  lines in a day that meant something. The `G_LOGGED_*` globals are what make a
  reading recognisable as a repeat rather than as news.
- **A session that came back is named again.** `_ibcp_mark_not_ready` clears
  `G_LOGGED_SESSION_ID` the way it clears `G_READY_REPORTED`, so the countdown
  rejoins the log after a drop even when IB kept the same session id.

## Signals, waits, and shutdown

```
docker stop → SIGTERM to PID 1 (manager.sh)
                 │
                 ▼
        _shutdown_ibcp → _cleanup_ibcp
                 │   trap - INT TERM HUP EXIT   (no re-entry)
                 │   _kill_ibcp: TERM the whole tree, up to 10s, then KILL
                 │   rm -f $G_RESPONSE
                 ▼
              exit 130
```

- `_kill_process_tree` recurses through `pgrep -P` first: `bin/run.sh` is a
  shell wrapping the JVM, and killing the shell would orphan the gateway holding
  `listenPort`.
- `_ibcp_is_running` treats a zombie as gone, since a reaped-later child would
  otherwise look alive.
- Every wait in the supervising path is `_sleep`, never a foreground `sleep`. A
  foreground sleep holds traps until it returns, so `docker stop` would wait out
  a whole poll interval, up to `IBCP_LOGIN_RETRY_INTERVAL`. `_sleep` backgrounds
  a 1-second sleep and `wait`s for *that* pid, which is interruptible.
  The pid is required: a bare `wait` also waits for the gateway, so with the
  gateway alive no `_sleep` would ever return and the maintenance cycle would
  stop after its first line without ever polling.
- `_kill_ibcp` uses a plain `sleep`: it is a shutdown path, where holding a trap
  for ten seconds is fine. The pidfile wait in `_run_socat.sh` is `_sleep`, since
  a proxy restart runs inside the loop.

## Driving the loop without IB

IB's edge will not drop a session on demand, and driving it live burns real
login attempts and waits on real token lifetimes, so the transitions are driven
against stubs instead. `support/run_case.sh NAME [SECONDS]` starts
`support/fake_gateway.py` (stdlib `http.server`, the five endpoints the loop
calls plus a control API), runs `support/drive.sh`, waits, kills both, and
checks the log against `cases/NAME.expected`.

| Piece | Stands in for | What stays real |
|---|---|---|
| `fake_gateway.py` | the gateway's HTTP face | the loop's own `curl`, timeouts, and codes |
| `bin/run.sh` (a `sleep` loop, built in `$TMPDIR`) | the gateway process | `_ibcp_is_running`, `_kill_ibcp`, the recycle |
| `fake_login.sh` | `java -jar ibcp-login.jar` | stdin credentials, exit codes 0/1/2/3 |
| `drive.sh` | `manager.sh` | everything in `_run_ibcp` and the loop |

- **`drive.sh` sources the libraries instead of running `manager.sh`**, which
  keeps the timezone `sudo`, the proxy, and the download out of the case. It
  sets `IBCP_PORT=off`, so no proxy is needed.
- **A scenario is a timeline of polls, not a clock.** `steps` advance one per
  `auth/status` call and the last one lasts forever; `hang`, `close`, and `code`
  make a gateway that never replies, drops the connection, or answers 500/503.
  `rules` answer one endpoint and rewrite what the others answer, which is how a
  revival or a logout can have a consequence.
- **Cases are quick because the intervals are small, never because a wait was
  removed.** `drive.sh` sets every `IBCP_*_INTERVAL` to a second or two and
  every wait stays `_sleep`, so `docker stop` behavior is the same as in the
  container.
- **Every case asserts the password never reached the log**, because that is the
  rule that is easiest to regress: `must-not: not-a-real-password`.
- **`state:` asserts on the published file** rather than the log, which is what
  the healthcheck actually reads: `happy` wants `status=AUTHENTICATED`,
  `login-lockout-cap` wants `login_stopped=true`.
- **Nothing here reaches the image.** `dockerfile` copies `scripts/` and the jar
  only, `python3` is deliberately not installed in it, and no case writes inside
  the repo, so `git status` stays clean after a run.
- **What the stubs cannot show:** whether IB accepts the digests the real helper
  produces, whether `ssoExpires` means what it is assumed to, a genuinely frozen
  JVM (`SIGSTOP` against a live gateway is that check), and anything about
  socat's forwarding, since the fake never sees the proxy.

## Gotchas, with the reason for each

- **Never echo `$IB_PASSWORD`.** Report username, status, and body only. It
  travels to the login helper over stdin, never argv (process listing) and
  never a URL (gateway log). The same rule is why probe bodies are never
  logged: they carry `userInfo` and the session id.
- **Body-less POSTs need `Content-Length: 0`**, or IB's edge answers 411 Length
  Required. It must be *absent* otherwise: declaring it beside a real body makes
  curl drop the body. Same trap with `-G`, which moves `--data-urlencode` into
  the URL, so it empties a POST body and puts the password in the gateway log.
- **Nothing that answers with a redirect into the portal is ever followed** with
  `-L`: `/v1/portal/*`, the dispatcher's redirect, and logout. That chain ends
  in a logout for a client that is not a browser.
- **The login helper keeps its cookie jar in memory and keys cookies by path
  only.** The gateway remaps upstream `Set-Cookie` lines, and a
  `Domain=.ibkr.com` cookie would otherwise be dropped for a `localhost` client
  along with the session the handshake just opened. For the same reason
  `_ibcp_portal_request` sends an explicit `Cookie:` header instead of using
  `IBCP_COOKIE_JAR`.
- **The gateway only loads a real config file inside `$IBCP_DIR`.** See
  [Config rendering](#config-rendering).
- **A pid check proves nothing about HTTP**, so a wedged but living JVM looks
  healthy. `G_UNANSWERING` is what bounds it; see
  [Recycling a gateway that stopped answering](#recycling-a-gateway-that-stopped-answering).
- **`_info`/`_succeeded`/`_err` are `printf '%b'`**, so call sites pass their own
  `\n`, every escape is interpreted, and working `tput`/terminfo data is needed,
  which is why the container sets `TERM=xterm`.
- **Every message carries the time it was written**, stamped by `_log_stamp` on
  its first line only: continuation lines belong to the line above them, and the
  rules the startup banners draw are decoration rather than news. The gateway
  writes to the same stream with no time on its lines and docker stamps only what
  it is asked to, so an unstamped line cannot be placed next to a stamped one.
  `IBCP_LOG_TIMESTAMPS=off` removes it; `health.sh` never sees any of this, since
  it sources nothing.
- **`$(<file 2>/dev/null)` expands to nothing in bash 5.2** even when the file is
  readable, so a pid read that way looks like a failed start. Use
  `$(cat file 2>/dev/null)`.
- **Keep `$IBCP_ARGS` unquoted** (`"$IBCP_EXEC" $IBCP_ARGS`) so it word-splits
  into the arguments `run.sh` expects.
- **Env names are a convention**: `IB_*` is runtime input from the operator,
  `IBCP_*` is install paths and internal knobs such as `IBCP_URL`, `IBCP_PORT`
  (the proxied port), timeouts, and poll intervals. Every new knob gets a default
  in `_env.sh`.
- **`_wait_for_pid` and `repl` are unused scaffolding**, and `_wait_for_pid` does
  not do what its name says.
