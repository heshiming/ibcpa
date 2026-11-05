#!/bin/bash
# Dev only: run_case.sh NAME [SECONDS] drive one scenario end to end and check
# what the loop logged. Prints PASS and exits 0, or FAIL and exits 1.
#
# The assertions live in cases/NAME.expected, one per line:
#
#   must: the session was revived without logging in
#   must-once: login was refused
#   must-not: not-a-real-password
#   state: status=AUTHENTICATED
#
# state: reads the file the cycle publishes for scripts/health.sh rather than the
# log, since that file is what an operator and a healthcheck look at.
#
# The must-not lines that name the password are the reason for a pattern file
# rather than a hand-typed grep: every case re-asserts that the secret never
# reached the log, which is the rule that is easiest to regress.
#
# A case may also carry cases/NAME.env, sourced here before the loop starts, for
# what a scenario cannot express: FAKE_SCENARIO, FAKE_LOGIN_RC, FAKE_LOGIN_HANG,
# and any IBCP_* interval.

SUPPORT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

CASE="${1:?usage: run_case.sh NAME [SECONDS]}"
RUN_FOR="${2:-30}"
EXPECTED="$SUPPORT_DIR/cases/$CASE.expected"
CASE_ENV="$SUPPORT_DIR/cases/$CASE.env"
SCENARIO="${FAKE_SCENARIO:-$CASE}"

if [ ! -f "$EXPECTED" ]; then
    echo "run_case.sh: no expectations at $EXPECTED" >&2
    exit 2
fi

if [ -f "$CASE_ENV" ]; then
    # set -a, because the point of the file is what the loop and the fake login
    # helper inherit: FAKE_LOGIN_RC is worthless if it stops at this shell.
    set -a
    . "$CASE_ENV"
    set +a
    SCENARIO="${FAKE_SCENARIO:-$CASE}"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ibcpa-case-$CASE.XXXXXX")"
LOG="$WORK/log"
GW_LOG="$WORK/gateway.log"
STATE_FILE="$WORK/gateway/state"

# A free port from the OS, so a case never collides with a real gateway or with
# another case. The fake gets the same port the loop is told to poll, which is
# the point: the loop's own curl is what is being tested.
PORT=$(python3 -c 'import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()')
if [ -z "$PORT" ]; then
    echo "run_case.sh: could not get a free port (python3 is required)" >&2
    exit 2
fi

kill_tree() {
    local _pid="$1" _child
    for _child in $(pgrep -P "$_pid" 2>/dev/null); do
        kill_tree "$_child"
    done
    kill "$_pid" 2>/dev/null
}

cleanup() {
    if [ -n "${CYCLE:-}" ]; then
        kill_tree "$CYCLE"
    fi
    if [ -n "${GW:-}" ]; then
        kill "$GW" 2>/dev/null
    fi
}

python3 "$SUPPORT_DIR/fake_gateway.py" "$PORT" "$SCENARIO" \
    "$SUPPORT_DIR/scenarios" >"$GW_LOG" 2>&1 &
GW=$!

# The control endpoint, not the probe: polling auth/status here would spend a
# poll of the scenario's timeline before the loop ever started.
trial=0
while [ "$trial" -lt 50 ]; do
    if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$PORT/__ctl/tick"; then
        break
    fi
    if ! kill -0 "$GW" 2>/dev/null; then
        echo "run_case.sh: the fake gateway died on startup:" >&2
        cat "$GW_LOG" >&2
        exit 2
    fi
    sleep 0.2
    trial=$((trial + 1))
done

export FAKE_PORT="$PORT"
export DEV_DIR="$WORK/gateway"
bash "$SUPPORT_DIR/drive.sh" >"$LOG" 2>&1 &
CYCLE=$!

sleep "$RUN_FOR"
TICK=$(curl -s --max-time 2 "http://127.0.0.1:$PORT/__ctl/tick" 2>/dev/null)
cleanup
wait "$CYCLE" 2>/dev/null
wait "$GW" 2>/dev/null

printf 'case: %s (scenario %s, %ss, port %s)\n' "$CASE" "$SCENARIO" "$RUN_FOR" "$PORT"
printf 'polls: %s  log lines: %s\n' "${TICK:-none}" "$(wc -l <"$LOG" | tr -d ' ')"

FAILED=0

report() {
    if [ "$2" = 0 ]; then
        printf '  ok   %s\n' "$1"
    else
        printf '  FAIL %s\n' "$1"
        FAILED=1
    fi
}

while IFS= read -r line; do
    case "$line" in
        ''|'#'*) continue ;;
        'must: '*)
            pattern="${line#must: }"
            grep -qF -- "$pattern" "$LOG"
            report "$line" $? ;;
        'must-once: '*)
            pattern="${line#must-once: }"
            hits=$(grep -cF -- "$pattern" "$LOG")
            [ "$hits" = 1 ]
            report "$line (seen $hits)" $? ;;
        'must-count: '*)
            # For "exactly this many, and not one more": a cap that lets a sixth
            # attempt through still matches every must-once there is.
            rest="${line#must-count: }"
            want="${rest%% *}"
            pattern="${rest#* }"
            hits=$(grep -cF -- "$pattern" "$LOG")
            [ "$hits" = "$want" ]
            report "$line (seen $hits)" $? ;;
        'state: '*)
            # The healthcheck reads this file instead of the log, so the words in
            # it need a witness of their own.
            pattern="${line#state: }"
            grep -qF -- "$pattern" "$STATE_FILE" 2>/dev/null
            report "$line" $? ;;
        'must-not: '*)
            pattern="${line#must-not: }"
            if grep -qF -- "$pattern" "$LOG"; then
                hits=$(grep -cF -- "$pattern" "$LOG")
                report "$line (seen $hits)" 1
            else
                report "$line" 0
            fi ;;
        *)
            echo "run_case.sh: unrecognised expectation: $line" >&2
            FAILED=1 ;;
    esac
done <"$EXPECTED"

if [ "$FAILED" = 0 ]; then
    printf 'PASS %s\n' "$CASE"
    rm -rf "$WORK"
    exit 0
fi

printf 'FAIL %s\n' "$CASE"
printf '%s\n' '---- log ----'
cat "$LOG"
printf '%s\n' '---- state file ----'
cat "$STATE_FILE" 2>/dev/null
printf '%s\n' '---- gateway (last 30 calls) ----'
tail -n 30 "$GW_LOG"
printf 'work kept at %s\n' "$WORK"
exit 1
