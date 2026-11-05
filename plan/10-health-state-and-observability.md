# 10. Say what the session is doing, from outside the container

**Done.** `005b9eb`. Where every item stands: [README](README.md).

Rank 10 · P2 · Depends on: 01 · Diff: `scripts/_session.sh`,
`scripts/health.sh` (new), `scripts/_env.sh`, `dockerfile` one line

## Why tenth

None of items 01 through 09 helps an operator who has to answer "is it logged in
right now?" Today the answer comes from reading container logs and looking for the
ready line. The cycle already knows the truth every interval, so this item is
only about publishing it, which is why it ranks below everything that maintains
the connection.

It is also what makes the earlier items tunable in production: cooldown
behavior, wedged-JVM restarts, and refresh timing are all invisible in logs
that scroll, and trivial to read from a state file.

## Target

### The state file

`_write_state_file` in `scripts/_session.sh`, called once at the end of every
cycle iteration, whatever the branch:

```bash
function _write_state_file {
    # Written through a temp file and moved, so a healthcheck running while the
    # cycle writes never reads a half file. Everything here is safe to publish:
    # state words, codes, pids, an account-free session id. Never a cookie, and
    # never anything derived from IB_PASSWORD.
    local _tmp="$IBCP_HEALTH_FILE.tmp"

    {
        printf 'updated=%s\n'    "$(date +%s)"
        printf 'status=%s\n'     "$G_PROBE_STATE"
        printf 'http=%s\n'       "$G_HTTP_CODE"
        printf 'session=%s\n'    "${G_SESSION_ID:-unknown}"
        printf 'sso_expires_at=%s\n' "${G_SSO_EXPIRES_AT:-}"
        printf 'login_refusals=%s\n' "$G_LOGIN_REFUSALS"
        printf 'login_stopped=%s\n'  "$G_LOGIN_FAILED"
        printf 'gateway_pid=%s\n'    "$IBG_PID"
        printf 'proxy=%s\n'      "$G_PROXY_STATE"
    } >"$_tmp" 2>/dev/null && mv -f "$_tmp" "$IBCP_HEALTH_FILE"
}
```

A failure to write must never break the cycle, hence the `&&` with no `else`.

### The checker

`scripts/health.sh`, standalone and sourced by nothing:

```bash
#!/bin/bash
# Docker's HEALTHCHECK runs this with no terminal and no guarantee of TERM, so
# it stays clear of _info and tput, which need working terminfo data.
STATE="${IBCP_HEALTH_FILE:-/tmp/ibcpa.state}"
MAX_AGE="${IBCP_HEALTH_MAX_AGE:-180}"

[ -r "$STATE" ] || { echo "no state file at $STATE"; exit 1; }

status=$(sed -n 's/^status=//p' "$STATE")
updated=$(sed -n 's/^updated=//p' "$STATE")
age=$(( $(date +%s) - ${updated:-0} ))

if [ "$age" -gt "$MAX_AGE" ]; then
    echo "stale: last check ${age}s ago (state $status)"
    exit 1
fi
if [ "$status" != AUTHENTICATED ]; then
    echo "not ready: $status"
    exit 1
fi
echo "ready: $status"
exit 0
```

### The image

```dockerfile
HEALTHCHECK --interval=60s --timeout=5s --start-period=300s --retries=3 \
    CMD /opt/ibcpa/scripts/health.sh
```

`--start-period=300s` because the install path in `manager.sh:24-36` retries the
download up to 10 times with 60s waits, and a first login can take a couple of
intervals. Without it a slow start reports `unhealthy` for a container that is
working correctly.

Notes:

- `health.sh` must be executable and mode-consistent with the rest (`chmod 755`
  in the repo, the image's `chmod a+rx /opt/ibcpa/scripts/*` at `dockerfile:50`
  already covers it).
- Exit 1 is the only non-zero exit worth having; Docker has no "degraded" state,
  and distinguishing "stale" from "not authenticated" belongs in the printed
  line, which `docker inspect` shows.
- `IBCP_HEALTH_MAX_AGE` is 180s, three `IBCP_SESSION_POLL_INTERVAL` cycles, so two
  lost polls do not page anyone.
- Do not write the file inside `$IBCP_DIR`: the gateway only reads files there
  and AGENTS.md already documents how confusing that tree gets. `/tmp` matches
  where the rendered conf and the cookie jar already live.
- Do not put the `XYZAB` session cookie, the response body, or the username in
  the file. `docker inspect` output gets pasted into tickets.

## New knobs

`scripts/_env.sh`:

```bash
IBCP_HEALTH_FILE="${IBCP_HEALTH_FILE:-/tmp/ibcpa.state}"
IBCP_HEALTH_MAX_AGE="${IBCP_HEALTH_MAX_AGE:-180}"
```

Both must be readable by `health.sh` without sourcing `_env.sh`, so it re-reads
them from the environment with the same defaults. Keep the two defaults in sync
and say so in a comment, since a drift here means a container that is fine
reporting unhealthy.

## Acceptance

```bash
docker run -d --name ibcpa -p 15000:5000 -e TERM=xterm \
  -e IB_TIMEZONE="America/New York" -e IB_USERNAME=... -e IB_PASSWORD=... \
  -e IB_LOGINTYPE="Paper Trading" ibcpa

docker inspect -f '{{.State.Health.Status}}' ibcpa      # starting, then healthy
docker inspect -f '{{json .State.Health}}' ibcpa | tail -c 400   # the ready line

# freeze the JVM: unhealthy within about 3 intervals, and the container log
# shows the item 04 restart, after which health returns
docker exec ibcpa sh -c 'kill -STOP $(pgrep -f GatewayStart | head -1)'

# break the state file's freshness without touching the session
docker exec ibcpa sh -c 'kill -STOP 1' 2>/dev/null   # or stop the loop by hand
# expect: "stale: last check Ns ago (state AUTHENTICATED)"

# confirm nothing secret landed in the file or in inspect output
docker exec ibcpa cat /tmp/ibcpa.state
```

Offline, `health.sh` needs no harness at all:

```bash
printf 'status=AUTHENTICATED\nupdated=%s\n' "$(date +%s)" > /tmp/h1
IBCP_HEALTH_FILE=/tmp/h1 scripts/health.sh; echo "rc=$?"          # ready, rc=0
printf 'status=NO_SESSION\nupdated=%s\n' "$(date +%s)" > /tmp/h2
IBCP_HEALTH_FILE=/tmp/h2 scripts/health.sh; echo "rc=$?"          # not ready, 1
printf 'status=AUTHENTICATED\nupdated=1\n' > /tmp/h3
IBCP_HEALTH_FILE=/tmp/h3 scripts/health.sh; echo "rc=$?"          # stale, 1
IBCP_HEALTH_FILE=/tmp/missing scripts/health.sh; echo "rc=$?"     # rc=1
```

The offline cases must pass with `TERM` unset, since that is what a healthcheck
gets. `bash -n` over `scripts/*.sh`.

## Invariants

`health.sh` sources nothing and calls nothing from `_utils.sh`, so it cannot drag
`tput` into a terminal-less context. The cycle must never exit because the state
file could not be written. No secret, body, cookie, or username in the file. The
file is written on every branch, including `NOT_ANSWERING`, or a wedged gateway
freezes a "healthy" reading instead of going stale.

## Rollback

Delete the `HEALTHCHECK` line and the `_write_state_file` call. `health.sh` stays
in the image unused and harmless.

## Open questions

- Should `health.sh` also probe `$IBCP_URL` itself rather than trusting the last
  cycle? Rejected for now: a second prober would race the cycle for the same
  session and double the request rate at IB, and the staleness check already
  catches a loop that stopped. Revisit only if a case appears where the cycle
  reports `AUTHENTICATED` while the gateway does not answer.
- Settled by item 11: nothing restarts the container. `compose.example.yaml` says
  `restart: "no"` for the login-cap reason, and AGENTS.md carries the
  `docker inspect` line as the operator's answer.
