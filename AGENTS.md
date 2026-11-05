# AGENTS.md

Bash-only container entrypoint for the IB Client Portal (IBCP). Only
`scripts/manager.sh` is an entrypoint; `_env.sh`, `_utils.sh`, `_session.sh`,
`_run_socat.sh`, `_install_ibcp.sh`, and `_run_ibcp.sh` are sourced libraries
(the `_` prefix is the signal; every file is committed mode 755, so the exec bit
means nothing).
The one exception is `java/`, which holds the login helper described under Login
below: an SRP handshake is big integer arithmetic, so it is a compiled jar run
by the same JRE the gateway runs on.

No CI, tests, or dependency manifest lives here; `dockerfile` and `build.sh`
build the image, described under Image below. The IBCP install is
external: `$IBCP_DIR` (default `/home/ibcp`) holds `bin/run.sh`, downloaded at
container start rather than baked in.
The gateway config is rendered at startup by `_generate_ibcp_conf` into
`$IBCP_CONF_PATH` (default `/tmp/ibcpa.conf.yaml`), plus a copy the gateway can
load inside `$IBCP_DIR`, so the bundled `root/conf.ibcpa.yaml` is unused.

## Commands

The only check available (no build/test/lint tooling):

```bash
bash -n scripts/manager.sh
```

Build the image (multi-arch; `docker build -f dockerfile -t ibcpa .` is the
single-arch form):

```bash
./build.sh
```

`java/build.sh` builds `java/ibcp-login.jar` from `java/src/ibcpa/` and needs a
JDK; without one, `ECJ_JAR=/path/to/ecj.jar java/build.sh` compiles with the
Eclipse compiler on a JRE. The jar it writes is pinned to bytecode 1.8, so
running it needs only a JRE. The jar is a build product and is not committed, so
whatever assembles the image has to run this before copying `java/` in.

With a JVM and an extracted tree, the gateway does boot on a dev laptop, which
is the quickest way to exercise login:

```bash
IBCP_DIR=~/clientportal.gw IB_USERNAME=... IB_PASSWORD=... \
  IB_LOGINTYPE="Paper Trading" scripts/manager.sh
```

Everything else assumes the container: `sudo`, plus Debian's
`dpkg-reconfigure`/`/usr/share/zoneinfo` when `IB_TIMEZONE` is set.

## Image

`dockerfile` is two stages on `debian:bookworm-slim` (current Debian LTS). The
first runs `java/build.sh` on a headless JDK to produce the login jar; the
second installs `curl unzip sudo procps socat tzdata ncurses-base ncurses-bin
init-system-helpers ca-certificates`, so the only things that are not Debian
packages are the JRE and this repo.

Java: the gateway ships no JRE and `bin/run.sh` runs `java` from PATH against
classes compiled for 1.8, so the image installs Temurin 8 (checksum-pinned,
unpacked to `/opt/java`, `JAVA_HOME` and PATH set) rather than Debian's JRE 17.
One JRE serves both the gateway and the login helper.

Layout: scripts at `/opt/ibcpa/scripts`, the jar at `/opt/ibcpa/java` (repo
layout kept so `IBCP_LOGIN_JAR` needs no override), `useradd ibcp` uid 2000 in
`sudo` with `NOPASSWD` (the scripts `sudo mkdir`/`chown`/`tee` and the timezone
switch), `WORKDIR /home/ibcp`, and the entrypoint in exec form so the manager is
PID 1 and its traps run on `docker stop`.

Reachability: the gateway binds localhost, so `_run_socat` (started by the
manager before installation) listens on `$IBCP_PORT` (default 5000) on every
interface and forwards to `localhost:$IBCP_LISTEN_PORT`, which keeps the gateway
facing a localhost client. Publish 5000; `IBCP_PORT` set to `off` (or to the
listen port) turns the proxy off, and a host without socat just warns. Port 5000
is taken by AirPlay on macOS, so publish something like `15000:5000` there.

```bash
docker run -d -p 15000:5000 -e TERM=xterm -e IB_TIMEZONE="America/New York" \
  -e IB_USERNAME=... -e IB_PASSWORD=... -e IB_LOGINTYPE="Paper Trading" ibcpa
```

## Login

`IB_USERNAME`, `IB_PASSWORD`, and `IB_LOGINTYPE` are operator-supplied
environment variables (Compose `environment:`): never defaulted, never logged,
read raw where used. `IB_LOGINTYPE` is exactly `Live Trading` or
`Paper Trading` (gateway `login_type` 1/2); blank omits the parameter. Blank
credentials are not fatal, the gateway still starts for a browser login.

`_ibcp_probe` (scripts/_session.sh, called by `_maintenance_cycle`) asks
`GET $IBCP_URL/v1/api/iserver/auth/status`, which answers 401 while the gateway
holds no session and 200 carrying `"authenticated":true` once it holds one, and
reads `connected` and `competing` from that same body: an authenticated gateway
IB has stopped serving traffic for, or that is fighting a competing session, is
not a usable connection. An absent flag counts as false, so a body that never
carried one can only ever read as not ready. Nothing else can tell those two
apart: an authenticated gateway still answers 302 to `/sso/Login?...` for a
client carrying no SSO cookies, and the documented
`/v1/api/online-session/state` is gone (401 unauthenticated, 404 authenticated).

Login is `java/ibcp-login.jar` (`ibcpa.IbcpLogin`), driven by `_login_ibcp`,
which pipes `$IB_USERNAME` and `$IB_PASSWORD` in on stdin and reads the exit
code back: 0 in, 1 refused, 2 second factor, 3 could not tell. It replays what
the gateway's own login page does, in this order:

1. `POST /sso/Authenticator` with `ACTION=INIT&USER&A&RESP_TYPE=JSON&LOGIN_TYPE`,
   where `A = g^a mod N`, and the same `a` has to survive to step 3.
2. `POST /sso/Authenticator` with `ACTION=COMPLETEAUTH&USER&M1&EKX&...`, where
   `M1` is the SRP proof over SHA-1 of hex text and `EKX` is the session key
   RSA/PKCS#1 v1.5 encrypted under the `rsapub` (exponent 3) from step 1. The
   server answer carries `M2`, which has to equal the local proof.
3. Keep the session key digest in the `XYZAB` cookies (path `/sso`). Without
   them the dispatcher answers with the login page and nothing logs in.
4. `POST /sso/Dispatcher` with `loginType`, which is what the gateway logs as
   `Client login succeeds` and then validates on its own.

The redirect the dispatcher hands back is deliberately not followed: it runs out
through the portal and ends in a logout for anything that is not a browser.
The digests are picky, so the arithmetic mirrors `$IBCP_DIR/root/webapps` (the
login bundle) string for string: lowercase hex, `pad()` to multiples of 2 or 8
digits, SHA-1 over the hex characters rather than their values, and the `N`/`g`
the server sent rather than the built-in group. `java/.../IbcpLogin.java --debug`
traces every request, cookie header, and response body to stderr. IB's edge
answers every path under `/v1/api/` with an empty 401 while no session exists,
so a 401 there says nothing about the credentials.

`_ibcp_reauthenticate` (scripts/_session.sh) is the recovery that costs no
credentials: IB keeps the upstream session alive after the gateway logged the
client out, so one body-less
`POST /v1/portal/iserver/reauthenticate?force=true` pulls it back. The call is
accepted before IB considers the session restored, so success is only ever what
the next `_ibcp_probe` says after `$IBCP_REAUTH_WAIT`, and a 401, meaning no
session is left to revive, is the expected answer rather than an error.
`_ibcp_revalidate` (`GET /v1/portal/sso/validate`) is the read-only cousin that
answers even after a logout; its `RESULT` is a status string (`success`), not a
flag, so it is matched by value. Neither has a caller yet: the recovery ladder is
their first, and it has to try them before recycling the JVM, because a restart
is what destroys the session they depend on. Both send no cookies, on the
assumption that the gateway authorises `/v1/portal/*` from the session it holds
itself. `G_SESSION_COOKIE` is that assumption's hook: empty until a live gateway
says otherwise, and if it ever has to carry the digest from step 3 it stays in
the supervising shell's memory and never in a file, since it is a bearer
credential for the gateway.

## Gotchas

- Never echo `$IB_PASSWORD`; report username, status, and body only. It travels
  to the login helper over stdin, never argv (process listing) and never a URL
  (gateway log). A refusal or a `pending2fa` body sets `G_LOGIN_FAILED`, which
  stalls retries for `$IBCP_LOGIN_RETRY_INTERVAL` so attempts cannot lock the
  account, and stays set across a gateway restart on purpose.
- Body-less POSTs need `Content-Length: 0`, otherwise IB's edge answers 411, and
  it must be absent otherwise: declaring it beside a real body makes curl drop
  the body. Same for `-G`, which moves `--data-urlencode` into the URL, so it
  empties a POST body and puts the password in the gateway log.
- Nothing under `/v1/portal/*` is ever followed with `-L`: the answer is a
  redirect into the portal, and that chain ends in a logout for a client that is
  not a browser, which is the same trap the dispatcher's redirect is for the
  login helper. A 2xx or 3xx is the whole signal that the gateway took the call.
- The cookie jar of the login helper is in memory and its cookies are keyed by
  path only: the gateway remaps the upstream `Set-Cookie` lines, and a
  `Domain=.ibkr.com` cookie would otherwise be dropped for a `localhost` client
  along with the session the handshake just opened.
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
- `$(<file 2>/dev/null)` expands to nothing in bash 5.2 even when the file is
  readable, so a pid read that way looks like a failed start. Use
  `$(cat file 2>/dev/null)`.
- A foreground `sleep` holds traps until it returns, so `docker stop` would wait
  out a whole poll interval (up to `$IBCP_LOGIN_RETRY_INTERVAL`). `_sleep`
  backgrounds the sleep and `wait`s for that pid, which is interruptible, and
  every wait in the supervising path uses it. The pid is required: a bare `wait`
  also waits for the gateway, so with the gateway alive no `_sleep` ever returns
  and the maintenance cycle stops after its first line without ever polling.
- `_wait_for_pid` and `repl` are unused scaffolding. `_wait_for_pid` waits for a
  file rather than a pid and breaks on paths with spaces.
- Keep `$IBCP_ARGS` unquoted (`"$IBCP_EXEC" $IBCP_ARGS`) so it word-splits.
- Env names: `IB_*` is runtime input, `IBCP_*` is install paths and internal
  knobs such as `IBCP_URL`, `IBCP_PORT` (the proxied port), timeouts, and poll
  intervals.
- The login helper is found at `$IBCP_LOGIN_JAR`, resolved next to `scripts/`, so
  the image has to build it with `java/build.sh` and ship the jar next to
  `scripts/manager.sh`, with `java` on PATH (override with `IBCP_LOGIN_JAR` /
  `IBCP_JAVA_BIN`). A missing jar is not fatal: the manager says so and stays
  available for a browser login.
