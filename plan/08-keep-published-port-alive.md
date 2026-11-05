# 08. Keep the published port alive

**Done.** `7c89a86`. Where every item stands: [README](README.md).

Rank 8 · P2 · Depends on: 01 (for the gateway-is-healthy signal) · Diff:
`scripts/_session.sh`, `scripts/_run_socat.sh`, `scripts/_env.sh`

## Why here

The gateway binds localhost, and AGENTS.md is explicit that clients reach it only
through socat: `_run_socat` listens on `$IBCP_PORT` on every interface and
forwards to `localhost:$IBCP_LISTEN_PORT`. `_run_socat` is called exactly once,
from `manager.sh:20`, before installation, via `start-stop-daemon`, and is never
looked at again. If socat dies, or the pidfile goes stale, the published port
stops forwarding while everything the cycle checks stays green: the JVM is alive,
`$IBCP_URL` answers, the session is authenticated. From outside the container the
connection is down.

Ranked P2 because it is reachability rather than session, and because a dead
socat is rarer than a dropped session. It is cheap, and the cycle is the only
place that could notice.

## Today

`_run_socat` (scripts/_run_socat.sh:4-35) starts the proxy, polls the pidfile for
2s to log the pid, and returns. It returns 1 when socat is missing or the proxy
did not start, and `manager.sh` ignores that return, which is right: an
unreachable published port must not stop a container that can still be used from
inside the host. Nothing ever re-checks it.

## Target

Two functions in `scripts/_session.sh`, called from the cycle's
`AUTHENTICATED` branch only:

```bash
function _ibcp_public_url {
    # The proxied address, which is what a client outside the container uses.
    echo "http://localhost:$IBCP_PORT"
}


function _ibcp_proxy_ok {
    # Any HTTP answer through the proxy proves the forward works, including the
    # 401 the gateway gives while nothing is logged in. An empty reply or a
    # refused connection is socat not forwarding, not a session problem.
    local _code=''
    _code=$(curl -s --max-time "$IBCP_CURL_TIMEOUT" -o /dev/null \
        -w '%{http_code}' "$(_ibcp_public_url)/v1/api/iserver/auth/status")
    [ -n "$_code" ] && [ "$_code" != 000 ]
}


function _ibcp_check_proxy {
    if [ "$IBCP_PORT" = off ] || [ "$IBCP_PORT" = "$IBCP_LISTEN_PORT" ]; then
        return 0
    fi

    if _ibcp_proxy_ok; then
        G_PROXY_BROKEN=''
        return 0
    fi

    # Only reach for the proxy when the gateway behind it is known good, so a
    # dead JVM is never treated as a proxy problem.
    _err "• $IBCP_URL answers but $(_ibcp_public_url) does not, restarting the proxy ...\n"
    _restart_socat
}
```

`_restart_socat` goes in `_run_socat.sh` next to what it restarts:

```bash
function _restart_socat {
    # start-stop-daemon will not start over a pidfile that still names a live
    # pid, so a stale or lying pidfile is removed first. /var/run is root-owned,
    # hence sudo, like everywhere else in these scripts.
    if [ -f "$SOCAT_PIDFILE" ]; then
        sudo rm -f "$SOCAT_PIDFILE"
    fi
    _run_socat
}
```

Notes:

- The check runs only in the `AUTHENTICATED` branch, which is the only moment the
  gateway is known good. That is what makes "gateway yes, proxy no" a clean
  signal instead of a guess.
- The probe goes through the proxy to the same endpoint the cycle already uses, so
  it needs no new endpoint and no new trust.
- One restart attempt per cycle, with a counter: a proxy that will not stay up
  (port taken by something else, socat missing) must produce one loud `_err` per
  interval, not a `start-stop-daemon` hammer. After `IBCP_PROXY_LIMIT` failures,
  log once at error level that the published port is unavailable and stop trying,
  leaving the container serving from inside the host, which is today's degraded
  behavior.
- Do not make a broken proxy `return 1`. The gateway is healthy and logged in;
  recycling it would drop the session to fix a forwarding rule.
- `curl` here must not use the cookie jar or `-L`: this is a liveness check on a
  path, not a session call.

## New knobs

`scripts/_env.sh`:

```bash
IBCP_PROXY_LIMIT="${IBCP_PROXY_LIMIT:-3}"
```

## Acceptance

In the container, since this is the one item the host harness cannot see:

```bash
# 1. kill socat, expect one restart line and a working port again
docker exec ibcpa sh -c 'sudo kill $(cat /var/run/socat.pid)'
docker logs -f ibcpa | grep -i proxy
docker run --rm curlimages/curl -s -o /dev/null -w '%{http_code}\n' \
  http://HOST:15000/v1/api/iserver/auth/status     # 401 or 200, not 000

# 2. freeze socat instead, so the port accepts and never answers
docker exec ibcpa sh -c 'sudo kill -STOP $(cat /var/run/socat.pid)'
# expect: the cycle notices, restarts, and the session is untouched (no login
# line, no restart of the gateway)

# 3. take the port with something else and expect one loud error per interval,
#    a stable session, and no login storm
```

Also verify the three no-op cases: `IBCP_PORT=off`, `IBCP_PORT` equal to
`IBCP_LISTEN_PORT`, and socat absent from the image (the existing warning path)
all produce no proxy check at all. `bash -n` over `scripts/*.sh`.

## Invariants

Every `_run_socat` path keeps returning non-fatally: a container that cannot
publish a port is still a working gateway for a localhost client. `sudo` is used
the way the other scripts use it, and only for the pidfile. No new service, no
new pidfile, no change to the pid-only supervision story. `_sleep` between proxy
retries stays inside the cycle's existing wait, so `docker stop` stays
immediate. Never print the proxied URL with credentials in it (it has none, but
keep the pattern: path and code only).

## Rollback

Delete the `_ibcp_check_proxy` call from the ladder. `_run_socat` and
`_restart_socat` stay harmless: the latter is only called from that branch.

## Open questions

- Does `start-stop-daemon --start --oknodo --pidfile ... --make-pidfile` reliably
  restart over a pidfile naming a *live but frozen* pid without the `rm -f`? If
  it does, drop the `rm -f` and the sudo. If it does not, the `rm -f` is the
  whole fix, and it should be tested against a live pid rather than an absent
  one.
- Settled by item 10: the cycle keeps checking (the container cannot reach its
  own published port through the host's mapping), and `proxy=` in the state file
  puts the answer in `docker inspect`.
