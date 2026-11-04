# Session state as the gateway's own status endpoint reports it. _run_ibcp.sh
# owns the process; everything here is about whether IB still serves traffic
# for the session that process holds, which is a different question and one a
# pid check cannot answer.

G_PROBE_CODE=''
G_PROBE_STATE=''
G_HTTP_CODE=''
G_PROBE_RC=''


function _ibcp_json_true {
    # Absent counts as false, so a body that never carried the field can only
    # ever read as not true, never as ready. No file at all counts the same way,
    # which also keeps grep from reading stdin and hanging a caller.
    if [ -z "$1" ] || [ ! -f "$1" ]; then
        return 1
    fi
    grep -qE "\"$2\"[[:space:]]*:[[:space:]]*true" "$1"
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
