# 04. Recycle a gateway that stopped answering

**Done.** `5bcad15`. Where every item stands: [README](README.md).

Rank 4 · P1 · Depends on: 01, 03 · Diff: `scripts/_session.sh`,
`scripts/_env.sh`

## Why fourth

The ladder in item 03 recovers sessions. It cannot recover a JVM that has stopped
serving HTTP, and that is the failure AGENTS.md already records as unknown:
"Supervision is pid-only ... A wedged but living JVM goes unnoticed." Today the
cycle prints `gateway is not answering at ... yet ...` forever. The published
port stays closed to traffic, and nothing but a `docker restart` fixes it.

This item is the bound: after N consecutive cycles with no usable answer, hand
control back to `_run_ibcp`, which already knows how to start a gateway.

## Today

`_maintenance_cycle` returns 1 only when `_ibcp_is_running "$IBG_PID"` fails
(scripts/_run_ibcp.sh:181-184), and `_run_ibcp` (scripts/_run_ibcp.sh:330-336)
re-runs `"$IBCP_EXEC" $IBCP_ARGS` and re-enters the cycle. Everything else
polls forever.

## Target

One counter, one limit, one exit:

```bash
function _ibcp_note_unanswering {
    # A living JVM that stops serving HTTP is indistinguishable from one that is
    # still starting, so the bound is what tells them apart: a gateway that never
    # answers within IBCP_UNRESPONSIVE_LIMIT cycles is recycled the same way a
    # dead pid is.
    G_UNANSWERING=$((G_UNANSWERING + 1))
    if [ "$G_UNANSWERING" -ge "$IBCP_UNRESPONSIVE_LIMIT" ]; then
        _err "• IB Client Portal has not answered for $G_UNANSWERING checks, will restart it ...\n"
        return 1
    fi
    _info "• gateway is not answering at $IBCP_URL yet ($G_UNANSWERING of $IBCP_UNRESPONSIVE_LIMIT) ...\n"
    _sleep "$IBCP_LOGIN_POLL_INTERVAL"
    return 0
}
```

Called from the `NOT_ANSWERING` branch of the ladder. Returning 1 from
`_maintenance_cycle` stays the only thing that restarts the gateway, and
`_kill_ibcp` immediately before it is the only teardown this item adds.

That kill is not optional. `_run_ibcp` (scripts/_run_ibcp.sh:330-336) only ever
*starts* a gateway, which is correct when the cycle returns 1 because the pid
died and wrong when it returns 1 because a living JVM stopped answering: the old
JVM still holds `listenPort`, so the new one fails to bind and the loop spins.
Calling `_kill_ibcp` keeps teardown inside the existing helper and reuses its
TERM, 10s grace, KILL sequence, including the `IBG_PID=''` that stops
`_cleanup_ibcp` from double-killing on exit.

`G_UNANSWERING` resets in `_ibcp_mark_ready` (item 03) and in the post-return
reset in `_run_ibcp`, so a slow start on a cold container does not accumulate
across restarts.

## What counts as unanswering

Only probe state `NOT_ANSWERING` (item 01 code 6): curl rc 7 (refused), 28
(timed out), 52 (empty reply), 56 (recv failure), or an empty/`000` http code.

Deliberately excluded:

- `EDGE_ERROR` (500/503). The gateway is answering; IB's side is not. That goes
  through the revival ladder, and counting it here would recycle the gateway for
  an IB outage, which is both useless and noisy.
- `NO_SESSION` (401). That is a healthy gateway with nothing logged in.
- `COMPETING`. Recycling cannot win a competing session; item 06 handles it and
  backs off.

The distinction is worth keeping visible in the log: "not answering" leads to a
restart, "IB refused" never does.

## New knobs

`scripts/_env.sh`:

```bash
IBCP_UNRESPONSIVE_LIMIT="${IBCP_UNRESPONSIVE_LIMIT:-3}"
```

With `IBCP_LOGIN_POLL_INTERVAL=5` that recycles a wedged JVM in about 15s of
no-answer polls; with `IBCP_SESSION_POLL_INTERVAL=60` the same limit is 3
minutes. The limit is in cycles, not seconds, on purpose: it stays correct for
either interval without a second knob, and the arithmetic never disagrees with
itself about which interval applies.

## Acceptance

Offline against item 07's fake gateway:

| Scenario | Expected |
|---|---|
| gateway stops answering at tick 3 | `will restart it` at tick 3+limit-1, `return 1`, manager starts a new gateway, fresh login |
| gateway answers 500 forever | no restart from this item; recovery counter and restart come from item 03 |
| gateway answers 401 forever | no restart; login pacing from item 09 |
| slow start: no answer for 2 ticks, then ready | no restart, counter back to 0 |

Live, the cheap version of the wedge test:

```bash
# freeze the JVM instead of killing it: SIGSTOP keeps the pid alive and serving
# nothing, which is exactly the state today's supervision misses
docker exec ibcpa sh -c 'kill -STOP $(pgrep -f GatewayStart | head -1)'
docker logs -f ibcpa    # expect "not answered for N checks", then a restart
docker exec ibcpa sh -c 'kill -CONT $(pgrep -f GatewayStart | head -1)'
```

Also confirm `docker stop` is still immediate while the counter is counting, and
that `bash -n` is clean over `scripts/*.sh`.

## Invariants

`_sleep`, never a foreground `sleep`, since this branch is the one that sleeps
the most. `return 1` stays the only restart trigger. The reset of
`G_READY_REPORTED` after a restart must happen (item 03), or a fresh gateway
never re-announces ready and, worse, the cycle keeps sleeping
`IBCP_SESSION_POLL_INTERVAL` while the new gateway sits unauthenticated. Nothing
here may write a pidfile the gateway does not own.

## Rollback

Delete the counter check from the `NOT_ANSWERING` branch; the cycle returns to
polling forever, which is today's behavior.

## Open questions

- Is there a cheaper liveness signal than the authenticated status endpoint? The
  gateway also answers 401 on `/v1/api/*` while unauthenticated, which already
  proves the HTTP layer is up, so item 01's single endpoint is enough for
  liveness. Do not add a second probe.
- Is a JVM frozen with `SIGSTOP` ever worth unfreezing instead of killing? No
  supported IB state looks like that, and `_kill_ibcp` already has a KILL
  fallback, so a `SIGCONT` retry path would be speculative. Confirm instead that
  TERM is enough for a *real* wedge, and if it is not, that is a `_kill_ibcp`
  timing question (its 10s grace), not a new mechanism.
- Decided in item 09: no cap on recycles. A login spends the account, which is
  why that path has a cap and a cooldown; a recycle spends a session that is
  already gone, so a JVM that wedges on a timer is an operator alert over the
  repeating line, not a counter.
