#!/bin/bash
# Dev only: run the real _run_ibcp end to end against support/'s stubs, so a
# state transition can be driven without credentials, a JVM, docker, or sudo.
#
# The libraries are sourced rather than running manager.sh, which keeps the
# timezone sudo, the proxy, and the download out of the picture. IBCP_PORT=off is
# the same choice an operator makes when something else publishes the port.

SUPPORT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SUPPORT_DIR/.." && pwd)"

DEV_DIR="${DEV_DIR:-${TMPDIR:-/tmp}/ibcpa-dev-gateway}"
if [ -z "${FAKE_PORT:-}" ]; then
    echo "drive.sh: FAKE_PORT must name the port the fake gateway is on" >&2
    exit 2
fi

# A disposable gateway tree. _generate_ibcp_conf only writes inside $IBCP_DIR,
# and the only thing the install path leaves behind that the loop cares about is
# a bin/run.sh to supervise. It is user-owned, so no sudo is involved, and it is
# thrown away with the work directory, so nothing is ever written in the repo.
mkdir -p "$DEV_DIR/bin" "$DEV_DIR/root"
printf '#!/bin/sh\nwhile :; do sleep 60; done\n' >"$DEV_DIR/bin/run.sh"
chmod 755 "$DEV_DIR/bin/run.sh"

export IBCP_DIR="$DEV_DIR"
export IBCP_CONF_PATH="$DEV_DIR/root/ibcpa.conf.yaml"
export IBCP_LISTEN_PORT="$FAKE_PORT"
export IBCP_URL="http://127.0.0.1:$FAKE_PORT"
export IBCP_PORT=off
export IBCP_COOKIE_JAR="$DEV_DIR/cookies.txt"
# Per case, so concurrent cases do not overwrite each other's state and nothing is
# left behind in /tmp when the work directory goes.
export IBCP_HEALTH_FILE="$DEV_DIR/state"
export IBCP_LOGIN_JAR="$SUPPORT_DIR/dummy.jar"
export IBCP_JAVA_BIN="$SUPPORT_DIR/fake_login.sh"
export IBCP_JAVA_OPTS=''
export TERM="${TERM:-xterm}"
export IB_USERNAME="${IB_USERNAME:-devuser}"
export IB_PASSWORD="${IB_PASSWORD:-not-a-real-password}"
export IB_LOGINTYPE="${IB_LOGINTYPE:-Paper Trading}"

# Short intervals, never short waits: every wait in the loop stays _sleep, so a
# case is quick because the clock is small, not because a wait was removed.
export IBCP_LOGIN_POLL_INTERVAL="${IBCP_LOGIN_POLL_INTERVAL:-1}"
export IBCP_SESSION_POLL_INTERVAL="${IBCP_SESSION_POLL_INTERVAL:-1}"
export IBCP_LOGIN_RETRY_INTERVAL="${IBCP_LOGIN_RETRY_INTERVAL:-10}"
export IBCP_REAUTH_WAIT="${IBCP_REAUTH_WAIT:-1}"
export IBCP_COMPETING_WAIT="${IBCP_COMPETING_WAIT:-1}"
export IBCP_CURL_TIMEOUT="${IBCP_CURL_TIMEOUT:-2}"
export IBCP_STATUS_RETRIES="${IBCP_STATUS_RETRIES:-2}"

source "$REPO_DIR/scripts/_env.sh"
source "$REPO_DIR/scripts/_utils.sh"
source "$REPO_DIR/scripts/_session.sh"
source "$REPO_DIR/scripts/_run_ibcp.sh"

_run_ibcp
