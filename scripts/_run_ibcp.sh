function _maintenance_cycle {
    _info "• entered maintenance cycle\n"
    while true; do
        sleep 5
    done
}


function _generate_ibcp_conf {
    local _conf=''
    _conf="$(cat <<EOF
    ip2loc: "US"
    proxyRemoteSsl: true
    proxyRemoteHost: "https://api.ibkr.com"
    listenPort: $IB_LISTEN_PORT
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

    local _on_disk=''
    if [ -f "$IBCP_CONF_PATH" ]; then
        _on_disk=$(<"$IBCP_CONF_PATH")
    fi

    if [ "$_conf" = "$_on_disk" ]; then
        _info "  config at $IBCP_CONF_PATH is up to date (listenPort $IB_LISTEN_PORT)\n"
        return 0
    fi

    if ! printf '%s\n' "$_conf" >"$IBCP_CONF_PATH"; then
        _err "  unable to write config to $IBCP_CONF_PATH\n"
        return 1
    fi
    _succeeded "  wrote config to $IBCP_CONF_PATH (listenPort $IB_LISTEN_PORT)\n"
    return 0
}


function _run_ibcp {
MSG="---------------------------------------------------
 IB Client Portal Startup / $(date)
---------------------------------------------------
"
    _info "$MSG"

    _generate_ibcp_conf || return 1

    IBCP_ARGS="$IBCP_CONF_PATH"

    while true; do
        cd "$IBCP_DIR"
        "$IBCP_EXEC" $IBCP_ARGS &
        IBG_PID=$!
        _info "  pid: $IBG_PID\n"

        while true; do
            _maintenance_cycle
        done
    done
}
