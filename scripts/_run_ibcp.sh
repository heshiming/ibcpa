function _maintenance_cycle {
    _info "• entered maintenance cycle\n"
    while true; do
        sleep 5
    done
}


function _run_ibcp {
MSG="---------------------------------------------------
 IB Client Portal Startup / $(date)
---------------------------------------------------
"
    _info "$MSG"

    IBCP_ARGS="root/conf.ibcpa.yaml"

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
