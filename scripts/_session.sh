# Session state as the gateway's own status endpoint reports it. _run_ibcp.sh
# owns the process; everything here is about whether IB still serves traffic
# for the session that process holds, which is a different question and one a
# pid check cannot answer, and about how much longer IB means to keep serving it.
# The one recovery that costs no credentials lives here for the same reason: it is
# decided by that status endpoint, not by the process, and so does the ladder that
# orders the recoveries. A rung may call _login_ibcp in _run_ibcp.sh, since names
# resolve at call time.

G_PROBE_CODE=''
G_PROBE_STATE=''
G_HTTP_CODE=''
G_PROBE_RC=''
# The digest that marks a request as this container's own gateway client. Empty
# today: the gateway is expected to authorise /v1/portal/* from the session it
# holds itself, so nothing sets this until a live gateway answers those calls
# with a 401. It is a bearer credential for the gateway, so it belongs in this
# shell's memory and nowhere else, and it is already exactly as long-lived as the
# session it protects: every handshake recomputes it and a restart ends both.
G_SESSION_COOKIE=''
# Makes "gateway is ready" one line per recovery instead of one per poll.
G_READY_REPORTED=''
# Failed rungs spent on this gateway, bounded by IBCP_RECOVERY_LIMIT.
G_RECOVERY_ATTEMPTS=0
# Cycles that got no answer at all, bounded by IBCP_UNRESPONSIVE_LIMIT. Kept apart
# from the rungs above so a wedged JVM reads differently from an IB refusal.
G_UNANSWERING=0
# When the SSO token IB holds runs out, as a deadline on this machine's clock, and
# the session id it belongs to. Both are read from tickle, and both stay empty for
# a gateway that reports no expiry, which is a gateway that does not say rather
# than a setup that is broken: the ladder then discovers drops as usual.
G_SSO_EXPIRES_AT=''
G_SESSION_ID=''
# What the published port is doing, for anyone reading the state file. The cycle
# only looks at it on a cycle where the gateway is known good, which is what makes
# "gateway yes, proxy no" a fact rather than a guess.
G_PROXY_STATE='unknown'
G_PROXY_FAILURES=0


function _ibcp_json_true {
    # Absent counts as false, so a body that never carried the field can only
    # ever read as not true, never as ready. No file at all counts the same way,
    # which also keeps grep from reading stdin and hanging a caller.
    if [ -z "$1" ] || [ ! -f "$1" ]; then
        return 1
    fi
    grep -qE "\"$2\"[[:space:]]*:[[:space:]]*true" "$1"
}


function _ibcp_json_positive {
    # The gateway spells "yes" two ways: auth/status answers with bare flags, so
    # a field is true, while the portal's validate answers with a status string,
    # so RESULT is "success". A status field has more than one spelling, so
    # matching truthiness instead of a value would read "fail" as a live session.
    # Absent file, absent field and the empty path all read as not positive,
    # which also keeps grep from reading stdin and hanging a caller.
    local _file="$1"
    local _key="$2"
    local _value="$3"
    if [ -z "$_file" ] || [ ! -f "$_file" ]; then
        return 1
    fi
    grep -qiE "\"$_key\"[[:space:]]*:[[:space:]]*(true|\"$_value\")" "$_file"
}


function _ibcp_classify {
    # Exactly one code, ordered transport first, then the session the gateway
    # holds, then IB's flags. The order is load bearing: curl leaves the body of
    # the last successful poll in $G_RESPONSE when a connection is refused, so a
    # stale body would otherwise be read back as a live session.
    #
    # G_PROBE_STATE is what callers log and branch on; G_PROBE_CODE is the
    # machine-readable twin for tests and for the health state file.
    if [ "$G_PROBE_RC" != 0 ] || [ -z "$G_HTTP_CODE" ] || [ "$G_HTTP_CODE" = 000 ]; then
        # curl's own failures (7 connection refused, 28 timed out, 52 empty
        # reply, 56 receive failure) land here, and so does any other non-zero
        # exit: with no complete response the body proves nothing either way.
        G_PROBE_CODE=6
        G_PROBE_STATE='NOT_ANSWERING'
        return 0
    fi

    case "$G_HTTP_CODE" in
        401)
            # IB's edge answers every path under /v1/api/ with an empty 401
            # while the gateway holds no session, so this says nothing about
            # credentials, only that there is nothing to revive.
            G_PROBE_CODE=4
            G_PROBE_STATE='NO_SESSION'
            return 0 ;;
        500|502|503)
            # IB's edge answers these when the upstream session is gone, which
            # is a session problem wearing a transport costume, not a gateway
            # that has not started yet.
            G_PROBE_CODE=5
            G_PROBE_STATE='EDGE_ERROR'
            return 0 ;;
        200) ;;
        *)
            G_PROBE_CODE=7
            G_PROBE_STATE='UNEXPECTED'
            return 0 ;;
    esac

    if _ibcp_json_true "$G_RESPONSE" competing; then
        # Another client holds the session IB would hand us, so nothing this
        # container sends gets through until that session is ended.
        G_PROBE_CODE=2
        G_PROBE_STATE='COMPETING'
        return 0
    fi

    if ! _ibcp_json_true "$G_RESPONSE" authenticated; then
        # The gateway answers 200 here as soon as it holds a session of its own,
        # so this is the gateway holding one IB no longer considers usable.
        G_PROBE_CODE=1
        G_PROBE_STATE='NOT_AUTHENTICATED'
        return 0
    fi

    if ! _ibcp_json_true "$G_RESPONSE" connected; then
        # Authenticated upstream but not connected to it: authenticated:true
        # alone is a session that is already dead to traffic.
        G_PROBE_CODE=3
        G_PROBE_STATE='NOT_CONNECTED'
        return 0
    fi

    G_PROBE_CODE=0
    G_PROBE_STATE='AUTHENTICATED'
    return 0
}


function _ibcp_probe {
    # /v1/api/iserver/auth/status is the answer to trust: 401 while the gateway
    # holds no session, 200 carrying the flags once it holds one.
    #
    # GET / cannot tell the two states apart: an authenticated gateway still
    # answers 302 to /sso/Login for a client that carries no SSO cookies of its
    # own, which is exactly what a fresh poll looks like. The documented
    # /v1/api/online-session/state is gone, 401 unauthenticated and 404
    # authenticated, so it cannot tell them apart either.
    local _attempt=0
    local _rc=0

    G_PROBE_CODE=''
    G_PROBE_STATE=''
    G_HTTP_CODE=''
    G_PROBE_RC=''

    while [ "$_attempt" -lt "$IBCP_STATUS_RETRIES" ]; do
        _attempt=$((_attempt + 1))
        # The assignment keeps curl's exit status out of $?, so it is captured
        # on the next line: a refused connection and a timeout are otherwise
        # only distinguishable by http_code being 000.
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
    # the RESULT answer is ever reported.
    local _code=''
    _code=$(_ibcp_portal_request GET /v1/portal/sso/validate)
    [ "$_code" = 200 ] && _ibcp_json_positive "$G_RESPONSE" RESULT success
}


function _ibcp_reauthenticate {
    # IB keeps the upstream session alive after the gateway logged the client
    # out, so one body-less POST pulls a dropped session back: no username, no
    # password, no second factor, and so no account to lock. Only the ladder can
    # say whether it is worth trying, and never after a gateway restart, which
    # destroys the session this call depends on.
    local _code=''

    _info "• reviving the session with reauthenticate ...\n"
    _code=$(_ibcp_portal_request POST /v1/portal/iserver/reauthenticate?force=true)
    case "$_code" in
        2*|3*) ;;
        401)
            # "Works only if there is an existing session", so a refusal is the
            # expected answer rather than something to report: the caller is
            # free to move on to a full login.
            _info "  reauthenticate answered HTTP 401, so there is no session left to revive\n"
            return 1 ;;
        *)
            # 000 means curl reached nothing at all, so this says only that the
            # call was not taken, not that the session is gone.
            _info "  reauthenticate was not accepted (HTTP $_code)\n"
            return 1 ;;
    esac

    # The call is accepted long before IB considers the session back, so success
    # is only ever what the next probe says.
    _sleep "$IBCP_REAUTH_WAIT"
    _ibcp_probe
    [ "$G_PROBE_STATE" = AUTHENTICATED ]
}


function _ibcp_logout {
    # Logout keeps the SSO session and drops the client, which is what makes a
    # fresh handshake accepted at all while another client holds the login.
    #
    # It is an api path, but it goes through the portal wrapper on purpose: the
    # wrapper is the one that never follows a redirect, and a logout is exactly the
    # chain a client that is not a browser must not walk. Whether the call needs
    # the session cookie is unmeasured; a gateway that refuses for the want of one
    # answers here with its code, and the caller backs off rather than looping.
    #
    # The body is a single status flag, so the flag is parsed rather than the body
    # compared, and it is never logged: /v1/api/* bodies carry account info.
    local _code=''
    _code=$(_ibcp_portal_request POST /v1/api/logout)
    case "$_code" in
        2*) ;;
        *) _info "  logout answered HTTP $_code\n"; return 1 ;;
    esac
    _ibcp_json_true "$G_RESPONSE" status
}


function _ibcp_clear_competing {
    # Whether the hold went away is the probe's answer, never the logout's: the
    # call can be answered by a gateway that still holds the competing session, and
    # refused by one that dropped it anyway.
    _info "• a competing session holds the login, logging out first ...\n"
    _ibcp_logout
    _sleep "$IBCP_COMPETING_WAIT"
    _ibcp_probe
    [ "$G_PROBE_STATE" != COMPETING ]
}


function _ibcp_mark_ready {
    # Ready is an edge, not a status, so a recovery is one line and a healthy hour
    # is none. A rung that worked ends the streak that was counting them.
    if [ "$G_READY_REPORTED" != true ]; then
        _succeeded "• session is authenticated, gateway is ready at $IBCP_URL\n"
        G_READY_REPORTED=true
    fi
    G_RECOVERY_ATTEMPTS=0
    G_UNANSWERING=0
}


function _ibcp_mark_not_ready {
    # Every cycle that is not AUTHENTICATED clears the flag, so the next recovery
    # announces itself again.
    G_READY_REPORTED=''
}


function _ibcp_mark_unusable {
    # What every not-ready branch reports. The probe body is never logged: it
    # carries userInfo and the session id.
    _ibcp_mark_not_ready
    _info "• gateway session is not usable ($G_PROBE_STATE, http ${G_HTTP_CODE:-000}, curl rc ${G_PROBE_RC:-?}) at $IBCP_URL ...\n"
}


function _ibcp_session_deadline {
    # tickle carries what auth/status does not: how long the SSO token has left,
    # and the id of the session it belongs to. auth/status stays the sensor: one
    # endpoint keeps the classifier honest, and ssoExpires and session are top
    # level in this body while the flags live nested in iserver.authStatus, so
    # this body could not be read with sed the way the other one is.
    #
    # It goes through _ibcp_request because that is what makes the call
    # authorised at all: the cookie jar carries the session the handshake opened,
    # and the portal wrapper that never follows a redirect deliberately sends no
    # jar. As a POST with no extra arguments it gets Content-Length: 0 and does
    # not get -G, which together are the difference between a tickle and a 411.
    # The redirects that wrapper follows cannot invent a deadline either way: a
    # chain ends either on a body with no ssoExpires or on a code that is not 200.
    local _code=''
    local _ms=''

    # Cleared before the call, so nothing downstream can act on a countdown left
    # over from a session that has since been replaced.
    G_SSO_EXPIRES_AT=''
    G_SESSION_ID=''

    _code=$(_ibcp_request POST /v1/api/tickle)
    if [ "$_code" != 200 ]; then
        # A 401 means the session went away between the probe and here, which the
        # next cycle's probe reports in full. Anything else says only that no
        # countdown came back, so neither is an incident to narrate.
        return 1
    fi

    # Reaching here means a body was just written, so $G_RESPONSE is a file.
    _ms=$(sed -n 's/.*"ssoExpires"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
        "$G_RESPONSE" | head -n 1)
    G_SESSION_ID=$(sed -n 's/.*"session"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
        "$G_RESPONSE" | head -n 1)

    if [ -z "$_ms" ]; then
        return 1
    fi

    # ssoExpires is a duration, not a moment: the tickle body IBind recorded from a
    # live gateway carries a six-figure value where an epoch in milliseconds would
    # have eleven digits. So the deadline is dated from the clock at the read.
    G_SSO_EXPIRES_AT=$(( $(date +%s) + _ms / 1000 ))
    _info "• session ${G_SESSION_ID:-unknown} expires in $(( _ms / 1000 ))s\n"
    return 0
}


function _ibcp_refresh_due {
    # No deadline is not the same as due: a gateway that reports no expiry leaves
    # discovery to the ladder. The margin is the whole point, since acting at the
    # deadline itself is acting on a token that is already gone.
    [ -n "$G_SSO_EXPIRES_AT" ] && \
        [ "$G_SSO_EXPIRES_AT" -le $(( $(date +%s) + IBCP_SESSION_REFRESH_AHEAD )) ]
}


function _ibcp_wait_interval {
    # The only place G_LOGIN_FAILED and G_LOGIN_WAIT are read, so no branch can
    # forget them and poll a refused account every few seconds. A refusal belongs
    # to the account, not to the process, so its cooldown is the retry interval.
    if [ "$G_LOGIN_FAILED" = true ]; then
        printf '%s\n' "$IBCP_LOGIN_RETRY_INTERVAL"
        return 0
    fi
    printf '%s\n' "${G_LOGIN_WAIT:-$IBCP_LOGIN_POLL_INTERVAL}"
}


function _ibcp_recover {
    # The ladder, cheapest rung first. Revival is never gated by G_LOGIN_FAILED: a
    # refused password must not stop this container recovering a session it already
    # holds, and a revival cannot lock anything. Recycling is always last, because a
    # restart destroys the upstream session reauthenticate needs.
    #
    # Returns 0 when the session came back, 1 to keep the usual wait, 2 when the
    # rungs are exhausted and the gateway has to go. Never sleeps, so no rung can
    # hold up docker stop.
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

    if [ "$G_LOGIN_FAILED" = true ]; then
        _info "• logins are blocked, so only the revival was attempted ($G_RECOVERY_ATTEMPTS of $IBCP_RECOVERY_LIMIT) ...\n"
        return 1
    fi

    _info "• reviving the session did not help, logging in ...\n"
    _login_ibcp
    return 1
}


function _ibcp_note_unanswering {
    # A living JVM that stopped serving HTTP is indistinguishable from one that is
    # still starting, so the bound is what tells the two apart: a gateway that never
    # answers within IBCP_UNRESPONSIVE_LIMIT cycles is recycled the way a dead pid
    # is. Only probe state NOT_ANSWERING counts here. An EDGE_ERROR is a gateway that
    # answers while IB does not, and a 401 is a healthy gateway with nothing logged
    # in; recycling either would recycle straight through an IB outage.
    #
    # Returns 1 once the limit is reached, which is the caller's signal to tear the
    # gateway down. Never sleeps, so the waiting stays in the cycle where a docker
    # stop can interrupt it.
    G_UNANSWERING=$((G_UNANSWERING + 1))
    if [ "$G_UNANSWERING" -ge "$IBCP_UNRESPONSIVE_LIMIT" ]; then
        _err "• IB Client Portal has not answered for $G_UNANSWERING checks, will restart it ...\n"
        return 1
    fi
    _info "• gateway is not answering at $IBCP_URL yet ($G_UNANSWERING of $IBCP_UNRESPONSIVE_LIMIT) ...\n"
    return 0
}


function _ibcp_public_url {
    # The proxied address, which is what a client outside the container uses.
    printf '%s\n' "http://localhost:$IBCP_PORT"
}


function _ibcp_proxy_ok {
    # Any HTTP answer through the proxy proves the forward works, including the
    # 401 the gateway gives while nothing is logged in. An empty reply or a
    # refused connection is socat not forwarding, and never a session problem, so
    # this asks nothing of the session: no jar, no redirects, no body kept, and
    # the same endpoint the probe already uses rather than a new one to trust.
    local _code=''
    _code=$(curl -s --max-time "$IBCP_CURL_TIMEOUT" -o /dev/null \
        -w '%{http_code}' "$(_ibcp_public_url)/v1/api/iserver/auth/status")
    [ -n "$_code" ] && [ "$_code" != 000 ]
}


function _ibcp_check_proxy {
    # Only ever called from the AUTHENTICATED branch, the one moment the gateway
    # behind the proxy is known good. A dead forward is a forwarding problem: the
    # session is fine and stays fine, so this never returns non-zero and the cycle
    # never recycles a logged-in gateway over it.
    if [ "$IBCP_PORT" = off ] || [ "$IBCP_PORT" = "$IBCP_LISTEN_PORT" ]; then
        G_PROXY_STATE=off
        return 0
    fi

    if _ibcp_proxy_ok; then
        if [ "$G_PROXY_STATE" != ok ]; then
            _succeeded "• the published port is forwarding again at $(_ibcp_public_url)\n"
        fi
        G_PROXY_STATE=ok
        G_PROXY_FAILURES=0
        return 0
    fi

    # One attempt per cycle, bounded: a port something else is holding produces a
    # few error lines and then silence, not a restart storm.
    if [ "$IBCP_PROXY_LIMIT" -gt 0 ] && \
        [ "$G_PROXY_FAILURES" -ge "$IBCP_PROXY_LIMIT" ]; then
        return 0
    fi

    _err "• $IBCP_URL answers but $(_ibcp_public_url) does not, restarting the proxy ...\n"
    _restart_socat
    G_PROXY_FAILURES=$((G_PROXY_FAILURES + 1))
    if [ "$IBCP_PROXY_LIMIT" -gt 0 ] && \
        [ "$G_PROXY_FAILURES" -ge "$IBCP_PROXY_LIMIT" ]; then
        G_PROXY_STATE=unavailable
        _err "• the published port is unavailable after $G_PROXY_FAILURES restarts,\n"
        _err "  so $IBCP_URL is reachable only from inside the host.\n"
    else
        G_PROXY_STATE=restarting
    fi
    return 0
}
