# 02. Revive a session without spending a password

**Done.** `7ca1f8b`. Where every item stands: [README](README.md).

Rank 2 · P0 · Depends on: 01 · Diff: `scripts/_session.sh`, `scripts/_env.sh`,
one optional flag in `java/src/ibcpa/IbcpLogin.java`

## Why second

This is the only recovery path that does not use credentials. IB keeps the
upstream session alive after the gateway logs a client out, so
`POST /v1/portal/iserver/reauthenticate?force=true` can pull a dropped session
back with one body-less POST. IBeam's default strategy is B
(`tmp/ibeam/ibeam/src/var.py:161`) precisely because of this, and its docstrings
say why: logout "will log the user out, but maintain the session, allowing us to
reauthenticate directly" and "reauthenticate will work only if there is an
existing session" (`tmp/ibeam/ibeam/src/handlers/http_handler.py:285-291`).

Two payoffs: a silent drop-off is usually repaired in one request, and the
number of real password attempts per week drops toward the number of gateway
restarts, which is the single best protection against IB locking the account.

## Target

Three functions in `scripts/_session.sh`:

```bash
function _ibcp_portal_request {
    # /v1/portal/* hands back a redirect into the portal, and that chain ends in
    # a logout for anything that is not a browser, so redirects are never
    # followed here. Any 2xx or 3xx means the gateway took the call.
    local _method="$1"
    local _path="$2"
    local -a _args=(
        -s --max-time "$IBCP_CURL_TIMEOUT"
        -o "$G_RESPONSE" -w '%{http_code}'
        -X "$_method"
    )
    if [ "$_method" = POST ]; then
        _args+=(-H "Content-Length: 0")
    fi
    if [ -n "$G_SESSION_COOKIE" ]; then
        # An explicit header, not the jar: the gateway remaps upstream
        # Set-Cookie lines with Domain=.ibkr.com, which curl drops for a
        # localhost client along with the session the handshake opened.
        _args+=(-H "Cookie: $G_SESSION_COOKIE")
    fi
    curl "${_args[@]}" "$IBCP_URL$_path"
}


function _ibcp_revalidate {
    # Validate reports whether the SSO token the gateway holds still checks out.
    # Read-only, and it answers after a logout, so it is the cheap probe of
    # whether a revival is even possible. The body carries account info, so only
    # the RESULT flag is ever reported.
    local _code=''
    _code=$(_ibcp_portal_request GET /v1/portal/sso/validate)
    [ "$_code" = 200 ] && _ibcp_json_true "$G_RESPONSE" RESULT
}


function _ibcp_reauthenticate {
    local _code=''
    _code=$(_ibcp_portal_request POST /v1/portal/iserver/reauthenticate?force=true)
    case "$_code" in
        2*|3*) ;;
        *) _info "  reauthenticate answered HTTP $_code\n"; return 1 ;;
    esac

    # The call is accepted long before IB considers the session back, so success
    # is only ever what the next probe says.
    _sleep "$IBCP_REAUTH_WAIT"
    _ibcp_probe
    [ "$G_PROBE_STATE" = AUTHENTICATED ]
}
```

Details that matter:

- `force=true` lives in the path. Never `-G`: AGENTS.md records that it moves
  the data into the URL and empties a POST body.
- `Content-Length: 0` on the POST, absent otherwise, per the existing 411 rule.
- No `-L`. This is the same trap the login helper already documents for the
  dispatcher (java/src/ibcpa/IbcpLogin.java:212-213): the redirect runs out
  through the portal and ends in a logout.
- `?force=true` means a live session may be interrupted for a moment. That is
  acceptable while the session is broken; item 05 is the one that must not do it
  carelessly while the session is healthy.
- A refusal is not an error. "Works only if there is an existing session" means
  a 401 here is expected information, so it returns 1 and the ladder moves on to
  a full login.

## `G_SESSION_COOKIE`: decide by experiment, not by assumption

IBeam sends these calls with no cookies at all (its `url_request` builds a bare
`urllib` request, `http_handler.py:127-130`), which suggests the gateway
authorizes `/v1/portal/*` from the session it holds itself. If that holds here,
`G_SESSION_COOKIE` stays empty forever and the helper is untouched. If the
gateway answers 401, the digest is needed, and it is cheap to get: the helper
already computes exactly this value at
`java/src/ibcpa/IbcpLogin.java:180-183`.

Experiment, one paper login, nothing secret printed:

```bash
IBCP_URL=http://localhost:5001
# after a successful login through the helper:
curl -s -o /dev/null -w 'validate  %{http_code}\n' "$IBCP_URL/v1/portal/sso/validate"
curl -s -o /dev/null -w 'reauth    %{http_code}\n' -X POST \
  -H 'Content-Length: 0' \
  "$IBCP_URL/v1/portal/iserver/reauthenticate?force=true"
# then: does auth/status go 200 authenticated within IBCP_REAUTH_WAIT?
```

Fallback if either answers 401 cookie-less: add `--print-cookie` to
`IbcpLogin.main`, printing one line `XYZAB=<digest>` on stdout after
`postDispatcher()` succeeds, and nothing else. `_login_ibcp` captures it into
`G_SESSION_COOKIE` and drops the line from what gets logged.

That fallback has one property worth keeping: the digest lives only in the
supervising shell's memory, never in a file. It is a bearer credential for the
gateway, so a jar on disk in `/tmp` would be a new secret at rest for no
benefit, and it is already exactly as long-lived as the value it protects,
because a gateway restart destroys the upstream session and forces a fresh
handshake that recomputes it.

Do not add a second mode to the helper (no `--reauth`). The helper's job is the
handshake; polling and revival belong to bash.

## New knobs

`scripts/_env.sh`:

```bash
IBCP_REAUTH_WAIT="${IBCP_REAUTH_WAIT:-15}"
```

Matches IBeam's `IBEAM_REAUTHENTICATE_WAIT` default
(`tmp/ibeam/ibeam/src/var.py:70`).

## Acceptance

Live, against a real gateway with a paper account (this item cannot be finished
offline; item 07 cannot fake IB's side of a revival):

1. Log in, note the session id and `updated` time.
2. Break the session from the outside: log out through the gateway's own
   `/v1/api/logout`, or wait for a real drop-off.
3. With `IBCP_REAUTH_WAIT=15`, one cycle should print `reauthenticate` and then
   the ready line, with **no** `logging in as ...` line in between. Grep the
   container log for `logging in as` across a day: the count should track
   restarts, not drop-offs.
4. `docker stop` still stops within a second or two (the wait is `_sleep`).

Offline (`scripts/_session.sh` sourced, curl stubbed): a 401 from reauthenticate
returns 1 and the ladder proceeds; a 200 followed by a probe that says
`AUTHENTICATED` returns 0; a 302 does not get followed.

`bash -n` over `scripts/*.sh` and `java/build.sh` plus a rebuild if the
`--print-cookie` fallback was needed.

## Invariants

`Content-Length: 0` only on body-less POSTs. No redirect following on portal
paths. `_sleep` for the post-reauth wait. Never log the `validate` body, the
`XYZAB` value, or `$IB_PASSWORD`. Cookie header, not jar, when a session cookie
is required.

## Rollback

All three functions are new and called only from the ladder in item 03, so
removing the reauth branch restores today's behavior with nothing else touched.

## Open questions

- Do `/v1/portal/*` calls need the session cookie? Answered by the experiment
  above, and it decides whether the Java change happens.
- Is `POST /v1/api/iserver/auth/ssodh/init` needed after a revival? IBeam calls
  it after every successful authentication
  (`tmp/ibeam/ibeam/src/handlers/strategy_handler.py:200`) and `validate` after
  every maintenance tick (`tmp/ibeam/ibeam/src/gateway_client.py:124`). Our
  handshake goes through the same calls the browser page makes, so it probably
  already covers it. Verify once by comparing `auth/status` before and after a
  revival: if a revived session behaves differently from a freshly logged-in
  one, add `_ibcp_initialise` here.
- Does `reauthenticate` work after a gateway restart, with no process-local
  state left? Expected answer is no, which is why item 03 must try revival before
  it recycles the JVM, never after.
