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
# What the last tickle said the lifetime was, in seconds. The deadline above is
# anchored to this clock at the moment of the read, so it cannot say whether a
# call moved anything: only the lifetime IB reported can.
G_SSO_SECONDS_LEFT=''
# True once a refresh has been measured to leave that lifetime where it was,
# which retires the ask for this gateway rather than repeating it every poll.
G_REFRESH_INEFFECTIVE=''
# What the log already said about the countdown: the session it named, when it
# named it, and whether the window was already inside the refresh margin at that
# point. A countdown is a state, so only its edges are worth a line, and these three
# are what make a reading recognisable as one rather than as news.
G_LOGGED_SESSION_ID=''
G_LOGGED_DEADLINE_AT=''
G_LOGGED_LOW=''
# Login pacing, kept apart on purpose: only IB refusing the credentials counts
# toward the cap, because only that can lock the account. They live in the
# supervising shell, not in the gateway, so a recycle cannot reset them and a
# cooldown is a deadline rather than something a restart can fall behind.
#
# G_LOGIN_FAILED is what _ibcp_login_blocked answered last time it was asked: the
# log lines and the state file read the answer, the code reads the function.
G_LOGIN_FAILED=''
G_LOGIN_DISABLED=''
G_LOGIN_REFUSALS=0
G_LOGIN_ATTEMPTS=0
G_LOGIN_COOLDOWN=''
G_LOGIN_COOLDOWN_UNTIL=''
# What the last login outcome, or a competing clear that did not work, asked the
# loop to wait before it looks again.
G_LOGIN_WAIT=''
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
    # announces itself again. So is the countdown's memory: a session that came back
    # is worth naming once more even when it came back with the same id.
    G_READY_REPORTED=''
    G_LOGGED_SESSION_ID=''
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
    G_SSO_SECONDS_LEFT=''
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
    G_SSO_SECONDS_LEFT=$(( _ms / 1000 ))
    G_SSO_EXPIRES_AT=$(( $(date +%s) + G_SSO_SECONDS_LEFT ))
    _ibcp_report_deadline
    return 0
}


function _ibcp_report_deadline {
    # The countdown is a state rather than an event, so what reaches the log is its
    # edges and one pulse: a session this shell has not named yet, the moment the
    # window is small enough that the refresh margin is the interesting fact about
    # it, and at most one repetition per IBCP_SESSION_LOG_INTERVAL for anyone who
    # reads the log as a heartbeat. What does not reach it is the run-down in
    # between, which over a live paper account was a line every poll for an hour:
    # sixty lines of the same window read a minute poorer, in a session that was
    # working. What the window is right now is sso_expires_at in the state file,
    # which is where that question belongs.
    local _now=''
    local _low=''
    local _report=false

    _now=$(date +%s)
    if [ "$IBCP_SESSION_REFRESH_AHEAD" -gt 0 ] && \
        [ -n "$G_SSO_EXPIRES_AT" ] && \
        [ "$G_SSO_EXPIRES_AT" -le $(( _now + IBCP_SESSION_REFRESH_AHEAD )) ]; then
        _low=true
    fi
    if [ "$_low" != true ] && [ "$G_LOGGED_LOW" = true ]; then
        # A longer window than the one last reported, so the next run-down is news
        # again even when the session kept its id.
        G_LOGGED_LOW=''
    fi

    if [ "$G_SESSION_ID" != "$G_LOGGED_SESSION_ID" ]; then
        _report=true
    elif [ "$_low" = true ] && [ "$G_LOGGED_LOW" != true ]; then
        _report=true
    elif [ "$IBCP_SESSION_LOG_INTERVAL" -gt 0 ] && [ -n "$G_LOGGED_DEADLINE_AT" ] && \
        [ $(( _now - G_LOGGED_DEADLINE_AT )) -ge "$IBCP_SESSION_LOG_INTERVAL" ]; then
        _report=true
    fi

    if [ "$_report" != true ]; then
        return 0
    fi

    _info "• session ${G_SESSION_ID:-unknown} expires in ${G_SSO_SECONDS_LEFT}s\n"
    G_LOGGED_SESSION_ID="$G_SESSION_ID"
    G_LOGGED_DEADLINE_AT="$_now"
    if [ "$_low" = true ]; then
        G_LOGGED_LOW=true
    fi
    return 0
}


function _ibcp_refresh_due {
    # No deadline is not the same as due: a gateway that reports no expiry leaves
    # discovery to the ladder. The margin is the whole point, since acting at the
    # deadline itself is acting on a token that is already gone, and it has to sit
    # inside the lifetime it anticipates: a margin wider than the whole countdown
    # makes every ready cycle due, which is a revival asked every poll.
    [ -n "$G_SSO_EXPIRES_AT" ] || return 1
    if [ "$G_REFRESH_INEFFECTIVE" = true ]; then
        return 1
    fi
    [ "$G_SSO_EXPIRES_AT" -le $(( $(date +%s) + IBCP_SESSION_REFRESH_AHEAD )) ]
}


function _ibcp_refresh_session {
    # The one act the countdown can ask for, and the measurement of whether it
    # bought anything. Over a live paper account the lifetime ran down to under a
    # minute again and again for an hour, and the revival was accepted every single
    # cycle without once moving it: the next read was the previous reading less the
    # seconds since it. A call that changes nothing is not a refresh, so the first
    # one is measured against the lifetime it was asked to stretch, and a result
    # showing no gain retires the ask for this gateway and says so once.
    #
    # The lifetime is read again here rather than next cycle so the comparison is
    # about this call: a window re-anchoring at its own deadline ten minutes later
    # must not be credited to a call made now. Nothing is lost by asking twice
    # either way, since a refresh that worked returns a lifetime far larger than
    # the one it was asked for, and no clock drift explains that away.
    local _asked=''

    if ! _ibcp_refresh_due; then
        return 0
    fi

    _info "• refreshing the session ahead of expiry (${G_SSO_SECONDS_LEFT}s of lifetime left) ...\n"
    _asked="$G_SSO_SECONDS_LEFT"
    _ibcp_reauthenticate
    _ibcp_session_deadline

    if [ -z "$G_SSO_SECONDS_LEFT" ]; then
        # No second reading, so nothing was measured and the ask stays allowed. A
        # revival that took the session with it lands here too, and the next probe
        # reports that in full.
        return 0
    fi
    if [ "$G_SSO_SECONDS_LEFT" -le "$_asked" ]; then
        G_REFRESH_INEFFECTIVE=true
        _err "• reauthenticate was accepted but the lifetime did not grow: ${_asked}s before, ${G_SSO_SECONDS_LEFT}s after,\n"
        _err "  so ahead-of-expiry refreshing stops for this gateway and a real drop is left to the ladder.\n"
        return 0
    fi

    # The one moment the countdown is worth naming outside its own edges: this call
    # is why it grew, the two numbers are the measurement, and the cycle's reporting
    # stays quiet from here until the new window runs down.
    _succeeded "• the lifetime went from ${_asked}s to ${G_SSO_SECONDS_LEFT}s\n"
    return 0
}


function _ibcp_login_capped {
    # True when another handshake would be spent against a stop already in
    # effect: either nothing can be logged in at all (no credentials, no helper,
    # an unusable login type), or IB has refused this password often enough that
    # only a human, in a browser, should decide to try again.
    if [ "$G_LOGIN_DISABLED" = true ]; then
        return 0
    fi
    [ "$IBCP_LOGIN_MAX_ATTEMPTS" -gt 0 ] && \
        [ "$G_LOGIN_REFUSALS" -ge "$IBCP_LOGIN_MAX_ATTEMPTS" ]
}


function _ibcp_login_blocked {
    # The one question the pacing answers, and the only writer of G_LOGIN_FAILED,
    # so a cooldown that has run out cannot leave the flag stuck set. It gates
    # handshakes and nothing else: the revival carries no password, so it can
    # neither lock an account nor be worth blocking, and a container that got a
    # password wrong once still recovers the sessions it already holds.
    if _ibcp_login_capped; then
        G_LOGIN_FAILED=true
        return 0
    fi
    if [ -n "$G_LOGIN_COOLDOWN_UNTIL" ] && \
        [ "$(date +%s)" -lt "$G_LOGIN_COOLDOWN_UNTIL" ]; then
        G_LOGIN_FAILED=true
        return 0
    fi
    G_LOGIN_FAILED=''
    return 1
}


function _ibcp_login_cap_text {
    if [ "$IBCP_LOGIN_MAX_ATTEMPTS" -gt 0 ]; then
        printf '%s\n' "$IBCP_LOGIN_MAX_ATTEMPTS"
    else
        printf '%s\n' 'no cap'
    fi
}


function _ibcp_note_login_ok {
    # An accepted handshake ends the streak, the cooldown, and the reason to be
    # quiet about either.
    G_LOGIN_REFUSALS=0
    G_LOGIN_ATTEMPTS=0
    G_LOGIN_COOLDOWN=''
    G_LOGIN_COOLDOWN_UNTIL=''
    G_LOGIN_WAIT="$IBCP_LOGIN_POLL_INTERVAL"
}


function _ibcp_note_refusal {
    # IB refused the credentials, which is the one outcome that can lock the
    # account and so the only one that counts. The wait doubles from
    # IBCP_LOGIN_RETRY_INTERVAL to IBCP_LOGIN_RETRY_MAX: a growing pause rather
    # than a hammer, and never silence.
    G_LOGIN_REFUSALS=$((G_LOGIN_REFUSALS + 1))

    if _ibcp_login_capped; then
        # Said once, then quiet: the revival keeps running every cycle whatever
        # this says, so the container still recovers what it holds.
        _err "• $G_LOGIN_REFUSALS refusals for $IB_USERNAME, so automated login stops.\n"
        _err "  log in through a browser at $IBCP_URL to reset IB's counter, then restart this container.\n"
        G_LOGIN_COOLDOWN_UNTIL=''
        G_LOGIN_WAIT="$IBCP_LOGIN_RETRY_INTERVAL"
        return
    fi

    G_LOGIN_COOLDOWN="${G_LOGIN_COOLDOWN:-$IBCP_LOGIN_RETRY_INTERVAL}"
    if [ "$G_LOGIN_REFUSALS" -gt 1 ]; then
        G_LOGIN_COOLDOWN=$(( G_LOGIN_COOLDOWN * 2 ))
        if [ "$IBCP_LOGIN_RETRY_MAX" -gt 0 ] && \
            [ "$G_LOGIN_COOLDOWN" -gt "$IBCP_LOGIN_RETRY_MAX" ]; then
            G_LOGIN_COOLDOWN="$IBCP_LOGIN_RETRY_MAX"
        fi
    fi
    G_LOGIN_COOLDOWN_UNTIL=$(( $(date +%s) + G_LOGIN_COOLDOWN ))
    G_LOGIN_WAIT="$G_LOGIN_COOLDOWN"
    _err "• not retrying login for $G_LOGIN_COOLDOWN s (refusal $G_LOGIN_REFUSALS of $(_ibcp_login_cap_text)) to avoid locking the account.\n"
}


function _ibcp_note_second_factor {
    # IB accepted the password, so this is not a refusal and counts as nothing.
    # Nothing here can supply a factor either, so the wait is long and fixed, and
    # a browser is the only way through.
    G_LOGIN_WAIT="$IBCP_2FA_RETRY_INTERVAL"
    _err "• IB accepted the password for $IB_USERNAME but wants a second factor,\n"
    _err "  so only a browser login at $IBCP_URL can continue, not before $IBCP_2FA_RETRY_INTERVAL s.\n"
}


function _ibcp_note_unknown {
    # The helper could not tell what happened, which is no evidence about the
    # password at all: it counts as an attempt, so the wait grows to the retry
    # interval and stops there, and it never counts toward the cap.
    local _wait=$(( IBCP_LOGIN_POLL_INTERVAL * G_LOGIN_ATTEMPTS ))
    if [ "$_wait" -gt "$IBCP_LOGIN_RETRY_INTERVAL" ]; then
        _wait="$IBCP_LOGIN_RETRY_INTERVAL"
    fi
    G_LOGIN_WAIT="$_wait"
}


function _ibcp_report_login_stopped {
    # Why nothing was attempted, said in the branch that would have attempted it.
    # A cap is an operator problem and names the fix; a cooldown is a clock.
    if [ "$G_LOGIN_DISABLED" = true ]; then
        _info "• nothing can log in automatically here, so only a browser login at $IBCP_URL is possible ...\n"
    elif _ibcp_login_capped; then
        _err "• automated login is stopped after $G_LOGIN_REFUSALS refusals, so only a browser login at $IBCP_URL can fix this ...\n"
    else
        _info "• logins are cooling down, so nothing was attempted ...\n"
    fi
}


function _ibcp_wait_interval {
    # The only place the pacing is read, so no branch can forget it and poll a
    # refused account every few seconds. Asking it also refreshes G_LOGIN_FAILED,
    # which is how a cooldown that has run out stops being reported as one.
    if _ibcp_login_blocked; then
        if _ibcp_login_capped; then
            printf '%s\n' "$IBCP_LOGIN_RETRY_INTERVAL"
            return 0
        fi
        local _left=$(( G_LOGIN_COOLDOWN_UNTIL - $(date +%s) ))
        if [ "$_left" -gt 0 ]; then
            printf '%s\n' "$_left"
            return 0
        fi
    fi
    printf '%s\n' "${G_LOGIN_WAIT:-$IBCP_LOGIN_POLL_INTERVAL}"
}


function _ibcp_recover {
    # The ladder, cheapest rung first. Revival is never gated by the login pacing:
    # a refused password must not stop this container recovering a session it
    # already holds, and a revival cannot lock anything. Recycling is always last,
    # because a restart destroys the upstream session reauthenticate needs.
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

    if _ibcp_login_blocked; then
        # The revival still ran, and still runs every cycle: it carries no
        # password, so neither a cooldown nor the cap can make it the wrong thing
        # to try on a session this container already holds.
        _info "• logins are blocked, so only the revival was attempted ($G_RECOVERY_ATTEMPTS of $IBCP_RECOVERY_LIMIT) ...\n"
        _ibcp_report_login_stopped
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


function _ibcp_refresh_state_text {
    # How the ahead-of-expiry refresh stands, since "why has nothing been revived"
    # is a question with three answers and the log only holds one of them.
    if [ "$IBCP_SESSION_REFRESH_AHEAD" -le 0 ]; then
        printf '%s\n' 'off'
        return 0
    fi
    if [ "$G_REFRESH_INEFFECTIVE" = true ]; then
        printf '%s\n' 'ineffective'
        return 0
    fi
    printf '%s\n' 'armed'
}


function _write_state_file {
    # Publish what this cycle knows, so "is it logged in right now?" is a file
    # read rather than a log search. Through a temp name and moved, so a
    # healthcheck arriving mid-write never reads a half file. Everything here is
    # safe to publish: state words, codes, a pid, an account-free session id.
    # Never a body, a cookie, a username, or anything from IB_PASSWORD.
    #
    # A cycle that cannot write the file is still a working cycle, hence the &&
    # with no else.
    local _tmp="$IBCP_HEALTH_FILE.tmp"
    local _stopped=false
    if _ibcp_login_blocked; then
        _stopped=true
    fi

    {
        printf 'updated=%s\n'        "$(date +%s)"
        printf 'status=%s\n'         "$G_PROBE_STATE"
        printf 'http=%s\n'           "$G_HTTP_CODE"
        printf 'session=%s\n'        "${G_SESSION_ID:-unknown}"
        printf 'sso_expires_at=%s\n' "${G_SSO_EXPIRES_AT:-}"
        printf 'login_refusals=%s\n' "$G_LOGIN_REFUSALS"
        printf 'login_stopped=%s\n'  "$_stopped"
        printf 'gateway_pid=%s\n'    "$IBG_PID"
        printf 'proxy=%s\n'          "$G_PROXY_STATE"
        printf 'refresh=%s\n'        "$(_ibcp_refresh_state_text)"
    } >"$_tmp" 2>/dev/null && mv -f "$_tmp" "$IBCP_HEALTH_FILE"
}
