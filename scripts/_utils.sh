function _info {
    local _po="${*//$'\n'/$'\n'$(tput setaf 6)}"
    printf '%b' "$(tput setaf 6)$_po$(tput setaf 7)"
}

function _succeeded {
    local _po="${*//$'\n'/$'\n'$(tput setaf 2)}"
    printf '%b' "$(tput setaf 2)$_po$(tput setaf 7)"
}

function _err {
    #printf "$*" >&2
    local _po="${*//$'\n'/$'\n'$(tput setaf 1)}"
    printf '%b' "$(tput setaf 1)$_po$(tput setaf 7)"
}

# Not for the supervising path, which waits only with _sleep: this one waits with
# a foreground sleep. Handy at a shell, where a gateway is starting by hand.
function _wait_for_pid {
    local _pid=''
    while [ ! -f $* ]; do sleep 0.25; done
    _pid=$(<$*)
    echo "$_pid"
}

function _sleep {
    local _seconds="${1:-0}"
    local _elapsed=0
    local _sleeper=''
    while [ "$_elapsed" -lt "$_seconds" ]; do
        # A foreground sleep blocks traps until it ends, so sleep in the
        # background and wait for that one process: wait is interruptible, and a
        # trapped signal (docker stop) is handled at once instead of a poll
        # interval later. The pid matters: a bare wait would also wait for the
        # gateway, which lives as long as the container, so no sleep in the
        # supervising loop would ever end.
        sleep 1 &
        _sleeper=$!
        if ! wait "$_sleeper"; then
            # Interrupted by a trapped signal, so stop waiting and let the
            # caller re-check its state.
            return 0
        fi
        _elapsed=$((_elapsed + 1))
    done
}

function _kill_process_tree {
    local _pid="$1"
    local _signal="${2:-TERM}"
    local _child=''
    for _child in $(pgrep -P "$_pid" 2>/dev/null); do
        _kill_process_tree "$_child" "$_signal"
    done
    kill -"$_signal" "$_pid" 2>/dev/null
}

# Unused: repeats a character, for the separators and rules a terminal would
# otherwise paint with tput.
function repl() {
    printf "$1"'%.s' $(eval "echo {1.."$(($2))"}")
}

