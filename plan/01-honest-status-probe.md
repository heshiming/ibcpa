# 01. One probe that tells the truth

**Done.** `757a513`. Where every item stands: [README](README.md).

Rank 1 · P0 · Depends on: nothing · Diff: `scripts/_session.sh` (new),
`scripts/_run_ibcp.sh` (`_ibcp_login_needed` deleted), `scripts/_env.sh`,
`manager.sh` one line

## Why first

Nothing else on this list can be trusted until the cycle knows more than
"authenticated yes/no". Today a gateway that IB has stopped serving traffic
for, or that is fighting a competing session, is reported as
`session is authenticated, gateway is ready`. The two mechanisms that actually
maintain the connection (items 02 and 03) branch on facts this probe does not
collect.

## Today

`_ibcp_login_needed` (scripts/_run_ibcp.sh:55) returns 0 (log in), 1 (ready),
2 (not answering), based on one `GET /v1/api/iserver/auth/status`:

```bash
_code=$(_ibcp_request GET /v1/api/iserver/auth/status)
if [ "$_code" = 401 ]; then return 0
elif [ "$_code" = 200 ] && grep -qE '"authenticated"[[:space:]]*:[[:space:]]*true' "$G_RESPONSE"; then return 1
fi
return 2
```

Three problems:

- `connected` and `competing` are in the same body and unread. IBeam reads both
  (`tmp/ibeam/ibeam/src/handlers/http_handler.py:256-260`) and treats either as
  "not usable" (`tmp/ibeam/ibeam/src/handlers/strategy_handler.py:71`).
- curl's exit status is dropped by the assignment, so a refused connection and a
  timeout are only distinguishable by `http_code` being `000`.
- The 200-but-not-authenticated case (gateway holds a session, IB does not
  consider it authenticated) is lumped in with "not answering", so the cycle
  never reaches a recovery path for it.

## Target

`_ibcp_probe` in `scripts/_session.sh`, one endpoint, one call site, a code out
and a word out:

```bash
G_PROBE_CODE=''
G_PROBE_STATE=''
G_HTTP_CODE=''
G_PROBE_RC=''


function _ibcp_json_true {
    grep -qE "\"$2\"[[:space:]]*:[[:space:]]*true" "$1"
}


function _ibcp_probe {
    # /v1/api/iserver/auth/status is the answer to trust: 401 while the gateway
    # holds no session, 200 carrying the flags once it holds one. GET / cannot
    # tell the two apart, and the documented online-session route is gone.
    local _attempt=0
    local _rc=0

    G_PROBE_CODE=''
    G_PROBE_STATE=''
    G_HTTP_CODE=''
    G_PROBE_RC=''

    while [ "$_attempt" -lt "$IBCP_STATUS_RETRIES" ]; do
        _attempt=$((_attempt + 1))
        G_HTTP_CODE=$(_ibcp_request GET /v1/api/iserver/auth/status)
        _rc=$?
        if [ "$_rc" -eq 0 ] && [ -n "$G_HTTP_CODE" ] && [ "$G_HTTP_CODE" != 000 ]; then
            break
        fi
        if [ "$_attempt" -lt "$IBCP_STATUS_RETRIES" ]; then
            _sleep 1
        fi
    done
    G_PROBE_RC="$_rc"

    _ibcp_classify
}
```

`_ibcp_classify` maps to exactly one code. Order matters: process and transport
first, then session, then the IB flags. `G_PROBE_STATE` is the word callers
branch and log on; `G_PROBE_CODE` exists only for the fixture tests and for
item 10's state file.

| Code | `G_PROBE_STATE` | Condition | Cycle action |
|------|-----------------|-----------|--------------|
| 0 | `AUTHENTICATED` | 200, `authenticated:true`, `connected:true`, `competing:false` | ready, sleep `IBCP_SESSION_POLL_INTERVAL` |
| 1 | `NOT_AUTHENTICATED` | 200, `authenticated` not true | item 02 ladder |
| 2 | `COMPETING` | 200, `competing:true` | item 06 |
| 3 | `NOT_CONNECTED` | 200, `authenticated:true`, `connected` not true | item 02 ladder |
| 4 | `NO_SESSION` | 401 | full login |
| 5 | `EDGE_ERROR` | 500, 502, 503 | item 02 ladder, never a login |
| 6 | `NOT_ANSWERING` | curl rc 7/28/52/56, or `000`, or empty | item 04 counter |
| 7 | `UNEXPECTED` | anything else | item 02 ladder |

`_ibcp_classify` is a separate function so item 07 can drive it from a fixture
body without any network.

Notes on the details:

- Missing fields count as false. IBeam has the same hazard and warns about it
  (`http_handler.py:267-269`); here a missing `connected` must not read as
  ready.
- `curl` with `-s` and a refused connection writes `000` for `%{http_code}` and
  exits 7. Both are checked so a proxy hiccup and a dead JVM land in the same
  bucket.
- 401 stays "no session" and nothing more. AGENTS.md is right that IB's edge
  answers every `/v1/api/` path with an empty 401 while no session exists: it
  says nothing about credentials.
- Do not log the body on any branch. It carries `userInfo` and the session id,
  and `_err` already gets the code and the username.

## New knobs

`scripts/_env.sh`:

```bash
IBCP_STATUS_RETRIES="${IBCP_STATUS_RETRIES:-2}"
```

1s apart, so the worst case is two `IBCP_CURL_TIMEOUT` windows, which stays well
inside `IBCP_SESSION_POLL_INTERVAL`.

## Call site

`_maintenance_cycle` (scripts/_run_ibcp.sh:186-203) keeps its shape for this
item: codes 4 lands where 0 is today (log in), codes 0 lands where 1 is today
(say ready once), and codes 1, 2, 3, 5, 6, 7 log the state word and fall through
to the existing sleep choice. Item 03 replaces that block, so keep the diff
here to the case statement plus logging, and do not add recovery yet.

## Acceptance

Offline, with item 07's fixtures or hand-written `$G_RESPONSE` files:

```bash
# each fixture is a body plus the http_code and curl rc that produced it
run_case '{"authenticated":true,"connected":true,"competing":false}'  200 0  # 0
run_case '{"authenticated":false}'                                    200 0  # 1
run_case '{"authenticated":true,"connected":true,"competing":true}'   200 0  # 2
run_case '{"authenticated":true,"connected":false,"competing":false}' 200 0  # 3
run_case ''                                                           401 0  # 4
run_case 'Internal Server Error'                                      500 0  # 5
run_case ''                                                             0 7  # 6
```

Live, against a real gateway:

```bash
IBCP_DIR=~/clientportal.gw IB_USERNAME=... IB_PASSWORD=... \
  IB_LOGINTYPE="Paper Trading" scripts/manager.sh
# before login: NOT_ANSWERING or NO_SESSION, never a false ready
# after login:  AUTHENTICATED, and the ready line prints exactly once
# kill -9 the JVM: NOT_ANSWERING within one interval, and the container still
# answers docker stop at once
```

`bash -n` over `scripts/*.sh`.

## Invariants

`_sleep` for the between-retry wait, not `sleep`. No body, no password, and no
cookie in any log line. `G_RESPONSE` stays the single response sink
`_ibcp_request` writes to, and `_cleanup_ibcp` still owns deleting it.

## Rollback

`_ibcp_login_needed` is only called from `_maintenance_cycle`, so reverting is
one call site plus deleting `_session.sh` and the manager line.

## Open questions

- Does the gateway's `auth/status` body always carry `connected` and
  `competing` when authenticated? Capture one real authenticated body before
  merging; if a field is never present, the classifier must not gate ready on
  it, and the field's requirement gets deleted from this item rather than
  guessed at.
- Is `collision` (IBeam's `collission`, misspelled upstream,
  `http_handler.py:264`) present on this endpoint? If yes it becomes code 2's
  sibling; if not it is ignored, not defaulted.
