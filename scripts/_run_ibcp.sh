G_RESPONSE=''


function _ibcp_request {
    local _method="$1"
    local _path="$2"
    shift 2

    local -a _args=(
        -sL --max-time "$IBCP_CURL_TIMEOUT"
        -b "$IBCP_COOKIE_JAR" -c "$IBCP_COOKIE_JAR"
        -o "$G_RESPONSE" -w '%{http_code}'
        -X "$_method"
    )
    if [ $# -gt 0 ]; then
        _args+=(-G)
    fi
    if [ "$_method" != GET ]; then
        # The edge in front of the remote host answers 411 Length Required
        # unless a body-less POST says so explicitly.
        _args+=(-H "Content-Length: 0")
    fi

    curl "${_args[@]}" "$IBCP_URL$_path" "$@"
}


function _ibcp_login_type_value {
    case "$1" in
        "Live Trading")  echo 1 ;;
        "Paper Trading") echo 2 ;;
        "")              echo '' ;;
        *)               return 1 ;;
    esac
}


function _check_login_args {
    local _ret=0
    if [ -z "$IB_USERNAME" ] || [ -z "$IB_PASSWORD" ]; then
        _err "• IB_USERNAME and IB_PASSWORD are required to log in automatically.\n"
        _err "• the gateway will start, but you have to log in through a browser.\n"
        _ret=1
    fi
    if ! _ibcp_login_type_value "$IB_LOGINTYPE" >/dev/null; then
        _err "• IB_LOGINTYPE must be exactly \"Live Trading\" or \"Paper Trading\" (got: $IB_LOGINTYPE).\n"
        _ret=1
    fi
    return $_ret
}


function _login_ibcp {
    local _login_type=''
    _login_type=$(_ibcp_login_type_value "$IB_LOGINTYPE")
    if [ $? -ne 0 ]; then
        _err "• IB_LOGINTYPE must be exactly \"Live Trading\" or \"Paper Trading\" (got: $IB_LOGINTYPE).\n"
        G_LOGIN_DISABLED=true
        return 1
    fi

    if [ ! -f "$IBCP_LOGIN_JAR" ]; then
        _err "• the login helper $IBCP_LOGIN_JAR is missing (java/build.sh builds it),\n"
        _err "  so only a browser login at $IBCP_URL is possible.\n"
        G_LOGIN_DISABLED=true
        return 1
    fi

    _info "• logging in as $IB_USERNAME (login type: ${IB_LOGINTYPE:-not specified}) ...\n"

    # The credentials go in on stdin: on the command line they would sit in the
    # process listing, and in a URL they would land in the gateway log.
    local _out=''
    local _rc=0
    G_LOGIN_ATTEMPTS=$((G_LOGIN_ATTEMPTS + 1))
    _out=$(printf '%s\n%s\n' "$IB_USERNAME" "$IB_PASSWORD" | \
        "$IBCP_JAVA_BIN" $IBCP_JAVA_OPTS -jar "$IBCP_LOGIN_JAR" \
            --url "$IBCP_URL" --login-type "$_login_type" --timeout "$IBCP_CURL_TIMEOUT" 2>&1)
    _rc=$?

    local _line=''
    while IFS= read -r _line; do
        [ -n "$_line" ] && _info "  $_line\n"
    done <<< "$_out"

    # Four answers, and only one of them is about the password. Exit 1 is IB
    # refusing the credentials (including its own reached_max_login_attempts), so
    # it is the only one that counts toward the cap. Exit 2 means the password was
    # accepted and a factor is wanted, which cannot lock anything further. Exit 3
    # means nothing was answered, which is not evidence of anything.
    case "$_rc" in
        0)
            _succeeded "• login accepted, waiting for the session to settle ...\n"
            _ibcp_note_login_ok ;;
        1)
            _err "• login was refused for $IB_USERNAME, see the helper lines above.\n"
            _ibcp_note_refusal ;;
        2)
            _ibcp_note_second_factor ;;
        *)
            _err "• login did not complete (login helper exit $_rc), see the helper lines above.\n"
            _ibcp_note_unknown ;;
    esac

    # Ask last, so the flag the log lines and the state file report is the answer
    # for the outcome that just happened rather than the one before it.
    _ibcp_login_blocked
    [ "$_rc" = 0 ]
}


function _ibcp_is_running {
    local _state=''
    _state=$(ps -p "$1" -o state= 2>/dev/null | tr -d '[:space:]')
    case "$_state" in
        ""|Z*) return 1 ;;
    esac
    return 0
}


function _kill_ibcp {
    if [ -z "$IBG_PID" ]; then
        return 0
    fi

    if ! _ibcp_is_running "$IBG_PID"; then
        IBG_PID=''
        return 0
    fi

    _info "• stopping IB Client Portal (pid $IBG_PID) ...\n"
    _kill_process_tree "$IBG_PID" TERM

    local _waited=0
    while _ibcp_is_running "$IBG_PID" && [ $_waited -lt 10 ]; do
        sleep 1
        _waited=$((_waited + 1))
    done
    if _ibcp_is_running "$IBG_PID"; then
        _kill_process_tree "$IBG_PID" KILL
    fi

    IBG_PID=''
}


function _cleanup_ibcp {
    trap - INT TERM HUP EXIT
    _kill_ibcp
    if [ -n "$G_RESPONSE" ]; then
        rm -f "$G_RESPONSE"
    fi
}


function _shutdown_ibcp {
    _cleanup_ibcp
    exit 130
}


function _maintenance_cycle {
    _info "• entered maintenance cycle\n"
    _sleep 2

    # One probe, one branch, one wait per cycle: each branch sets _wait and the loop
    # sleeps it at the bottom, where a docker stop can interrupt it.
    # One wait per cycle. A branch that knows better sets _wait itself; the rest
    # get the pacing asked for at the bottom, after the branch ran, which is what
    # lets a refusal's cooldown apply to the cycle that earned it.
    local _wait=''
    local _rc=0
    while true; do
        if ! _ibcp_is_running "$IBG_PID"; then
            _info "• IB Client Portal is no longer running, will restart ...\n"
            return 1
        fi

        # The probe runs whatever the login pacing says: a refused password stops
        # this container spending more passwords, it does not stop it looking.
        _ibcp_probe
        _wait=''

        case "$G_PROBE_STATE" in
            AUTHENTICATED)
                _ibcp_mark_ready
                _wait="$IBCP_SESSION_POLL_INTERVAL"
                # Ready and about to expire is the one state the probe cannot see:
                # auth/status says authenticated right up to the cycle where it
                # stops saying it. The countdown turns that drop into an event with
                # a time on it, and the revival is the same call the ladder uses,
                # so nothing here spends a credential. The act measures itself: a
                # revival that leaves the lifetime where it was is asked once and
                # then retired, because a call repeated every poll that changes
                # nothing is log noise over a session that is working fine.
                _ibcp_session_deadline
                _ibcp_refresh_session
                # Ready is also the only moment "the gateway answers and the
                # published port does not" means the proxy rather than the
                # session, so the forward is looked at here and nowhere else.
                _ibcp_check_proxy ;;
            NO_SESSION)
                # IB's 401: nothing to revive, so straight to the handshake, when
                # the handshake is allowed to run at all. A gateway that is not
                # answering never reaches this branch, which is what keeps an
                # attempt that cannot possibly be accepted off the counters.
                _ibcp_mark_unusable
                if _ibcp_login_blocked; then
                    _ibcp_report_login_stopped
                else
                    _login_ibcp
                fi ;;
            COMPETING)
                # Another client holds the login, and no rung clears that hold on
                # its own. The logout does, and disconnects whoever held it, which is
                # why the operator can turn it off.
                _ibcp_mark_unusable
                if [ "$IBCP_LOGOUT_ON_COMPETING" = true ]; then
                    if _ibcp_clear_competing; then
                        _ibcp_reauthenticate || _login_ibcp
                    else
                        # A second gateway on these credentials is an operator
                        # problem, not a retry problem, so back off instead of
                        # hammering. _wait is set for this cycle as well as
                        # G_LOGIN_WAIT for later ones: this branch decided the
                        # back-off, and a login cooldown still running would
                        # otherwise be the shorter wait.
                        _err "• the competing session is still there after logging out.\n"
                        _err "  if another gateway or terminal is logged in as $IB_USERNAME,\n"
                        _err "  this will not resolve on its own.\n"
                        G_LOGIN_WAIT="$IBCP_LOGIN_RETRY_INTERVAL"
                        _wait="$G_LOGIN_WAIT"
                    fi
                else
                    _err "• a competing session holds the login, and clearing it is disabled,\n"
                    _err "  so only a browser login at $IBCP_URL can fix this.\n"
                    G_LOGIN_WAIT="$IBCP_LOGIN_RETRY_INTERVAL"
                    _wait="$G_LOGIN_WAIT"
                fi ;;
            NOT_ANSWERING)
                # The bound on a JVM that answers nothing. A kill is required here,
                # unlike the dead-pid exit above: _run_ibcp only ever starts a
                # gateway, so a living JVM being replaced would keep the listen port
                # and every restart after it would fail to bind. The short interval
                # applies even to a blocked login, so the counter keeps a predictable
                # clock.
                _ibcp_mark_unusable
                _rc=0
                _ibcp_note_unanswering || _rc=$?
                if [ "$_rc" = 1 ]; then
                    _kill_ibcp
                    return 1
                fi
                _wait="$IBCP_LOGIN_POLL_INTERVAL" ;;
            *)
                # NOT_AUTHENTICATED, NOT_CONNECTED, EDGE_ERROR and anything newer:
                # a session worth pulling back, so the ladder runs.
                _ibcp_mark_unusable
                _rc=0
                _ibcp_recover || _rc=$?
                if [ "$_rc" = 2 ]; then
                    # Not optional: _run_ibcp only starts gateways, so a living JVM
                    # would keep the listen port and the restart would spin.
                    _kill_ibcp
                    return 1
                fi
                if [ "$_rc" = 0 ]; then
                    _wait="$IBCP_SESSION_POLL_INTERVAL"
                fi ;;
        esac

        if [ -z "$_wait" ]; then
            _wait="$(_ibcp_wait_interval)"
        fi
        # Every branch, before the wait, so the file is as fresh as the last probe
        # and goes stale by itself if this loop ever stops.
        _write_state_file
        _sleep "$_wait"
    done
}


function _write_conf_text {
    if printf '%s\n' "$2" >"$1" 2>/dev/null; then
        return 0
    fi
    printf '%s\n' "$2" | sudo tee "$1" >/dev/null 2>&1
}


function _generate_ibcp_conf {
    case "$IBCP_CONF_PATH" in
        /*)  IBCP_CONF_ABS="$IBCP_CONF_PATH" ;;
        *)   IBCP_CONF_ABS="$IBCP_DIR/$IBCP_CONF_PATH" ;;
    esac

    # The gateway only reads a real file inside its own tree: bin/run.sh turns
    # the argument into "--conf ../ARG", and anything outside $IBCP_DIR (or a
    # symlink to it) fails to load. Keep a loadable copy when asked for a config
    # elsewhere.
    IBCP_GATEWAY_CONF="$IBCP_DIR/root/$IBCP_CONF_NAME"
    case "$IBCP_CONF_ABS" in
        "$IBCP_DIR"/*) IBCP_GATEWAY_CONF="$IBCP_CONF_ABS" ;;
    esac
    IBCP_CONF_ARG="${IBCP_GATEWAY_CONF#"$IBCP_DIR"/}"

    local _conf=''
    _conf="$(cat <<EOF
    ip2loc: "US"
    proxyRemoteSsl: true
    proxyRemoteHost: "https://api.ibkr.com"
    listenPort: $IBCP_LISTEN_PORT
    listenSsl: false
    ccp: false
    svcEnvironment: "v1"
    authDelay: 3000
    portalBaseURL: ""
    serverOptions:
        blockedThreadCheckInterval: 1000000
        eventLoopPoolSize: 20
        workerPoolSize: 20
        maxWorkerExecuteTime: 100
        internalBlockingPoolSize: 20
    cors:
        origin.allowed: "*"
        allowCredentials: false
    webApps:
        - name: "demo"
          index: "index.html"
    ips:
      allow:
        - 192.*
        - 131.216.*
        - 127.0.0.1
      deny:
        - 212.90.324.10
EOF
)"

    local -a _conf_files=("$IBCP_CONF_ABS")
    if [ "$IBCP_GATEWAY_CONF" != "$IBCP_CONF_ABS" ]; then
        _conf_files+=("$IBCP_GATEWAY_CONF")
    fi

    local _file=''
    local _text=''
    local _changed=''
    for _file in "${_conf_files[@]}"; do
        _text=''
        if [ -f "$_file" ]; then
            _text=$(<"$_file")
        fi
        if [ "$_text" != "$_conf" ]; then
            _changed=true
        fi
    done

    if [ -z "$_changed" ]; then
        _info "  config at ${_conf_files[*]} is up to date (listenPort $IBCP_LISTEN_PORT)\n"
        return 0
    fi

    for _file in "${_conf_files[@]}"; do
        if ! _write_conf_text "$_file" "$_conf"; then
            _err "  unable to write config to $_file\n"
            return 1
        fi
    done
    _succeeded "  wrote config to ${_conf_files[*]} (listenPort $IBCP_LISTEN_PORT)\n"
    if [ "${#_conf_files[@]}" -gt 1 ]; then
        _info "  the gateway reads $IBCP_GATEWAY_CONF\n"
    fi
    return 0
}


function _run_ibcp {
MSG="---------------------------------------------------
 IB Client Portal Startup / $(date)
---------------------------------------------------
"
    _info "$MSG"

    if ! _check_login_args; then
        G_LOGIN_DISABLED=true
    fi

    _generate_ibcp_conf || return 1

    IBCP_ARGS="$IBCP_CONF_ARG"
    G_RESPONSE=$(mktemp)
    IBG_PID=''
    trap _shutdown_ibcp INT TERM HUP
    trap _cleanup_ibcp EXIT

    while true; do
        cd "$IBCP_DIR"
        "$IBCP_EXEC" $IBCP_ARGS &
        IBG_PID=$!
        _info "  pid: $IBG_PID\n"

        _maintenance_cycle

        # The gateway is being replaced, so everything that described its session
        # goes with it. The login pacing deliberately survives: the cooldown and
        # the refusal count belong to the account, not to the process.
        G_READY_REPORTED=''
        G_RECOVERY_ATTEMPTS=0
        G_UNANSWERING=0
        G_SESSION_COOKIE=''
        G_SSO_EXPIRES_AT=''
        G_SSO_SECONDS_LEFT=''
        G_SESSION_ID=''
        # A replacement gateway is a new session to measure, so the verdict about
        # whether a revival extends anything gets another chance to be wrong, and
        # the countdown's memory goes with it so the new session is named once.
        G_REFRESH_INEFFECTIVE=''
        G_LOGGED_SESSION_ID=''
        G_LOGGED_DEADLINE_AT=''
        G_LOGGED_LOW=''
    done
}
