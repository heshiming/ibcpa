# 06. Clear a competing session before logging in

**Done.** `e3c819d`. Where every item stands: [README](README.md).

Rank 6 · P1 · Depends on: 01, 03 · Diff: `scripts/_session.sh`,
`scripts/_env.sh`

## Why sixth

A competing session is a state the connection looks up and IB treats as dead: the
gateway reports `authenticated:true`, the flags say someone else holds the
login, and no amount of re-login fixes it by itself. IBeam logs out first in
exactly this state
(`tmp/ibeam/ibeam/src/handlers/strategy_handler.py:92-95` for strategy A,
:142-144 for strategy B) and again after a successful login that left the
session competing (:129-133). Without this branch the ladder loops: login,
still competing, login again, until item 09 caps logins, and the account pays for
it.

Sixth because it is a rare branch, and because it is a five-line addition once
item 01 can see `competing:true` and item 03 owns the ladder. It is ranked above
the dev harness because it protects the connection directly.

## Target

```bash
function _ibcp_logout {
    local _code=''
    _code=$(_ibcp_portal_request POST /v1/api/logout)
    case "$_code" in
        2*) ;;
        *) _info "  logout answered HTTP $_code\n"; return 1 ;;
    esac
    _ibcp_json_true "$G_RESPONSE" status
}


function _ibcp_clear_competing {
    # Logout keeps the SSO session and drops the client, which is what makes a
    # fresh handshake accepted at all while another client holds the login.
    _info "• a competing session holds the login, logging out first ...\n"
    _ibcp_logout
    _sleep "$IBCP_COMPETING_WAIT"
    _ibcp_probe
    [ "$G_PROBE_STATE" != COMPETING ]
}
```

Wired into the ladder's `COMPETING` branch:

```bash
COMPETING)
    if [ "$IBCP_LOGOUT_ON_COMPETING" = true ]; then
        if _ibcp_clear_competing; then
            _ibcp_reauthenticate || _login_ibcp
        else
            # Two gateways with the same credentials is an operator problem, not
            # a retry problem, so back off instead of hammering.
            _err "• the competing session is still there after logging out.\n"
            _err "  if another gateway or terminal is logged in as $IB_USERNAME,\n"
            _err "  this will not resolve on its own.\n"
            G_LOGIN_WAIT="$IBCP_LOGIN_RETRY_INTERVAL"
        fi
    else
        _err "• a competing session holds the login, and clearing it is disabled,\n"
        _err "  so only a browser login at $IBCP_URL can fix this.\n"
        G_LOGIN_WAIT="$IBCP_LOGIN_RETRY_INTERVAL"
    fi ;;
```

Notes:

- Every branch only sets `G_LOGIN_WAIT`; the sleep stays in one place
  (item 03's `_ibcp_wait_interval`), so the cycle never grows a second wait site.
- The logout is a body-less POST to `/v1/api/logout`, answered with
  `{"status":true}` (IBeam compares that exact body,
  `tmp/ibeam/ibeam/src/handlers/strategy_handler.py:175`). Parse the flag, do not
  compare the whole body, so spacing differences do not read as failure.
- `/v1/api/logout` is an api path, not a portal path, but it still must not
  follow redirects, and `_ibcp_portal_request` (item 02) is the right helper for
  it: no `-L`, `Content-Length: 0` on POSTs, session cookie as an explicit
  header.
- After clearing, try revival before the handshake, same ordering rule as the
  rest of the ladder.
- The back-off after a failed clear is the important part. Repeated competing
  means a second gateway, a second terminal, or IB itself still holding the
  previous session; retrying every 5s for an hour gets nothing and risks the
  account.

## The honest risk

`logout` disconnects whoever else is logged in with these credentials. If an
operator keeps an interactive session on the same account, this branch will keep
kicking them out. That is why the behavior is opt-out rather than opt-in:
the container's job is an authenticated gateway, a competing session is already a
broken connection for it, and the escape hatch for a shared account is
`IBCP_LOGOUT_ON_COMPETING=off` plus a browser login. The `_err` line must say
what was done, to whom, and that it is deliberate, never bury it.

## New knobs

`scripts/_env.sh`:

```bash
IBCP_LOGOUT_ON_COMPETING="${IBCP_LOGOUT_ON_COMPETING:-true}"
IBCP_COMPETING_WAIT="${IBCP_COMPETING_WAIT:-5}"
```

## Acceptance

Offline against item 07's fake gateway:

| Scenario | Expected |
|---|---|
| `competing:true` once, logout clears it | one logout, revival, ready, no login line |
| competing forever, logout answered `{"status":true}` | logout, still competing, one back-off to `IBCP_LOGIN_RETRY_INTERVAL`, no login hammering |
| competing, `IBCP_LOGOUT_ON_COMPETING=off` | no logout call, one clear `_err`, waits the retry interval |
| competing then 401 after logout | falls to the login path exactly once |

Live, with a paper account:

```bash
# hold the login from a second gateway on the laptop, watch the container log:
IBCP_DIR=~/clientportal.gw IB_USERNAME=... IB_PASSWORD=... \
  IB_LOGINTYPE="Paper Trading" scripts/manager.sh
docker compose logs -f ibcpa | grep -E 'competing|logging in as'
# expect: logging out first, then at most one login, then either ready or the
# "will not resolve on its own" line, then silence until the retry interval
grep -c 'logging in as' <(docker compose logs --no-timestamps ibcpa)
```

The login count must stay at one or two per competing episode, not one per poll.

`bash -n` over `scripts/*.sh`.

## Invariants

`Content-Length: 0` present on the logout POST. No redirect following. `_sleep`
for `IBCP_COMPETING_WAIT`. Username yes, password never, body never (the logout
body is a status flag but `/v1/api/*` bodies carry account info, so keep logging
to codes and flags). One sleep site stays in `_maintenance_cycle`.
`G_LOGIN_FAILED` unchanged by this branch: a competing session is not a refused
password, and must not set the sticky flag.

## Rollback

Delete the `COMPETING` branch's body and let that state fall through to the
generic recovery branch. Behavior returns to today's, with item 01's classifier
still reporting the state in the log so the condition stays visible.

## Open questions

- Does `/v1/api/logout` need the session cookie, or does it 401 without one? If
  it needs it, item 02's `G_SESSION_COOKIE` fallback becomes mandatory rather than
  optional, so measure this together with item 02's experiment.
- Does `collision` (IBeam's `collission`, upstream misspelling,
  `tmp/ibeam/ibeam/src/handlers/http_handler.py:264`) ever appear where
  `competing` does not? If so it needs the same branch, and item 01's table gains
  a row rather than this file gaining a condition.
- Is `competing` true only for the same account on another platform (TWS, mobile),
  rather than another API gateway? Determines how loud the `_err` line should be
  and whether the retry interval is the right back-off.
