# 03. One recovery ladder, cheapest first

**Done.** `38bfffd`. Where every item stands: [README](README.md).

Rank 3 · P0 · Depends on: 01, 02 · Diff: `scripts/_session.sh`,
`scripts/_run_ibcp.sh` (`_maintenance_cycle` rewritten, `_login_ibcp` unchanged)

## Why third

Items 01 and 02 add a sensor and an actuator. This is the policy that connects
them, and it is the piece that decides how long the connection stays broken and
how many credentials each break costs. Today the policy is one line: if the flag
is not true, run the full handshake. There is no ordering, no bound, and no
distinction between "IB's upstream is having a moment" and "we have no session".

## Today

`_maintenance_cycle` (scripts/_run_ibcp.sh:177-214) wraps the probe in
`if [ "$G_LOGIN_FAILED" != true ]`, so once a login is refused the cycle stops
probing at all and only waits. The recovery is always `_login_ibcp`. The sleep
choice at scripts/_run_ibcp.sh:205-211 is three branches that duplicate what the
probe already knows.

Two consequences worth naming:

- A refused login blocks the credential-free revival too, even though the
  revival cannot lock the account. After one refusal the container goes passive
  for 15 minutes at a time even when a single POST would have brought the session
  back.
- 500 and 503 from IB's edge fall into "gateway is not answering at ... yet",
  while IBeam treats them as "the upstream session is gone, reauthenticate"
  (`tmp/ibeam/ibeam/src/handlers/http_handler.py:164-172`).

## Target policy

Per cycle, in this order, one attempt per cycle:

| Probe state | Action |
|-----------|--------|
| `AUTHENTICATED` | report ready once, clear both counters, item 05's expiry check, sleep `IBCP_SESSION_POLL_INTERVAL` |
| `NOT_AUTHENTICATED`, `NOT_CONNECTED`, `EDGE_ERROR`, `UNEXPECTED` | `_ibcp_reauthenticate`, then re-probe; on success report ready; on failure count one recovery attempt and, if logins are not blocked, `_login_ibcp` |
| `COMPETING` | item 06 (logout, then the login path) |
| `NO_SESSION` | `_login_ibcp`, unless `G_LOGIN_FAILED` is set, in which case say so and wait the retry interval |
| `NOT_ANSWERING` | item 04's counter, then sleep `IBCP_LOGIN_POLL_INTERVAL` |

Two rules that shape the whole function:

- **Revival is always allowed.** `G_LOGIN_FAILED` gates logins, never
  `_ibcp_reauthenticate`. That is the behavioral change that keeps a container
  with a bad password guess still recovering sessions it already holds.
- **Revival before recycle, never after.** A restart destroys the upstream
  session, so the cheap path is gone; the ladder must exhaust it before
  `return 1`.

## Shape

```bash
G_READY_REPORTED=''
G_RECOVERY_ATTEMPTS=0
G_UNANSWERING=0


function _ibcp_mark_ready {
    if [ "$G_READY_REPORTED" != true ]; then
        _succeeded "• session is authenticated, gateway is ready at $IBCP_URL\n"
        G_READY_REPORTED=true
    fi
    G_RECOVERY_ATTEMPTS=0
    G_UNANSWERING=0
}


function _ibcp_recover {
    # Cheapest first: the credential-free revival, and only then the handshake.
    # Returns 0 when the session came back, 1 when the caller should keep the
    # previous wait, 2 when the cycle should recycle the gateway.
    local _wait="${G_LOGIN_WAIT:-$IBCP_LOGIN_POLL_INTERVAL}"

    if _ibcp_reauthenticate; then
        _ibcp_mark_ready
        _succeeded "• the session was revived without logging in\n"
        return 0
    fi

    G_RECOVERY_ATTEMPTS=$((G_RECOVERY_ATTEMPTS + 1))
    if [ "$G_RECOVERY_ATTEMPTS" -ge "$IBCP_RECOVERY_LIMIT" ]; then
        _err "• $G_RECOVERY_ATTEMPTS recovery attempts failed, will restart IB Client Portal ...\n"
        return 2
    fi

    if [ "$G_LOGIN_FAILED" != true ]; then
        _info "• reviving the session did not help, logging in ...\n"
        _login_ibcp
        _wait="${G_LOGIN_WAIT:-$IBCP_LOGIN_POLL_INTERVAL}"
    else
        _info "• logins are blocked, so only the revival was attempted ($G_RECOVERY_ATTEMPTS of $IBCP_RECOVERY_LIMIT) ...\n"
    fi

    _sleep "$_wait"
    return 0
}
```

The counter is per gateway lifetime, not per container lifetime, and it resets
in `_ibcp_mark_ready`.

`_maintenance_cycle` becomes: probe, one `case` on `$G_PROBE_STATE`, one
`_sleep` of the interval the branch chose. The three-way sleep choice at
scripts/_run_ibcp.sh:205-211 moves into a small `_ibcp_wait_interval` so that
`G_LOGIN_FAILED` and `G_LOGIN_WAIT` are read in exactly one place.

Both `return 1` exits (recovery exhausted here, unanswering limit in item 04)
call `_kill_ibcp` first, for the reason item 04 spells out: `_run_ibcp` only ever
starts a gateway, so a living JVM that is being replaced would otherwise keep the
listen port and make the restart spin.

Reset on entry to a new gateway: `_run_ibcp` (scripts/_run_ibcp.sh:330-336)
clears `G_READY_REPORTED`, `G_RECOVERY_ATTEMPTS`, `G_UNANSWERING`, and
`G_SESSION_COOKIE` after `_maintenance_cycle` returns 1. `G_LOGIN_FAILED` stays
set across a restart, which is deliberate and recorded in AGENTS.md; so does the
login backoff from item 09.

## New knobs

`scripts/_env.sh`:

```bash
IBCP_RECOVERY_LIMIT="${IBCP_RECOVERY_LIMIT:-3}"
```

IBeam's equivalent is `MAX_REAUTHENTICATE_RETRIES=3` before it kills the gateway
(`tmp/ibeam/ibeam/src/var.py:167`,
`tmp/ibeam/ibeam/src/handlers/strategy_handler.py:186-198`).

## Acceptance

Offline against item 07's fake gateway, one scenario per row:

| Scripted sequence | Expected |
|---|---|
| ready, then `NO_SESSION` at tick 3 | exactly one `logging in as` line, ready again after |
| ready, then 200-but-not-authenticated | one `reauthenticate`, ready again, **no** login line |
| ready, then 503 for two ticks, then normal | revival attempted, no login until the revival fails |
| ready, then 500 forever | `IBCP_RECOVERY_LIMIT` cycles, then `return 1`, then a fresh gateway and a fresh login |
| `G_LOGIN_FAILED=true`, then a drop-off | revival still attempted, and the log says logins are blocked |
| any state, `SIGTERM` mid-wait | exits at once |

Live:

```bash
# with a paper account, over a day:
docker compose logs ibcpa | grep -c 'logging in as'      # tracks restarts
docker compose logs ibcpa | grep -c 'revived without'    # tracks drop-offs
docker compose logs ibcpa | grep -c 'gateway is ready'   # one per recovery
```

The ready line must appear once per recovery, never once per poll.

`bash -n` over `scripts/*.sh`.

## Invariants

Every wait is `_sleep`. `G_LOGIN_FAILED` keeps its stickiness across restarts.
No new place where `$IB_PASSWORD` is read: it stays only in `_login_ibcp`. The
`return 1` path keeps being the only way the gateway is recycled, with
`_kill_ibcp` called first and the traps in `_run_ibcp` keeping their single
owner. No `sleep` or `curl` call may block a `docker stop` for longer than
`IBCP_CURL_TIMEOUT`.

## Rollback

The ladder is one function plus the `case` in `_maintenance_cycle`. Restoring
the old `if [ "$G_LOGIN_FAILED" != true ]` block returns today's behavior; the
counters stay unread and harmless.

## Open questions

- Should `NOT_CONNECTED` with `authenticated:true` try revival before login?
  Default here is yes. If a live test shows the gateway needs a logout first in
  that state (IBeam logs out on competing,
  `tmp/ibeam/ibeam/src/handlers/strategy_handler.py:92-95`), then that state
  joins item 06's branch.
- Decided in item 04: `NOT_ANSWERING` does not count toward
  `IBCP_RECOVERY_LIMIT`. Two counters keep "the JVM is wedged" distinguishable
  from "IB keeps refusing us" in the log and in item 10's state file.
