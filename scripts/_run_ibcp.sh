G_RESPONSE=''
G_LOGIN_OK=''
G_LOGIN_FAILED=''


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


function _ibcp_login_needed {
    # http://localhost:PORT/ serves IB's SSO login page while no session
    # exists; the authenticated portal page carries a different title.
    local _code=''
    _code=$(_ibcp_request GET /)
    if [ "$_code" = 200 ] && grep -qE '<title>Login</title>|loginformWrapper' "$G_RESPONSE"; then
        return 0
    fi

    _code=$(_ibcp_request GET /v1/api/online-session/state)
    if [ "$_code" = 401 ]; then
        return 0
    elif [ "$_code" = 200 ]; then
        return 1
    fi
    return 2
}


function _login_ibcp {
    local _login_type=''
    _login_type=$(_ibcp_login_type_value "$IB_LOGINTYPE")
    if [ $? -ne 0 ]; then
        _err "• IB_LOGINTYPE must be exactly \"Live Trading\" or \"Paper Trading\" (got: $IB_LOGINTYPE).\n"
        G_LOGIN_FAILED=true
        return 1
    fi

    local -a _credentials=(
        --data-urlencode "user=$IB_USERNAME"
        --data-urlencode "password=$IB_PASSWORD"
    )
    if [ -n "$_login_type" ]; then
        _credentials+=(--data-urlencode "login_type=$_login_type")
    fi

    _info "• logging in as $IB_USERNAME (login type: ${IB_LOGINTYPE:-not specified}) ...\n"

    local _code=''
    _code=$(_ibcp_request POST /v1/api/online-session/formlogin "${_credentials[@]}")
    local _body=$(<"$G_RESPONSE")

    case "$_code" in
        200|201|204)
            if printf '%s' "$_body" | grep -qiE 'pending2fa|second.?factor'; then
                _err "• login needs a second factor, which this manager cannot supply:\n"
                _err "  $_body\n"
                G_LOGIN_FAILED=true
                return 1
            fi
            _succeeded "• login accepted, waiting for the session to settle ...\n"
            G_LOGIN_WAIT="$IBCP_LOGIN_POLL_INTERVAL"
            return 0 ;;
        401|403)
            _err "• login was rejected for $IB_USERNAME (HTTP $_code): $_body\n"
            _err "• not retrying for $IBCP_LOGIN_RETRY_INTERVAL s to avoid locking the account.\n"
            G_LOGIN_FAILED=true
            return 1 ;;
    esac

    _err "• login attempt failed (HTTP $_code): $_body\n"
    G_LOGIN_WAIT="$IBCP_SESSION_POLL_INTERVAL"
    return 1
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
    sleep 2
    while true; do
        if ! _ibcp_is_running "$IBG_PID"; then
            _info "• IB Client Portal is no longer running, will restart ...\n"
            return 1
        fi

        if [ "$G_LOGIN_FAILED" != true ]; then
            _ibcp_login_needed
            case $? in
                0)
                    if [ "$G_LOGIN_OK" = true ]; then
                        _info "• the session expired, logging in again ...\n"
                    fi
                    G_LOGIN_OK=''
                    _login_ibcp ;;
                1)
                    if [ "$G_LOGIN_OK" != true ]; then
                        _succeeded "• session is authenticated, gateway is ready at $IBCP_URL\n"
                        G_LOGIN_OK=true
                    fi ;;
                *)
                    _info "• gateway is not answering at $IBCP_URL yet ...\n" ;;
            esac
        fi

        if [ "$G_LOGIN_OK" = true ]; then
            sleep "$IBCP_SESSION_POLL_INTERVAL"
        elif [ "$G_LOGIN_FAILED" = true ]; then
            sleep "$IBCP_LOGIN_RETRY_INTERVAL"
        else
            sleep "${G_LOGIN_WAIT:-$IBCP_LOGIN_POLL_INTERVAL}"
        fi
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
        G_LOGIN_FAILED=true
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
    done
}
