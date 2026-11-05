# 05. Refresh before the session drops

**Done.** `89b85c6`, and corrected against a live gateway an hour later. Where
every item stands: [README](README.md).

Rank 5 · P1 · Depends on: 02 · Diff: `scripts/_session.sh`, `scripts/_env.sh`

## Why fifth

Items 02 and 03 shorten the outage. This one removes it: IB publishes how long
the SSO session has left, so the cycle can refresh ahead of the deadline instead
of discovering the drop on the next poll. In IBeam that number is
`ssoExpires`, read from the `tickle` response
(`tmp/ibeam/ibeam/src/handlers/http_handler.py:266`) and reported as
`expiration_time()`
(`tmp/ibeam/ibeam/src/handlers/http_handler.py:65-69`).

It is fifth, not second, because everything here is an optimization on top of a
working ladder, and because two of its facts have to be measured against a live
gateway before the arithmetic means anything.

## Target

```bash
G_SSO_EXPIRES_AT=''
G_SESSION_ID=''


function _ibcp_session_deadline {
    # tickle carries what auth/status does not: the session id and how long the
    # SSO token has left. It is a body-less POST, so it needs Content-Length: 0,
    # and it 401s with no session, so it is only ever called when the probe says
    # authenticated.
    local _code=''
    local _ms=''

    _code=$(_ibcp_request POST /v1/api/tickle)
    if [ "$_code" != 200 ]; then
        G_SSO_EXPIRES_AT=''
        return 1
    fi

    _ms=$(sed -n 's/.*"ssoExpires"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
        "$G_RESPONSE" | head -n 1)
    G_SESSION_ID=$(sed -n 's/.*"session"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
        "$G_RESPONSE" | head -n 1)

    if [ -z "$_ms" ]; then
        G_SSO_EXPIRES_AT=''
        return 1
    fi

    G_SSO_EXPIRES_AT=$(( $(date +%s) + _ms / 1000 ))
    _info "• session ${G_SESSION_ID:-unknown} expires in $(( _ms / 1000 ))s\n"
    return 0
}


function _ibcp_refresh_due {
    [ -n "$G_SSO_EXPIRES_AT" ] && \
        [ "$G_SSO_EXPIRES_AT" -le $(( $(date +%s) + IBCP_SESSION_REFRESH_AHEAD )) ]
}
```

Wired into the `AUTHENTICATED` branch of the ladder, after `_ibcp_mark_ready`:

```bash
_ibcp_session_deadline
if _ibcp_refresh_due; then
    _info "• refreshing the session ahead of expiry ...\n"
    _ibcp_reauthenticate
fi
```

Details:

- `tickle` is *not* the primary probe. `auth/status` stays the sensor: it is the
  endpoint AGENTS.md already trusts, its fields are flat, and one endpoint keeps
  item 01's classifier honest. `tickle` only contributes the countdown.
- Flat `sed` is fine here: `ssoExpires` and `session` are top level in the
  tickle body. `iserver.authStatus` is nested and must not be read this way,
  which is another reason not to move the probe to `tickle`.
- Absent `ssoExpires` means no deadline, which must degrade silently to
  item 03's ladder rather than disabling anything. A gateway that never reports
  an expiry is not a broken setup.
- A refresh that fails is not an incident. The next cycle's probe reports the
  real state and the ladder takes over.

## Finding: `ssoExpires` is a duration, so the arithmetic stands

No live gateway is reachable from here, so the first question got answered from a
recorded response rather than a guess. IBind, IB's sibling web client, keeps the
`tickle` body it captured from a live gateway (`github.com/Voyz/ibind`,
`test/integration/client/ibkr_responses.py`, gateway `Build 10.25.0m, Nov 17,
2023`):

```json
{"collission": false, "hmds": {"error": "no bridge"},
 "iserver": {"authStatus": {"MAC": "…", "authenticated": true, "competing": false,
   "connected": true, "message": "", "hardware_info": "…",
   "serverInfo": {"serverName": "JifC11113", "serverVersion": "…"}}},
 "session": "ce109cbeb462a76dc3f6f4182c830cc1",
 "ssoExpires": 585695, "userId": 99996016}
```

What that settles:

- **Not an epoch, so `now + ms/1000` is the right shape.** An epoch in
  milliseconds has eleven digits; this has six. The wrong arithmetic this file
  was written to avoid is ruled out by the digits alone.
- **The fields are where the target assumed them.** `session` and `ssoExpires`
  are top level, `iserver.authStatus` is nested, so flat `sed` is legitimate for
  the countdown and would not be for the flags. That is the confirmation that the
  probe stays on `auth/status`.
- **IBeam reads it as milliseconds of something**: it stores the value untouched
  (`tmp/ibeam/ibeam/src/handlers/http_handler.py:266`) and reports
  `int(expires / 1000)` seconds (`tmp/ibeam/ibeam/src/handlers/http_handler.py:65-69`).
  It never does arithmetic with it, so it cannot say remaining or fixed.

What the loop below still has to settle, in the order it matters:

- **Remaining, or a lifetime stamped at login.** One body cannot tell them apart.
  Sixty seconds apart: a fall of about `60000` is remaining milliseconds, which
  is the arithmetic as written; a fall of about `60` is remaining *seconds*, and
  then the `/1000` makes every deadline a thousandth of the truth, which reads as
  a refresh on every ready cycle; no fall at all is the total lifetime, which
  makes the deadline re-anchor on every read and never fire, degrading to item
  03's ladder rather than to anything worse.
- **Whether `reauthenticate` resets it.** Driven offline both ways
  (`tmp/refresh_case.sh` rows 1 and 5): a reset means one refresh per session
  lifetime, no reset means one ask every ready cycle, which spends a body-less
  POST and `IBCP_REAUTH_WAIT`, no credential, and repeats `reviving the session
  with reauthenticate` in the log until it is obvious. A gateway reporting a fixed
  lifetime is the third shape, and it never fires at all.

## Finding: both questions, answered by an hour of a live paper account

Both were settled by the loop's own log rather than by the two curl reads above.
One gateway, `IBCP_SESSION_POLL_INTERVAL=60`, `IBCP_SESSION_REFRESH_AHEAD` at the
900 default, an hour of a ready session:

```
• session c5e6… expires in 585s      • refreshing the session ahead of expiry ...
• refreshing the session ahead of expiry ...
• reviving the session with reauthenticate ...
• session c5e6… expires in 508s      ← 77s of real time later, 77s poorer
   … eight of those, to …
• session c5e6… expires in 48s
• session c5e6… expires in 579s      ← the window re-anchored, on its own
```

What that says:

- **`ssoExpires` is remaining**, and the arithmetic as written is right: the value
  falls by exactly the seconds since the previous read.
- **The whole window is about ten minutes**, and at the end of one a fresh one
  starts without anything being asked. So the session was never in the trouble
  this item was written to avoid.
- **`reauthenticate` does not reset it.** The revival was accepted, with a 2xx,
  every single cycle for an hour, and never once moved the number. That is the
  second shape above, and it is the one that was predicted to "spend nothing but
  log lines": with a 900s margin against a 600s window, `remaining <= margin` was
  true on every ready cycle, so the loop asked sixty times a minute-equivalent for
  something that does nothing, and `reviving the session with reauthenticate`
  appeared in a log where nothing was broken.

Two changes followed, both in `_session.sh`:

- **The margin has to sit inside the countdown it anticipates.**
  `IBCP_SESSION_REFRESH_AHEAD` defaults to 120 now, two polls, which is the last
  moment before a ten minute window's end that still leaves a cycle to spare.
- **The ask measures itself.** `_ibcp_refresh_session` reads the lifetime again
  immediately after the revival and compares it with the one the ask was made
  against. No growth means `G_REFRESH_INEFFECTIVE`: said once, and
  `_ibcp_refresh_due` is false for that gateway from then on. `refresh` in the
  state file carries the verdict. The read is immediate rather than next cycle so
  a window re-anchoring at its own deadline cannot be credited to the call; a real
  extension returns a lifetime far larger than the one asked for.
  `support/scenarios/refresh-no-gain.json` is the shape the live gateway showed
  (`reauthenticate` answers 200 and rewrites nothing), and it asserts the ask
  happens exactly once. The existing `refresh-before-expiry` case is the shape
  where it works, and there the ask stays armed.

What is still open is *why* the window re-anchors unaided, which is item 12 in
[README](README.md): the gateway ships an `SsoService.tickleSession` no shipped
template configures, and a gateway that pings its own SSO session explains this log
exactly. Either way the ladder is untouched: it is what a real drop gets.

## New knobs

`scripts/_env.sh`:

```bash
IBCP_SESSION_REFRESH_AHEAD="${IBCP_SESSION_REFRESH_AHEAD:-120}"
```

As written this was 900: refresh under 15 minutes of lifetime, 15 poll intervals
at the default `IBCP_SESSION_POLL_INTERVAL=60`. That is what made the ask land on
every ready cycle, because the window it anticipates is about ten minutes long,
and a margin wider than the countdown is a deadline that is always inside the
margin. 120 is two polls. `IBCP_SESSION_REFRESH_AHEAD=0` still turns the branch
off entirely.

## Acceptance

Measure first, then set the threshold. Against a live gateway:

```bash
# two reads 60s apart: a falling number means remaining lifetime, a number that
# only changes on reauth means absolute expiry, and the arithmetic differs
for i in 1 2; do
  curl -s -X POST -H 'Content-Length: 0' \
    http://localhost:5001/v1/api/tickle | tr ',' '\n' | grep -E 'ssoExpires|"session"'
  sleep 60
done
```

Record the finding in this file before writing the deadline arithmetic, because
`G_SSO_EXPIRES_AT=$(( now + ms/1000 ))` is wrong if the value is already an
absolute epoch.

Then, with `IBCP_SESSION_REFRESH_AHEAD` set deliberately above the observed
lifetime so the branch fires on the first ready cycle:

- the log shows `refreshing the session ahead of expiry` and then a ready line,
  with no `logging in as` line;
- the session id in `auth/status` keeps changing or staying the same, whichever
  it does, and neither is treated as failure;
- with the threshold set to 0, the branch never fires and behavior is identical
  to item 03's.

All three were driven offline against a fake gateway that answers `tickle` from a
file (`tmp/refresh_gw.py`), with `tmp/refresh_unit.sh` for the reads and the call
itself and `tmp/refresh_case.sh` for the cycle. The first row, margin above the
countdown the fake reports, logs:

```
• entered maintenance cycle
• session is authenticated, gateway is ready at http://127.0.0.1:16320
• session ce109cbeb462a76dc3f6f4182c830cc1 expires in 60s
• refreshing the session ahead of expiry ...
• reviving the session with reauthenticate ...
• session ce109cbeb462a76dc3f6f4182c830cc1 expires in 86400s
```

One ready line rather than a second one after the refresh: the branch does not
clear `G_READY_REPORTED`, and ready stays an edge. What that row asserts is the
point of the acceptance row instead: no `logging in as`, no `not usable`, one
revival POST, `Content-Length: 0` on every tickle and no `-G`, and the countdown
read on every ready cycle. Rows 2, 3 and 4 are a 0 threshold, a body with no
`ssoExpires`, and a `tickle` that 401s while `auth/status` is happy: in all three
the branch never fires and the rest of the cycle is item 03's. Row 6 lands a
`SIGTERM` mid-refresh and exits 130 without waiting out `IBCP_REAUTH_WAIT`.

Over a paper account for a day, count the drop-offs: `gateway is ready` lines
that follow a non-ready state should approach zero, while `revived without`
lines only appear for genuine drops.

`bash -n` over `scripts/*.sh`.

## Invariants

`tickle` is a POST, so `Content-Length: 0` must be present and it must not get
`-G` (`_ibcp_request` adds `-G` only when extra arguments are passed, which is
the case to avoid here). It is read through that same wrapper as the probe, and
that wrapper follows redirects for `/v1/api/*`, because the cookie jar is what
makes `tickle` answer 200 at all and `_ibcp_portal_request`, which never follows,
sends no jar. A redirect cannot become a deadline through this code: a 200 whose
body carries no `ssoExpires` leaves no deadline, the same outcome as a 401. If a
live gateway ever answers `tickle` with a 3xx, give the countdown its own
wrapper then. Only the expiry and the session id are logged; the body also
carries account and server info, and the session id is safe where a cookie value
is not. The refresh wait is `_ibcp_reauthenticate`'s `_sleep
"$IBCP_REAUTH_WAIT"`, so `docker stop` stays responsive.

## Rollback

Delete the two calls from the `AUTHENTICATED` branch. The deadline variables
stay empty and nothing else reads them.

## Open questions

- Is `ssoExpires` remaining lifetime or an absolute timestamp, and does it reset
  on `reauthenticate`? Absolute is answered above: six digits where an epoch has
  eleven, so the arithmetic stands. Still one live loop apart: remaining or a
  lifetime stamped at login, and milliseconds or seconds, with the finding above
  saying how each one fails. Whether `reauthenticate` resets the value is the same
  loop with a refresh between the two reads.
- Does `reauthenticate` while a session is healthy interrupt live API traffic for
  the duration of `IBCP_REAUTH_WAIT`? A consumer hammering `/v1/api/portfolio/...`
  during a refresh will show it. If it does, raise
  `IBCP_SESSION_REFRESH_AHEAD` so refreshes land well outside trading hours, or
  gate the refresh on the remaining lifetime being long enough that an
  interruption is cheaper than a drop.
- Does `force=true` matter for the healthy-session case? IBeam always sends it
  (`tmp/ibeam/ibeam/src/var.py:96`). If a non-forced call exists and is gentler,
  item 05 wants the gentle one and item 02 keeps `force=true` for the broken
  case.
