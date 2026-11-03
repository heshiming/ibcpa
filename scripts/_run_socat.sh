source $(dirname "$BASH_SOURCE")/_env.sh
source $(dirname "$BASH_SOURCE")/_utils.sh

function _run_socat {
    if [ "$IBCP_PORT" = off ] || [ "$IBCP_PORT" = "$IBCP_LISTEN_PORT" ]; then
        _info "• no proxy configured, the gateway stays on localhost:$IBCP_LISTEN_PORT\n"
        return 0
    fi

    if [ ! -x /usr/bin/socat ]; then
        _err "• socat is missing, so $IBCP_URL is only reachable from inside the host.\n"
        return 1
    fi

    local _args="TCP-LISTEN:$IBCP_PORT,fork,reuseaddr TCP:localhost:$IBCP_LISTEN_PORT,forever,shut-down"
    _info "• starting socat (socat $_args) ...\n"
    sudo /usr/sbin/start-stop-daemon --start --oknodo --pidfile "$SOCAT_PIDFILE" \
        --make-pidfile --background --exec /usr/bin/socat -- $_args

    # $(<file 2>/dev/null) yields nothing in bash, so the pid is read with cat.
    local _pid=''
    local _trial=0
    while [ "$_trial" -lt 20 ]; do
        _pid=$(cat "$SOCAT_PIDFILE" 2>/dev/null)
        if [ -n "$_pid" ]; then
            _info "  pid: $_pid\n"
            return 0
        fi
        sleep 0.1
        _trial=$((_trial + 1))
    done

    _err "• the proxy did not start, so $IBCP_URL is only reachable from inside the host.\n"
    return 1
}
